import AVFoundation
import CoreAudio
import Foundation
import IOKit.pwr_mgt

// Captura el audio de procesos elegidos con un Core Audio process tap
// (macOS 14.4+), opcionalmente mezcla el micrófono, y escribe WAV 24-bit.
//
// Arquitectura:
//   tap privado del proceso ──┐
//                             ├─ aggregate device privado ─ IOProc ─ cola ─ hilo escritor ─ WAV
//   micrófono (opcional) ─────┘
//
// El dispositivo de salida por defecto siempre integra el agregado como
// reloj maestro; el tap y el micrófono llevan compensación de deriva, así
// una reunión de 2 h no acumula desfase entre app y micrófono.

struct RecorderConfig {
    var processObjectIDs: [AudioObjectID]?  // nil → todo el sistema
    var label: String
    var includeMic: Bool
    var micGain: Float
    var outputDirectory: URL
    var fileBaseName: String
    var debug: Bool
}

struct MeterValues {
    var appPeak: Float = 0
    var appRMS: Float = 0
    var micPeak: Float = 0
    var micRMS: Float = 0
}

struct RecorderStatus {
    var meter = MeterValues()
    var seconds: Double = 0
    var totalBytes: UInt64 = 0
    var clippedSamples: UInt64 = 0
    var currentFile: URL?
    var partIndex: Int = 1
    var paused: Bool = false
    var sampleRate: Int = 0
    var warning: String?
    var errorMessage: String?
}

final class SampleQueue: @unchecked Sendable {
    // Tope ~60 s de estéreo float32: si el disco no drena, descartamos con
    // aviso en vez de crecer sin límite durante una reunión larga.
    private static let maxPending = 48000 * 2 * 60

    private let lock = NSLock()
    private var pending: [Float] = []
    private var dropped: UInt64 = 0

    func append(_ samples: UnsafeBufferPointer<Float>) {
        lock.lock()
        if pending.count + samples.count <= Self.maxPending {
            pending.append(contentsOf: samples)
        } else {
            dropped &+= UInt64(samples.count)
        }
        lock.unlock()
    }

    func drain() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        guard !pending.isEmpty else { return [] }
        let drained = pending
        pending = []
        return drained
    }

    var droppedSamples: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return dropped
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending.isEmpty
    }
}

final class Recorder: @unchecked Sendable {
    // Corta el archivo antes del límite de 4 GB del formato WAV (~3.5 h por parte).
    static let maxDataBytesPerFile: UInt64 = 3_600_000_000

    private let config: RecorderConfig
    private let stateLock = NSLock()
    private let ioQueue = DispatchQueue(label: "meetrec.io", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "meetrec.control")

    // Objetos de Core Audio
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapUID = ""
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let aggregateUID = UUID().uuidString

    // Mapeo de streams de entrada del agregado:
    // [streams de entrada del dispositivo de salida (se ignoran)] [micrófono] [tap]
    private var micBufferRange: Range<Int> = 0..<0
    private var expectedBufferCount = 1
    private var mappingAnomaly = false

    // Formato
    private(set) var fileSampleRate = 48000
    private var aggregateSampleRate = 48000
    private var converter: AVAudioConverter?

    // Datos y archivo
    private let sampleQueue = SampleQueue()
    private var writer: WavWriter?
    private var partIndex = 1
    private var clipsInPreviousParts: UInt64 = 0
    // Totales agregados bajo stateLock (el hilo de UI no lee campos del writer).
    private var totalBytesWritten: UInt64 = 0
    private var totalClippedSamples: UInt64 = 0

    // Hilo escritor
    private var writerThread: Thread?
    private let writerDone = DispatchSemaphore(value: 0)

    // Estado compartido (protegido por stateLock)
    private var meter = MeterValues()
    private var lastAppSignal: Date?
    private var startedAt = Date()
    private var paused = false
    private var stopped = false
    private var warning: String?
    private var appQuitWarningActive = false
    private var errorMessage: String?

