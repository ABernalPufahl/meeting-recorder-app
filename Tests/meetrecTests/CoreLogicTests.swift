import XCTest

@testable import meetrec

final class CoreLogicTests: XCTestCase {

    // MARK: - displayWidth

    func testDisplayWidthAscii() {
        XCTAssertEqual(displayWidth(of: "a"), 1)
        XCTAssertEqual(displayWidth(of: "Z"), 1)
        XCTAssertEqual(displayWidth(of: " "), 1)
    }

    func testDisplayWidthWideCJK() {
        XCTAssertEqual(displayWidth(of: "中"), 2)  // CJK
        XCTAssertEqual(displayWidth(of: "あ"), 2)  // Hiragana
        XCTAssertEqual(displayWidth(of: "한"), 2)  // Hangul
    }

    func testDisplayWidthEmoji() {
        XCTAssertEqual(displayWidth(of: "👍"), 2)
        XCTAssertEqual(displayWidth(of: "🎙"), 2)
    }

    func testDisplayWidthCombiningIsZero() {
        // Marca combinante (acento agudo): ancho cero por sí sola.
        XCTAssertEqual(displayWidth(of: "\u{0301}"), 0)
    }

    // MARK: - fitToWidth

    func testFitToWidthKeepsShortLine() {
        let line = "hello"
        XCTAssertEqual(fitToWidth(line, columns: 80), "hello")
    }

    func testFitToWidthTreatsEscapesAsZeroWidth() {
        // La línea "visible" es "hi" pero lleva códigos de color: no debe cortar.
        let colored = "\u{1B}[31mhi\u{1B}[0m"
        XCTAssertEqual(fitToWidth(colored, columns: 80), colored)
    }

    func testFitToWidthTruncatesWithEllipsis() {
        let line = String(repeating: "a", count: 30)
        let fitted = fitToWidth(line, columns: 12)  // hardLimit = 11
        XCTAssertTrue(fitted.hasSuffix("…"))
        let aCount = fitted.filter { $0 == "a" }.count
        XCTAssertEqual(aCount, 11)
    }

    func testFitToWidthWideCharsCountAsTwo() {
        // 6 caracteres CJK = 12 celdas; con columns=9 (hardLimit 8) entran 4.
        let line = String(repeating: "中", count: 6)
        let fitted = fitToWidth(line, columns: 9)
        XCTAssertTrue(fitted.hasSuffix("…"))
        let wide = fitted.filter { $0 == "中" }.count
        XCTAssertEqual(wide, 4)
    }

    // MARK: - Formateo

    func testFormatDuration() {
        XCTAssertEqual(formatDuration(0), "00:00:00")
        XCTAssertEqual(formatDuration(61), "00:01:01")
        XCTAssertEqual(formatDuration(3661), "01:01:01")
    }

    func testFormatBytes() {
        XCTAssertEqual(formatBytes(0), "0.0 MB")
        XCTAssertEqual(formatBytes(1_500_000), "1.5 MB")
        XCTAssertEqual(formatBytes(2_500_000_000), "2.50 GB")
    }

    func testDecibels() {
        XCTAssertEqual(decibels(0), -99)  // silencio → piso
        XCTAssertEqual(decibels(1.0), 0, accuracy: 0.001)  // fondo de escala → 0 dB
        XCTAssertEqual(decibels(0.5), -6.0206, accuracy: 0.01)
    }

    func testMeterBarWidth() {
        // El ancho visible (glifos de barra) debe ser exactamente `width`.
        let bar = meterBar(db: -20, width: 20)
        let glyphs = bar.filter { "░▒▓█".contains($0) }.count
        XCTAssertEqual(glyphs, 20)
    }

    // MARK: - Saneado

    func testSanitizeForFileName() {
        XCTAssertEqual(sanitizeForFileName("Firefox"), "Firefox")
        XCTAssertEqual(sanitizeForFileName("a b/c"), "a-b-c")
        XCTAssertEqual(sanitizeForFileName("Google Meet"), "Google-Meet")
    }

    func testSanitizeForDisplayStripsControlChars() {
        let hostile = "ev\u{1B}[31mil\u{07}"  // ESC + BEL
        let safe = AudioProcessList.sanitizeForDisplay(hostile)
        XCTAssertFalse(safe.unicodeScalars.contains { $0.value == 0x1B })
        XCTAssertFalse(safe.unicodeScalars.contains { $0.value == 0x07 })
        XCTAssertEqual(safe, "ev[31mil")
    }
}
