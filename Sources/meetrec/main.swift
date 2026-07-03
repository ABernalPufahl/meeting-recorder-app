import AVFoundation
import CoreAudio
import CryptoKit
import Foundation

// meetrec — grabador local de audio de aplicaciones para macOS.
// Pensado para grabar reuniones (Google Meet en Firefox, etc.) y
// transcribirlas después localmente. Nada sale de tu Mac.

struct Options {
    var list = false
    var all = false
    var appQuery: String?
    var systemWide = false
    var mic: Bool?
    var micGain: Float = 1.0
    var outputDirectory: String?
    var seconds: Double?
    var sha256 = false
    var debug = false
}

func printUsage() {
    print(
        """
        meetrec — graba el audio de una app de macOS (y opcionalmente tu micrófono)
                  en WAV 24-bit sin pérdida, 100 % local.

        USO:
          meetrec                     modo interactivo: elegís la app con las flechas
          meetrec --list              lista los procesos con audio y sale
          meetrec --app Firefox       graba la app cuyo nombre coincida
          meetrec --system            graba TODO el audio del sistema

        OPCIONES:
          --mic / --no-mic            incluir (o no) tu micrófono en la mezcla
                                      (sin la opción, se elige en un selector)
          --mic-gain <factor>         ganancia del micrófono en la mezcla (default 1.0)
          --out <carpeta>             carpeta destino (default ~/Documents/Grabaciones)
          --seconds <n>               detener automáticamente a los n segundos
          --sha256                    imprimir el hash SHA-256 del archivo al terminar
          --all                       con --list: mostrar también procesos del sistema
          --debug                     información técnica de diagnóstico
          -h / --help                 esta ayuda

        CONTROLES:
          menú        flechas mover · espacio marcar · enter confirmar · r refrescar
          grabación   espacio pausar/reanudar · q terminar
          al terminar se vuelve al menú; q sale de la app

        PERMISOS (solo la primera vez):
          macOS va a pedir «Grabación del audio del sistema» y, si usás el
          micrófono, también «Micrófono». El permiso se le otorga a tu
          terminal (Terminal.app, iTerm, etc.).
        """)
}

func parseOptions() -> Options {
    var options = Options()
    let arguments = Array(CommandLine.arguments.dropFirst())
    var index = 0

    func value(for flag: String) -> String {
        index += 1
        guard index < arguments.count, !arguments[index].hasPrefix("--") else {
            fputs("falta el valor para \(flag)\n", stderr)
            exit(2)
        }
        return arguments[index]
    }

    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "--list", "-l": options.list = true
        case "--all", "-a": options.all = true
        case "--app": options.appQuery = value(for: "--app")
        case "--system": options.systemWide = true
        case "--mic": options.mic = true
        case "--no-mic": options.mic = false
        case "--mic-gain":
            guard let gain = Float(value(for: "--mic-gain")), gain > 0, gain <= 8 else {
                fputs("--mic-gain debe ser un número entre 0 y 8\n", stderr)
                exit(2)
            }
            options.micGain = gain
        case "--out": options.outputDirectory = value(for: "--out")
        case "--seconds":
            guard let seconds = Double(value(for: "--seconds")), seconds > 0 else {
                fputs("--seconds debe ser un número positivo\n", stderr)
                exit(2)
            }
            options.seconds = seconds
        case "--sha256": options.sha256 = true
        case "--debug": options.debug = true
        case "-h", "--help":
            printUsage()
            exit(0)
        default:
            fputs("opción desconocida: \(argument)\nUsá --help para ver la ayuda.\n", stderr)
            exit(2)
        }
        index += 1
    }
    return options
}

// MARK: - Señales

// 1 cuando llegó SIGINT/SIGTERM/SIGHUP/SIGQUIT: los loops lo consultan y
// cierran limpio (poll() se corta con EINTR, así la reacción es inmediata).
var terminationRequested: Int32 = 0

// Estado que el manejador de emergencia puede tocar sin objetos Swift.
var gOriginalTermios = termios()
var gRawModeActive: Int32 = 0
let gRestoreSequence: [UInt8] = Array("\u{1B}[?25h\u{1B}[?7h\n".utf8)

func installCooperativeSignalHandlers() {
    for signalNumber in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
        signal(signalNumber) { _ in terminationRequested = 1 }
    }
}