    // Solo se tocan en ioQueue
    private var mixScratch: [Float] = []
    private var micScratch: [Float] = []

    // Solo se tocan en controlQueue. rebuildActive cubre desde que se agenda
    // un rebuild hasta que termina (incluidos los reintentos), para que no se
    // encadenen reconstrucciones duplicadas.
    private var rebuildActive = false
    private var rebuildAttempts = 0

    private var powerAssertion = IOPMAssertionID(0)
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var processListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    // Listener de frecuencia de muestreo del agregado vigente; se re-crea con cada rebuild.
    private var aggregateRateListener: (AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)?

    init(config: RecorderConfig) {
        self.config = config
    }

    var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    // MARK: - Ciclo de vida

    func start() throws {
        try createTap()
        try createAggregate()
        fileSampleRate = aggregateSampleRate
        // startIO puede bloquear hasta que el usuario acepte el permiso TCC;
        // el archivo se crea recién cuando la captura ya está corriendo.
        try startIO()
        let firstURL = fileURL(part: 1)
        writer = try WavWriter(url: firstURL, sampleRate: fileSampleRate, channels: 2)
        startWriterThread()
        installDeviceChangeListeners()
        installProcessListeners()
        takePowerAssertion()
        startedAt = Date()
    }

    func togglePause() {
        stateLock.lock()
        paused.toggle()
        stateLock.unlock()
    }

    func stop() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        stopped = true
        stateLock.unlock()

        for (objectID, address, block) in listeners + processListeners {
            var mutableAddress = address
            AudioObjectRemovePropertyListenerBlock(objectID, &mutableAddress, controlQueue, block)
        }
        listeners.removeAll()
        processListeners.removeAll()

        controlQueue.sync {
            self.teardownIOAndAggregate()
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }

        // El hilo escritor drena lo que quede en la cola y termina.
        _ = writerDone.wait(timeout: .now() + 15)

        stateLock.lock()
        writer?.finish()
        stateLock.unlock()

