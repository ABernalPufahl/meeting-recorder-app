import Foundation

// Escritor WAV PCM 24-bit incremental y resistente a cortes:
//  - archivo con permisos 0600 (solo tu usuario puede leerlo)
//  - el header se re-escribe cada ~1 s, así el archivo es reproducible
//    hasta el último segundo aunque el proceso muera de golpe
//  - fsync periódico para no perder más que unos segundos ante un apagón

struct WavWriterError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

final class WavWriter {
    static let bytesPerSample = 3  // 24-bit

    let url: URL
    let sampleRate: Int
    let channels: Int

    private let fd: Int32
    private(set) var dataBytes: UInt64 = 0
    private(set) var clippedSamples: UInt64 = 0
    private var bytesSinceHeaderPatch: UInt64 = 0
    private var bytesSinceSync: UInt64 = 0
    private var scratch: [UInt8] = []
    private var finished = false
    // finish() puede llegar desde el hilo principal mientras el hilo escritor
    // está en append(); el lock los hace mutuamente excluyentes.
    private let ioLock = NSLock()

    private var byteRate: Int { sampleRate * channels * Self.bytesPerSample }

    init(url: URL, sampleRate: Int, channels: Int) throws {
        self.url = url
        self.sampleRate = sampleRate
        self.channels = channels
        // O_EXCL: nunca pisar un archivo existente; O_NOFOLLOW: no seguir symlinks.
        fd = url.path.withCString {
            open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            throw WavWriterError(
                message:
                    "no pude crear el archivo \(url.path): \(String(cString: strerror(errno)))")
        }
        let header = Self.header(sampleRate: sampleRate, channels: channels, dataBytes: 0)
        try header.withUnsafeBytes { try writeAll($0.baseAddress!, $0.count) }
    }

    static func header(sampleRate: Int, channels: Int, dataBytes: UInt64) -> [UInt8] {
        let blockAlign = channels * bytesPerSample
        let byteRate = sampleRate * blockAlign
        var header: [UInt8] = []
        header.reserveCapacity(44)
        header += Array("RIFF".utf8)
        header += le32(UInt32(clamping: dataBytes &+ 36))
        header += Array("WAVE".utf8)
        header += Array("fmt ".utf8)
        header += le32(16)
        header += le16(1)  // PCM lineal
        header += le16(UInt16(channels))
        header += le32(UInt32(sampleRate))
        header += le32(UInt32(byteRate))
        header += le16(UInt16(blockAlign))
        header += le16(24)  // bits por muestra
        header += Array("data".utf8)
        header += le32(UInt32(clamping: dataBytes))
        return header
    }

    // Muestras float32 intercaladas [-1, 1] → PCM 24-bit little-endian.
    func append(interleaved samples: [Float]) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard !finished, !samples.isEmpty else { return }
        let byteCount = samples.count * Self.bytesPerSample
        if scratch.count < byteCount {
            scratch = [UInt8](repeating: 0, count: byteCount)
        }
        var clipped: UInt64 = 0
        scratch.withUnsafeMutableBufferPointer { out in
            samples.withUnsafeBufferPointer { input in
                var offset = 0
                for sample in input {
                    var value = sample
                    if value > 1.0 {
                        value = 1.0
                        clipped += 1
                    } else if value < -1.0 {
                        value = -1.0
                        clipped += 1
                    }
                    let scaled = Int32((value * 8_388_607.0).rounded())
                    out[offset] = UInt8(truncatingIfNeeded: scaled)
                    out[offset + 1] = UInt8(truncatingIfNeeded: scaled >> 8)
                    out[offset + 2] = UInt8(truncatingIfNeeded: scaled >> 16)
                    offset += 3
                }
            }
        }
        clippedSamples &+= clipped
        try scratch.withUnsafeBytes { try writeAll($0.baseAddress!, byteCount) }
        dataBytes &+= UInt64(byteCount)
        bytesSinceHeaderPatch &+= UInt64(byteCount)
        bytesSinceSync &+= UInt64(byteCount)

        if bytesSinceHeaderPatch >= UInt64(byteRate) {
            patchHeader()
            bytesSinceHeaderPatch = 0
        }
        if bytesSinceSync >= UInt64(10 * byteRate) {
            fsync(fd)
            bytesSinceSync = 0
        }
    }

    func finish() {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard !finished else { return }
        finished = true
        patchHeader()
        _ = fcntl(fd, F_FULLFSYNC)
        close(fd)
    }

    private func patchHeader() {
        var riffSize = UInt32(clamping: dataBytes &+ 36).littleEndian
        _ = withUnsafeBytes(of: &riffSize) { pwrite(fd, $0.baseAddress, 4, 4) }
        var dataSize = UInt32(clamping: dataBytes).littleEndian
        _ = withUnsafeBytes(of: &dataSize) { pwrite(fd, $0.baseAddress, 4, 40) }
    }

    private func writeAll(_ pointer: UnsafeRawPointer, _ count: Int) throws {
        var written = 0
        while written < count {
            let result = write(fd, pointer + written, count - written)
            if result > 0 {
                written += result
            } else if result < 0 && errno == EINTR {
                continue
            } else {
                throw WavWriterError(
                    message:
                        "error escribiendo el archivo (¿disco lleno?): \(String(cString: strerror(errno)))"
                )
            }
        }
    }
}

private func le16(_ value: UInt16) -> [UInt8] {
    [UInt8(value & 0xFF), UInt8(value >> 8)]
}

private func le32(_ value: UInt32) -> [UInt8] {
    [
        UInt8(value & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 24) & 0xFF),
    ]
}