// Durante recorder.start() el proceso puede quedar bloqueado esperando que
// el usuario acepte el permiso de macOS; ahí la señal no puede ser
// cooperativa: restaura la terminal y sale.
func installEmergencySignalHandlers() {
    for signalNumber in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
        signal(signalNumber) { _ in
            if gRawModeActive == 1 {
                tcsetattr(STDIN_FILENO, TCSAFLUSH, &gOriginalTermios)
            }
            gRestoreSequence.withUnsafeBufferPointer {
                _ = write(STDOUT_FILENO, $0.baseAddress, $0.count)
            }
            _exit(130)
        }
    }
}

// MARK: - Lista de procesos (--list)

func printProcessList(all: Bool) {
    do {
        let processes = try AudioProcessList.fetch(includeAll: all)
        if processes.isEmpty {
            print("No hay procesos de audio registrados. Reproducí algo de audio y probá de nuevo.")
            return
        }
        print("Procesos con audio (● = reproduciendo ahora):\n")
        for process in processes {
            let marker = process.isPlayingOutput ? "\(ANSI.green)●\(ANSI.reset)" : " "
            let bundle = process.bundleID.map { "  \(ANSI.dim)\($0)\(ANSI.reset)" } ?? ""
            print("  \(marker) \(process.name) (pid \(process.pid))\(bundle)")
        }
    } catch {
        fputs("error listando procesos: \(error)\n", stderr)
        exit(1)
    }
}

func resolveByName(_ query: String) -> ([AudioObjectID], String) {
    let processes = (try? AudioProcessList.fetch(includeAll: true)) ?? []
    let matches = processes.filter {
        $0.name.localizedCaseInsensitiveContains(query)
            || ($0.bundleID?.localizedCaseInsensitiveContains(query) ?? false)
    }
    guard !matches.isEmpty else {
        fputs(
            """
            No encontré ningún proceso de audio que coincida con «\(query)».
            Consejo: la app tiene que haber reproducido audio al menos una vez
            desde que se abrió. Entrá a la reunión (o reproducí algo) y probá
            de nuevo, o mirá la lista con: meetrec --list
            """ + "\n", stderr)
        exit(1)
    }
    let names = Set(matches.map(\.name))
    print("Grabando \(names.count == 1 ? "proceso" : "procesos"): \(names.joined(separator: ", "))")
    return (matches.map(\.objectID), names.sorted().joined(separator: "+"))
}

// MARK: - Menú: qué grabar

private struct PickerEntry {
    let objectID: AudioObjectID?  // nil → todo el sistema
    let name: String
    let bundleID: String?
    let playing: Bool
}

private func fetchPickerEntries() -> [PickerEntry] {
    let processes = (try? AudioProcessList.fetch(includeAll: false)) ?? []
    let system = PickerEntry(
        objectID: nil, name: "Todo el audio del sistema", bundleID: nil, playing: false)
    return [system]
        + processes.map {
            PickerEntry(
                objectID: $0.objectID, name: $0.name, bundleID: $0.bundleID,
                playing: $0.isPlayingOutput)
        }
}

