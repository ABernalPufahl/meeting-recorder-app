import Foundation
import XCTest

@testable import meetrec

final class WavWriterTests: XCTestCase {

    private func tempURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meetrec-test-\(UUID().uuidString).wav")
    }

    private func readUInt32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) | UInt32(data[offset + 1]) << 8 | UInt32(data[offset + 2]) << 16
            | UInt32(data[offset + 3]) << 24
    }

    private func readUInt16LE(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
    }

    func testHeaderAndDataSize() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try WavWriter(url: url, sampleRate: 48000, channels: 2)
        try writer.append(interleaved: [0.0, 0.0, 0.5, -0.5])  // 2 frames estéreo = 4 muestras
        writer.finish()

        XCTAssertEqual(writer.dataBytes, 12)  // 4 muestras * 3 bytes (24-bit)

        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count, 44 + 12)  // header WAV + datos

        XCTAssertEqual(String(bytes: data[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(bytes: data[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(readUInt16LE(data, 22), 2)  // canales
        XCTAssertEqual(readUInt32LE(data, 24), 48000)  // sample rate
        XCTAssertEqual(readUInt16LE(data, 34), 24)  // bits por muestra
        XCTAssertEqual(readUInt32LE(data, 40), 12)  // tamaño del bloque data
    }

    func testClippingIsCounted() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try WavWriter(url: url, sampleRate: 48000, channels: 2)
        try writer.append(interleaved: [2.0, -2.0, 0.1, 0.1])  // 2 muestras fuera de rango
        writer.finish()

        XCTAssertEqual(writer.clippedSamples, 2)
    }

    func testRefusesToOverwriteExistingFile() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        FileManager.default.createFile(atPath: url.path, contents: Data([0x00]))
        // O_EXCL: nunca pisar un archivo existente.
        XCTAssertThrowsError(try WavWriter(url: url, sampleRate: 48000, channels: 2))
    }
}