        releasePowerAssertion()
    }

    func status() -> RecorderStatus {
        stateLock.lock()
        defer { stateLock.unlock() }
        var status = RecorderStatus()
        status.meter = meter
        status.totalBytes = totalBytesWritten
        status.clippedSamples = totalClippedSamples
        status.seconds =
            Double(status.totalBytes) / Double(fileSampleRate * 2 * WavWriter.bytesPerSample)
        status.currentFile = writer?.url
        status.partIndex = partIndex
        status.paused = paused
        status.sampleRate = fileSampleRate
        status.errorMessage = errorMessage
        let dropped = sampleQueue.droppedSamples
        if dropped > 0 {
            // Lo descartado se capturó a la tasa del agregado (pre-resampleo).
            warning =
                "se descartaron \(dropped / UInt64(max(1, aggregateSampleRate) * 2)) s de audio (el disco no da abasto)"
        }
        if let warning {
            status.warning = warning
        } else if lastAppSignal == nil, Date().timeIntervalSince(startedAt) > 15, !paused {
            status.warning =
                "sin señal de la app todavía — verificá que esté reproduciendo audio y que el permiso de «Grabación del audio del sistema» esté otorgado"
        }
        if mappingAnomaly {
            status.warning =
                (status.warning.map { $0 + " · " } ?? "")
                + "micrófono desactivado por un cambio inesperado de streams"
        }
        return status
    }

    var allPartURLs: [URL] {
        (1...partIndex).map { fileURL(part: $0) }
    }

    // MARK: - Tap

    private func createTap() throws {
        let description: CATapDescription
        if let ids = config.processObjectIDs, !ids.isEmpty {
            description = CATapDescription(stereoMixdownOfProcesses: ids)
        } else {
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        }
        description.name = "meetrec-tap-\(getpid())"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        if #available(macOS 26.0, *) {
            // Si la app grabada se cierra y se vuelve a abrir (p. ej. Firefox
            // se recupera de un crash), el tap la retoma solo.
            description.isProcessRestoreEnabled = true
        }

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        try caCheck(
            AudioHardwareCreateProcessTap(description, &newTapID),
            "crear el tap de audio (¿otorgaste el permiso de grabación del audio del sistema?)"
        )
        tapID = newTapID
        tapUID = (try? caGetString(tapID, kAudioTapPropertyUID)) ?? description.uuid.uuidString
    }

    // MARK: - Aggregate device

    private func createAggregate() throws {
        let systemID = AudioObjectID(kAudioObjectSystemObject)
        let outputID: AudioDeviceID = try caGet(
            systemID, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioDeviceID(0))
        let outputUID = try caGetString(outputID, kAudioDevicePropertyDeviceUID)

        var micID = AudioDeviceID(0)
        var micUID: String?
        if config.includeMic {
            micID = try caGet(
                systemID, kAudioHardwarePropertyDefaultInputDevice, initial: AudioDeviceID(0))
            micUID = try caGetString(micID, kAudioDevicePropertyDeviceUID)
        }

        var subDevices: [[String: Any]] = [[kAudioSubDeviceUIDKey: outputUID]]
        if let micUID, micUID != outputUID {
            subDevices.append([
                kAudioSubDeviceUIDKey: micUID,
                kAudioSubDeviceDriftCompensationKey: true,
            ])
        }

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "meetrec",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        try caCheck(
            AudioHardwareCreateAggregateDevice(composition as CFDictionary, &newAggregateID),
            "crear el dispositivo agregado de captura"
        )
        aggregateID = newAggregateID

        try? caSet(aggregateID, kAudioDevicePropertyBufferFrameSize, value: UInt32(4096))
        let rate: Float64 =
            (try? caGet(
                aggregateID, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))) ?? 48000

        // Mapeo de buffers de entrada: primero los streams de entrada de cada
        // subdispositivo (en orden), después el tap.
        let outputInputStreams = inputStreamCount(of: outputID)
        var skip = outputInputStreams
        var micStreams = 0
        if config.includeMic {
            if let micUID, micUID == outputUID {
                // El default de salida y de entrada son el mismo dispositivo
                // (p. ej. AirPods): sus streams de entrada SON el micrófono.
                skip = 0
                micStreams = outputInputStreams
            } else {
                micStreams = inputStreamCount(of: micID)
            }
        }
        let aggregateStreams = inputStreamCount(of: aggregateID)

        stateLock.lock()
        aggregateSampleRate = rate > 0 ? Int(rate.rounded()) : 48000
        micBufferRange = skip..<(skip + micStreams)
        expectedBufferCount = aggregateStreams
        mappingAnomaly = false
        stateLock.unlock()

        installAggregateRateListener()

        if config.debug {
            FileHandle.standardError.write(
                Data(
                    """
                    [debug] agregado creado: rate=\(aggregateSampleRate) streamsEntrada=\(aggregateStreams) \
                    saltar=\(skip) mic=\(micBufferRange) salida=\(outputUID)\n
                    """.utf8))
        }
    }

    // Si otra app cambia la frecuencia del dispositivo (una DAW, Audio MIDI
    // Setup…) el dispositivo default no cambia pero la tasa sí: sin esto, el
    // resto del archivo quedaría a velocidad incorrecta.
    private func installAggregateRateListener() {
        removeAggregateRateListener()
        var address = caAddress(kAudioDevicePropertyNominalSampleRate)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.isStopped else { return }
            let newRate: Float64 =
                (try? caGet(
                    self.aggregateID, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)))
                ?? 0
            self.stateLock.lock()
            let currentRate = self.aggregateSampleRate
            self.stateLock.unlock()
            if newRate > 0, Int(newRate.rounded()) != currentRate {
                self.scheduleRebuild()
            }
        }
        AudioObjectAddPropertyListenerBlock(aggregateID, &address, controlQueue, block)
        aggregateRateListener = (aggregateID, address, block)
    }

    private func removeAggregateRateListener() {
        if let (objectID, address, block) = aggregateRateListener {
            var mutableAddress = address
            AudioObjectRemovePropertyListenerBlock(objectID, &mutableAddress, controlQueue, block)
            aggregateRateListener = nil
        }
    }

    private func startIO() throws {
        debugLog("creando IOProc…")
        var newProcID: AudioDeviceIOProcID?
        try caCheck(
            AudioDeviceCreateIOProcIDWithBlock(&newProcID, aggregateID, ioQueue) {
                [weak self] _, inputData, _, _, _ in
                self?.handleInput(inputData)
            },
            "crear el proceso de E/S de audio"
        )
        ioProcID = newProcID
        if let newProcID {
            applyInputStreamUsage(procID: newProcID)
        }
        debugLog("IOProc creado, iniciando dispositivo…")
        try caCheck(AudioDeviceStart(aggregateID, newProcID), "iniciar la captura")
        debugLog("dispositivo iniciado")
    }

    // Apaga los streams de entrada que no usamos (los del dispositivo de
    // salida, y todos los de micrófono con --no-mic). Sin esto, con unos
    // AirPods como salida el agregado activaría su micrófono aunque el
    // usuario haya pedido no grabarlo (indicador naranja + caída de calidad
    // por el códec de telefonía). El layout de buffers no cambia: los streams
    // apagados llegan vacíos y el mapeo existente sigue valiendo.
    private func applyInputStreamUsage(procID: AudioDeviceIOProcID) {
        stateLock.lock()
        let streamCount = expectedBufferCount
        let micRange = micBufferRange
        stateLock.unlock()
        guard streamCount > 0 else { return }

        let headerSize =
            MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)
            ?? (MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size)
        let totalSize = headerSize + streamCount * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: totalSize,
            alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }

        let usage = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(procID, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(streamCount)
        let flags = raw.advanced(by: headerSize).assumingMemoryBound(to: UInt32.self)
        for index in 0..<streamCount {
            let isTap = index == streamCount - 1
            let isMic = config.includeMic && micRange.contains(index)
            flags[index] = (isTap || isMic) ? 1 : 0
        }

        var address = caAddress(
            kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeInput)
        let status = AudioObjectSetPropertyData(
            aggregateID, &address, 0, nil, UInt32(totalSize), raw)
        if status != noErr {
            // No es fatal: el mapeo en software ya ignora esos buffers.
            debugLog("IOProcStreamUsage no aplicado (OSStatus \(status))")
        }
    }

    private func debugLog(_ message: String) {
        guard config.debug else { return }
        FileHandle.standardError.write(Data("[debug] \(message)\n".utf8))
    }

    private func teardownIOAndAggregate() {
        removeAggregateRateListener()
        if let procID = ioProcID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: - Callback de audio (ioQueue)

    private func handleInput(_ inputData: UnsafePointer<AudioBufferList>) {
        let bufferList = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: inputData))
        let bufferCount = bufferList.count
        guard bufferCount > 0 else { return }

        let tapIndex = bufferCount - 1
        let tapBuffer = bufferList[tapIndex]
        guard let tapRaw = tapBuffer.mData, tapBuffer.mDataByteSize > 0 else { return }
        let tapChannels = max(1, Int(tapBuffer.mNumberChannels))
        let tapPointer = tapRaw.assumingMemoryBound(to: Float.self)
        let frames = Int(tapBuffer.mDataByteSize) / (MemoryLayout<Float>.size * tapChannels)
        guard frames > 0 else { return }

        // Medidor de la app (sobre los dos primeros canales del tap)
        var appPeak: Float = 0
        var appSquares: Float = 0
        let appSampleCount = frames * min(2, tapChannels)
        for frame in 0..<frames {
            for channel in 0..<min(2, tapChannels) {
                let value = tapPointer[frame * tapChannels + channel]
                let magnitude = abs(value)
                if magnitude > appPeak { appPeak = magnitude }
                appSquares += value * value
            }
        }
        let appRMS = appSampleCount > 0 ? sqrt(appSquares / Float(appSampleCount)) : 0

        // Snapshot del mapeo (lo escribe controlQueue durante un rebuild)
        stateLock.lock()
        let micRange = micBufferRange
        let expectedCount = expectedBufferCount
        var anomaly = mappingAnomaly
        stateLock.unlock()

        if config.includeMic && bufferCount != expectedCount && !anomaly {
            anomaly = true
            stateLock.lock()
            mappingAnomaly = true
            stateLock.unlock()
        }

        // Micrófono → mono (promediando streams si el dispositivo expone varios)
        var micActive = false
        var micPeak: Float = 0
        var micSquares: Float = 0
        let useMic =
            config.includeMic && !anomaly && !micRange.isEmpty && bufferCount == expectedCount
        if useMic {
            if micScratch.count < frames {
                micScratch = [Float](repeating: 0, count: frames)
            }
            for index in 0..<frames { micScratch[index] = 0 }
            var contributingStreams = 0
            for bufferIndex in micRange where bufferIndex < tapIndex {
                let buffer = bufferList[bufferIndex]
                guard let raw = buffer.mData, buffer.mDataByteSize > 0 else { continue }
                let channels = max(1, Int(buffer.mNumberChannels))
                let pointer = raw.assumingMemoryBound(to: Float.self)
                let micFrames = min(
                    frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels))
                for frame in 0..<micFrames {
                    var accumulated: Float = 0
                    for channel in 0..<channels {
                        accumulated += pointer[frame * channels + channel]
                    }
                    micScratch[frame] += accumulated / Float(channels)
                }
                contributingStreams += 1
            }
            micActive = contributingStreams > 0
            if micActive {
                let gain = config.micGain / Float(max(1, contributingStreams))
                for frame in 0..<frames {
                    let value = micScratch[frame] * gain
                    micScratch[frame] = value
                    let magnitude = abs(value)
                    if magnitude > micPeak { micPeak = magnitude }
                    micSquares += value * value
                }
            }
        }
        let micRMS = micActive ? sqrt(micSquares / Float(frames)) : 0

        // Mezcla estéreo. Sin micrófono, las muestras del tap pasan intactas
        // (bit-perfect); con micrófono, un limitador suave evita el recorte
        // duro cuando app y voz pican a la vez.
        let mixCount = frames * 2
        if mixScratch.count < mixCount {
            mixScratch = [Float](repeating: 0, count: mixCount)
        }
        for frame in 0..<frames {
            let left = tapPointer[frame * tapChannels]
            let right = tapChannels > 1 ? tapPointer[frame * tapChannels + 1] : left
            if micActive {
                let mic = micScratch[frame]
                mixScratch[frame * 2] = softClip(left + mic)
                mixScratch[frame * 2 + 1] = softClip(right + mic)
            } else {
                mixScratch[frame * 2] = left
                mixScratch[frame * 2 + 1] = right
            }
        }

        stateLock.lock()
        meter.appPeak = appPeak
        meter.appRMS = appRMS
        meter.micPeak = micPeak
        meter.micRMS = micRMS
        if appPeak > 0.00002 {
            lastAppSignal = Date()
            if appQuitWarningActive {
                appQuitWarningActive = false
                warning = nil
            }
        }
        let skipWrite = paused || stopped
        stateLock.unlock()

        guard !skipWrite else { return }
        mixScratch.withUnsafeBufferPointer { pointer in
            sampleQueue.append(
                UnsafeBufferPointer(start: pointer.baseAddress, count: mixCount))
        }
    }

    // Limitador suave: lineal hasta 0.9, compresión tanh por encima; nunca
    // supera 1.0, así el paso a 24-bit no recorta en seco.
    @inline(__always)
    private func softClip(_ value: Float) -> Float {
        let magnitude = abs(value)
        guard magnitude > 0.9 else { return value }
        let limited = 0.9 + 0.1 * tanhf((magnitude - 0.9) / 0.1)
        return value < 0 ? -limited : limited
    }

    // MARK: - Hilo escritor

    private func startWriterThread() {
        let thread = Thread { [weak self] in
            self?.writerLoop()
        }
        thread.name = "meetrec.writer"
        thread.qualityOfService = .userInitiated
        writerThread = thread
        thread.start()
    }

    private func writerLoop() {
        while true {
            let shouldStop = isStopped
            let samples = sampleQueue.drain()
            if !samples.isEmpty {
                do {
                    try writeSamples(samples)
                } catch {
                    // El loop de grabación ve errorMessage en status() y frena.
                    stateLock.lock()
                    errorMessage = "detenido: \(error)"
                    stateLock.unlock()
                    writerDone.signal()
                    return
                }
            } else if shouldStop {
                break
            } else {
                usleep(120_000)
            }
        }
        writerDone.signal()
    }

    private func writeSamples(_ samples: [Float]) throws {
        stateLock.lock()
        let currentConverter = converter
        let currentWriter = writer
        stateLock.unlock()

        let output: [Float]
        if let currentConverter {
            output = try resample(samples, with: currentConverter)
        } else {
            output = samples
        }
        guard !output.isEmpty, let currentWriter else { return }

        try currentWriter.append(interleaved: output)

        stateLock.lock()
        totalBytesWritten &+= UInt64(output.count * WavWriter.bytesPerSample)
        totalClippedSamples = clipsInPreviousParts + currentWriter.clippedSamples
        stateLock.unlock()

        if currentWriter.dataBytes >= Self.maxDataBytesPerFile {
            let nextIndex = partIndex + 1
            let nextWriter = try WavWriter(
                url: fileURL(part: nextIndex), sampleRate: fileSampleRate, channels: 2)
            stateLock.lock()
            clipsInPreviousParts += currentWriter.clippedSamples
            partIndex = nextIndex
            writer = nextWriter
            stateLock.unlock()
            currentWriter.finish()
        }
    }

    private func resample(_ samples: [Float], with converter: AVAudioConverter) throws -> [Float] {
        let frames = samples.count / 2
        guard frames > 0,
            let inputBuffer = AVAudioPCMBuffer(
                pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(frames)),
            let inputData = inputBuffer.floatChannelData?[0]
        else { return [] }

        samples.withUnsafeBufferPointer { source in
            inputData.update(from: source.baseAddress!, count: samples.count)
        }
        inputBuffer.frameLength = AVAudioFrameCount(frames)

        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(frames) * ratio) + 64
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat, frameCapacity: capacity)
        else { return [] }

        var fed = false
        var conversionError: NSError?
        let result = converter.convert(to: outputBuffer, error: &conversionError) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return inputBuffer
        }
        if result == .error {
            throw conversionError
                ?? WavWriterError(message: "error re-muestreando tras cambio de dispositivo")
        }
        let outputFrames = Int(outputBuffer.frameLength)
        guard outputFrames > 0, let outputData = outputBuffer.floatChannelData?[0] else {
            return []
        }
        return Array(UnsafeBufferPointer(start: outputData, count: outputFrames * 2))
    }

    // MARK: - Cambios de dispositivo (controlQueue)

    private func installDeviceChangeListeners() {
        let systemID = AudioObjectID(kAudioObjectSystemObject)
        var selectors = [kAudioHardwarePropertyDefaultOutputDevice]
        if config.includeMic {
            selectors.append(kAudioHardwarePropertyDefaultInputDevice)
        }
        for selector in selectors {
            var address = caAddress(selector)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.scheduleRebuild()
            }
            AudioObjectAddPropertyListenerBlock(systemID, &address, controlQueue, block)
            listeners.append((systemID, address, block))
        }
    }

    // Avisa si la app grabada se cierra a mitad de reunión: sin esto el
    // usuario vería silencio sin explicación.
    private func installProcessListeners() {
        guard let processIDs = config.processObjectIDs else { return }
        for objectID in processIDs {
            var address = caAddress(kAudioProcessPropertyIsRunning)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.updateProcessWarning()
            }
            AudioObjectAddPropertyListenerBlock(objectID, &address, controlQueue, block)
            processListeners.append((objectID, address, block))
        }
    }

    // En controlQueue.
    private func updateProcessWarning() {
        guard let processIDs = config.processObjectIDs, !isStopped else { return }
        let anyRunning = processIDs.contains { objectID in
            ((try? caGet(objectID, kAudioProcessPropertyIsRunning, initial: UInt32(0))) ?? 0) != 0
        }
        stateLock.lock()
        if !anyRunning {
            if #available(macOS 26.0, *) {
                warning = "la app grabada se cerró — si la volvés a abrir, la captura se retoma sola"
            } else {
                warning = "la app grabada se cerró — si la reabrís, reiniciá meetrec para retomarla"
            }
            appQuitWarningActive = true
        } else if appQuitWarningActive {
            appQuitWarningActive = false
            warning = nil
        }
        stateLock.unlock()
    }

    // Llega en controlQueue (cola del listener). rebuildActive queda en true
    // hasta que la reconstrucción termina (éxito o falla definitiva), con
    // reintentos incluidos: no se encadenan rebuilds duplicados.
    private func scheduleRebuild() {
        guard !rebuildActive, !isStopped else { return }
        rebuildActive = true
        rebuildAttempts = 0
        controlQueue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.rebuildAggregate()
        }
    }

    private func rebuildAggregate() {
        guard !isStopped else {
            rebuildActive = false
            return
        }
        teardownIOAndAggregate()

        // Dejar que el hilo escritor drene lo capturado a la tasa anterior
        // antes de que un posible converter nuevo lo malinterprete (acotado).
        var waits = 0
        while !sampleQueue.isEmpty && waits < 10 {
            usleep(50_000)
            waits += 1
        }

        do {
            try createAggregate()
            stateLock.lock()
            let needsConverter = aggregateSampleRate != fileSampleRate
            let inputRate = Double(aggregateSampleRate)
            stateLock.unlock()

            var newConverter: AVAudioConverter?
            if needsConverter {
                let inputFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: inputRate, channels: 2, interleaved: true)
                let outputFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: Double(fileSampleRate), channels: 2, interleaved: true)
                if let inputFormat, let outputFormat {
                    newConverter = AVAudioConverter(from: inputFormat, to: outputFormat)
                }
            }
            try startIO()
            stateLock.lock()
            converter = newConverter
            warning = "el dispositivo de audio cambió — captura reconectada"
            stateLock.unlock()
            rebuildActive = false
        } catch {
            rebuildAttempts += 1
            if rebuildAttempts < 10 && !isStopped {
                controlQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.rebuildAggregate()
                }
            } else {
                rebuildActive = false
                stateLock.lock()
                errorMessage = "no pude reconectar la captura tras el cambio de dispositivo: \(error)"
                stateLock.unlock()
            }
        }
    }

    // MARK: - Varios

    private func fileURL(part: Int) -> URL {
        let name =
            part == 1
            ? "\(config.fileBaseName).wav"
            : "\(config.fileBaseName).parte\(part).wav"
        return config.outputDirectory.appendingPathComponent(name)
    }

    private func takePowerAssertion() {
        var assertionID = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            "PreventUserIdleSystemSleep" as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "meetrec está grabando una reunión" as CFString,
            &assertionID
        )
        if result == kIOReturnSuccess {
            powerAssertion = assertionID
        }
    }

    private func releasePowerAssertion() {
        if powerAssertion != 0 {
            IOPMAssertionRelease(powerAssertion)
            powerAssertion = 0
        }
    }
}