// nil → salir de la app.
func pickTargets() -> ([AudioObjectID]?, String)? {
    let menu = MenuScreen()
    var entries = fetchPickerEntries()
    var pointer = 0
    var selectedIDs = Set<AudioObjectID>()
    var systemSelected = false

    defer { menu.finish() }
    while true {
        if terminationRequested != 0 { return nil }

        var lines: [String] = []
        lines.append(" \(ANSI.bold)¿Qué querés grabar?\(ANSI.reset)")
        lines.append("")
        for (index, entry) in entries.enumerated() {
            let isSelected = entry.objectID.map { selectedIDs.contains($0) } ?? systemSelected
            let pointerMark = index == pointer ? "\(ANSI.cyan)❯\(ANSI.reset)" : " "
            let box = isSelected ? "\(ANSI.cyan)[x]\(ANSI.reset)" : "\(ANSI.dim)[ ]\(ANSI.reset)"
            var text = index == pointer ? "\(ANSI.bold)\(entry.name)\(ANSI.reset)" : entry.name
            if let bundleID = entry.bundleID {
                text += "  \(ANSI.dim)\(bundleID)\(ANSI.reset)"
            }
            if entry.playing {
                text += "  \(ANSI.green)· audio\(ANSI.reset)"
            }
            lines.append(" \(pointerMark) \(box) \(text)")
        }
        if entries.count == 1 {
            lines.append(
                "     \(ANSI.dim)no veo apps con audio: reproducí algo en la app y tocá r\(ANSI.reset)"
            )
        }
        lines.append("")
        lines.append(
            " \(ANSI.dim)↑/↓ mover · espacio marcar · enter grabar · r refrescar · q salir\(ANSI.reset)"
        )
        menu.render(lines)

        switch readKey(timeoutMs: -1) {
        case .up:
            pointer = max(0, pointer - 1)
        case .down:
            pointer = min(entries.count - 1, pointer + 1)
        case .space:
            let entry = entries[pointer]
            if let objectID = entry.objectID {
                if selectedIDs.contains(objectID) {
                    selectedIDs.remove(objectID)
                } else {
                    selectedIDs.insert(objectID)
                    systemSelected = false
                }
            } else {
                systemSelected.toggle()
                if systemSelected { selectedIDs.removeAll() }
            }
        case .enter:
            var chosen = entries.filter { entry in
                entry.objectID.map { selectedIDs.contains($0) } ?? systemSelected
            }
            if chosen.isEmpty { chosen = [entries[pointer]] }
            if chosen.contains(where: { $0.objectID == nil }) {
                return (nil, "sistema")
            }
            return (chosen.compactMap(\.objectID), chosen.map(\.name).joined(separator: "+"))
        case .character("r"), .character("R"):
            entries = fetchPickerEntries()
            pointer = min(pointer, entries.count - 1)
            selectedIDs.formIntersection(Set(entries.compactMap(\.objectID)))
        case .character("q"), .character("Q"), .escape, .interrupted:
            return nil
        default:
            break
        }
    }
}

// MARK: - Menú: micrófono

enum MicChoice: Equatable { case yes, no, back, quit }

func chooseMic(allowBack: Bool) -> MicChoice {
    let menu = MenuScreen()
    var pointer = 0
    let items = [
        "Con micrófono — tu voz también queda grabada (recomendado para reuniones)",
        "Sin micrófono — solo el audio de la app",
    ]
    defer { menu.finish() }
    while true {
        if terminationRequested != 0 { return .quit }

        var lines = [" \(ANSI.bold)¿Incluir tu micrófono?\(ANSI.reset)", ""]
        for (index, item) in items.enumerated() {
            let mark = index == pointer ? "\(ANSI.cyan)❯\(ANSI.reset)" : " "
            let text = index == pointer ? "\(ANSI.bold)\(item)\(ANSI.reset)" : item
            lines.append(" \(mark) \(text)")
        }
        lines.append("")
        let backHint = allowBack ? "esc volver · " : ""
        lines.append(" \(ANSI.dim)↑/↓ mover · enter confirmar · \(backHint)q salir\(ANSI.reset)")
        menu.render(lines)

        switch readKey(timeoutMs: -1) {
        case .up: pointer = 0
        case .down: pointer = 1
        case .enter: return pointer == 0 ? .yes : .no
        case .escape: if allowBack { return .back }
        case .character("q"), .character("Q"), .interrupted: return .quit
        default: break
        }
    }
}

// MARK: - Permiso de micrófono

func ensureMicrophonePermission() -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
        return true
    case .notDetermined:
        print(" \(ANSI.dim)Pidiendo permiso de micrófono…\(ANSI.reset)")
        let semaphore = DispatchSemaphore(value: 0)
        var granted = false
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            granted = ok
            semaphore.signal()
        }
        semaphore.wait()
        return granted
    default:
        fputs(
            """
             El acceso al micrófono está denegado para tu terminal.
             Habilitalo en: Ajustes del Sistema → Privacidad y seguridad → Micrófono
            """ + "\n", stderr)
        return false
    }
}

// MARK: - Utilidades

func sanitizeForFileName(_ text: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    let mapped = text.map { character -> Character in
        if character.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return character
        }
        return "-"
    }
    return String(String(mapped).prefix(40))
}

func computeSHA256(url: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try? handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

// MARK: - Grabación

enum NextAction { case again, quit }

struct RecordingResult {
    let next: NextAction
    let success: Bool
}

@discardableResult
func printSummary(recorder: Recorder, status: RecorderStatus, options: Options) -> Bool {
    print("")
    if let error = status.errorMessage {
        print(" \(ANSI.red)✗ \(error)\(ANSI.reset)")
    }
    let parts = recorder.allPartURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
    guard !parts.isEmpty else {
        print(" No se grabó ningún archivo.\n")
        return false
    }
    print(" \(ANSI.green)✓ Grabación guardada\(ANSI.reset)")
    for part in parts {
        let size =
            (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? UInt64) ?? nil
        print("   \(part.path) \(ANSI.dim)(\(formatBytes(size ?? 0)))\(ANSI.reset)")
        if options.sha256 {
            if let hash = computeSHA256(url: part) {
                print("   \(ANSI.dim)SHA-256: \(hash)\(ANSI.reset)")
            } else {
                print("   \(ANSI.yellow)! no pude calcular el SHA-256 de este archivo\(ANSI.reset)")
            }
        }
    }
    print(
        "   \(ANSI.dim)\(formatDuration(status.seconds)) · \(String(format: "%.1f", Double(status.sampleRate) / 1000)) kHz · estéreo · 24-bit\(ANSI.reset)"
    )
    if status.clippedSamples > 0 {
        print(
            "   \(ANSI.yellow)! \(status.clippedSamples) muestras saturadas — considerá bajar --mic-gain\(ANSI.reset)"
        )
    }
    print("")
    return status.errorMessage == nil
}

func runRecording(
    targetIDs: [AudioObjectID]?,
    label: String,
    includeMic: Bool,
    options: Options,
    outputDirectory: URL,
    stdinIsTTY: Bool,
    stdoutIsTTY: Bool,
    returnToMenu: Bool
) -> RecordingResult {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    let baseName = "\(formatter.string(from: Date()))_\(sanitizeForFileName(label))"

    let config = RecorderConfig(
        processObjectIDs: targetIDs,
        label: label,
        includeMic: includeMic,
        micGain: options.micGain,
        outputDirectory: outputDirectory,
        fileBaseName: baseName,
        debug: options.debug
    )
    let recorder = Recorder(config: config)

    print(
        " \(ANSI.dim)Iniciando captura… (la primera vez macOS pide el permiso de «Grabación del audio del sistema»: aceptalo)\(ANSI.reset)"
    )
    fflush(stdout)

    installEmergencySignalHandlers()
    do {
        try recorder.start()
    } catch {
        installCooperativeSignalHandlers()
        print(" \(ANSI.red)✗ No pude iniciar la grabación: \(error)\(ANSI.reset)")
        print(
            """
             \(ANSI.dim)Si es un tema de permisos: Ajustes del Sistema → Privacidad y seguridad →
             Grabación de pantalla y audio del sistema → «Solo grabación del audio del
             sistema» → habilitá tu terminal, y probá de nuevo.\(ANSI.reset)
            """)
        // En modo interactivo se vuelve al menú (el error queda visible arriba).
        return RecordingResult(
            next: returnToMenu && terminationRequested == 0 ? .again : .quit, success: false)
    }
    installCooperativeSignalHandlers()

    let renderer = StatusRenderer(label: label, includeMic: includeMic, isTTY: stdoutIsTTY)
    var exitApp = false
    var stdinUsable = stdinIsTTY
    let wallStart = Date()

    recordLoop: while true {
        if terminationRequested != 0 {
            exitApp = true
            break
        }
        let status = recorder.status()
        renderer.render(status)
        if status.errorMessage != nil { break }
        if let limit = options.seconds, Date().timeIntervalSince(wallStart) >= limit { break }

        if stdinUsable {
            switch readKey(timeoutMs: 100) {
            case .character("q"), .character("Q"):
                break recordLoop
            case .space:
                recorder.togglePause()
            case .interrupted:
                if terminationRequested != 0 {
                    exitApp = true
                    break recordLoop
                }
                // stdin murió (EOF): seguir grabando sin teclado.
                stdinUsable = false
            default:
                break
            }
        } else {
            usleep(100_000)
        }
    }

    renderer.finish()
    print(" \(ANSI.dim)Cerrando el archivo…\(ANSI.reset)")
    fflush(stdout)
    recorder.stop()
    let finalStatus = recorder.status()
    let success = printSummary(recorder: recorder, status: finalStatus, options: options)

    if exitApp || !stdinIsTTY || !stdoutIsTTY {
        return RecordingResult(next: .quit, success: success)
    }
    // Directo de vuelta al menú; con --app la corrida termina acá.
    return RecordingResult(next: returnToMenu ? .again : .quit, success: success)
}

// MARK: - Programa principal

let stdoutIsTTY = isatty(STDOUT_FILENO) == 1
let stdinIsTTY = isatty(STDIN_FILENO) == 1
ANSI.enabled = stdoutIsTTY
signal(SIGPIPE, SIG_IGN)
installCooperativeSignalHandlers()

let options = parseOptions()

if options.list {
    printProcessList(all: options.all)
    exit(0)
}

let outputDirectory: URL
if let custom = options.outputDirectory {
    outputDirectory = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
} else {
    outputDirectory = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Documents/Grabaciones")
}
do {
    try FileManager.default.createDirectory(
        at: outputDirectory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
} catch {
    fputs("no pude crear la carpeta \(outputDirectory.path): \(error)\n", stderr)
    exit(1)
}

let rawMode = TerminalRawMode()

func shutdown(_ code: Int32) -> Never {
    rawMode.restore()
    fputs(ANSI.showCursor + ANSI.autowrapOn, stdout)
    fflush(stdout)
    exit(code)
}

let interactiveMode = options.appQuery == nil && !options.systemWide

if interactiveMode && (!stdinIsTTY || !stdoutIsTTY) {
    fputs("el modo interactivo necesita una terminal; usá --app <nombre> o --system\n", stderr)
    exit(2)
}

if stdinIsTTY { rawMode.enable() }

if interactiveMode {
    print(
        "\n \(ANSI.cyan)✻\(ANSI.reset) \(ANSI.bold)meetrec\(ANSI.reset) \(ANSI.dim)— grabador local de reuniones y audio de apps\(ANSI.reset)\n"
    )
    appLoop: while terminationRequested == 0 {
        guard let (targetIDs, targetLabel) = pickTargets() else { break }

        let choice = options.mic.map { $0 ? MicChoice.yes : MicChoice.no } ?? chooseMic(allowBack: true)
        if choice == .back { continue }
        if choice == .quit { break }
        var includeMic = choice == .yes
        if includeMic && !ensureMicrophonePermission() {
            print(" \(ANSI.yellow)! sin acceso al micrófono: grabo solo el audio de la app\(ANSI.reset)")
            includeMic = false
        }

        print(
            " \(ANSI.cyan)❯\(ANSI.reset) \(ANSI.bold)\(targetLabel)\(ANSI.reset)\(includeMic ? " \(ANSI.dim)+ micrófono\(ANSI.reset)" : "")"
        )
        let result = runRecording(
            targetIDs: targetIDs, label: targetLabel, includeMic: includeMic,
            options: options, outputDirectory: outputDirectory,
            stdinIsTTY: stdinIsTTY, stdoutIsTTY: stdoutIsTTY, returnToMenu: true)
        if result.next == .quit { break }
    }
    shutdown(0)
} else {
    let targetIDs: [AudioObjectID]?
    let targetLabel: String
    if options.systemWide {
        targetIDs = nil
        targetLabel = "sistema"
    } else {
        let resolved = resolveByName(options.appQuery ?? "")
        targetIDs = resolved.0
        targetLabel = resolved.1
    }

    var includeMic: Bool
    if let flag = options.mic {
        includeMic = flag
    } else if stdinIsTTY && stdoutIsTTY {
        let choice = chooseMic(allowBack: false)
        if choice == .quit { shutdown(0) }
        includeMic = choice == .yes
    } else {
        includeMic = true
    }
    if includeMic && !ensureMicrophonePermission() {
        if options.mic == true { shutdown(1) }
        print(" \(ANSI.yellow)! sin acceso al micrófono: grabo solo el audio de la app\(ANSI.reset)")
        includeMic = false
    }

    var lastSuccess = false
    while terminationRequested == 0 {
        let result = runRecording(
            targetIDs: targetIDs, label: targetLabel, includeMic: includeMic,
            options: options, outputDirectory: outputDirectory,
            stdinIsTTY: stdinIsTTY, stdoutIsTTY: stdoutIsTTY, returnToMenu: false)
        lastSuccess = result.success
        if result.next == .quit { break }
    }
    shutdown(lastSuccess ? 0 : 1)
}
