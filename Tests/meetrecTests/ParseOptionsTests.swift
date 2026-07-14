import XCTest

@testable import meetrec

final class ParseOptionsTests: XCTestCase {

    private func parse(_ args: [String]) -> Options? {
        if case .options(let options) = parseOptions(args) { return options }
        return nil
    }

    func testEmptyIsInteractiveDefaults() {
        let options = parse([])
        XCTAssertNotNil(options)
        XCTAssertNil(options?.appQuery)
        XCTAssertFalse(options?.systemWide ?? true)
        XCTAssertNil(options?.mic)
        XCTAssertEqual(options?.micGain, 1.0)
    }

    func testAppAndNoMic() {
        let options = parse(["--app", "Firefox", "--no-mic"])
        XCTAssertEqual(options?.appQuery, "Firefox")
        XCTAssertEqual(options?.mic, false)
    }

    func testEqualsForm() {
        let options = parse(["--app=Firefox", "--mic-gain=2.5"])
        XCTAssertEqual(options?.appQuery, "Firefox")
        XCTAssertEqual(options?.micGain, 2.5)
    }

    func testShortFlags() {
        XCTAssertEqual(parse(["-l"])?.list, true)
        XCTAssertEqual(parse(["-a"])?.all, true)
    }

    func testNewFlags() {
        let options = parse(["--json", "--quiet", "--no-color", "--plain"])
        XCTAssertEqual(options?.json, true)
        XCTAssertEqual(options?.quiet, true)
        XCTAssertEqual(options?.noColor, true)
        XCTAssertEqual(options?.plain, true)
    }

    func testHelpAndVersion() {
        if case .help = parseOptions(["--help"]) {} else { XCTFail("expected .help") }
        if case .help = parseOptions(["-h"]) {} else { XCTFail("expected .help") }
        if case .version = parseOptions(["--version"]) {} else { XCTFail("expected .version") }
        if case .version = parseOptions(["-V"]) {} else { XCTFail("expected .version") }
    }

    func testUnknownFlagFails() {
        if case .failure(_, let code) = parseOptions(["--nope"]) {
            XCTAssertEqual(code, 2)
        } else {
            XCTFail("expected .failure")
        }
    }

    func testMicGainOutOfRangeFails() {
        for bad in ["0", "9", "-1", "abc"] {
            if case .failure = parseOptions(["--mic-gain", bad]) {} else {
                XCTFail("expected failure for --mic-gain \(bad)")
            }
        }
    }

    func testMicGainBoundsAccepted() {
        XCTAssertEqual(parse(["--mic-gain", "8"])?.micGain, 8)
        XCTAssertEqual(parse(["--mic-gain", "0.1"])?.micGain, 0.1)
    }

    func testSecondsMustBePositive() {
        if case .failure = parseOptions(["--seconds", "0"]) {} else { XCTFail("expected failure") }
        if case .failure = parseOptions(["--seconds", "-5"]) {} else { XCTFail("expected failure") }
        XCTAssertEqual(parse(["--seconds", "7200"])?.seconds, 7200)
    }

    func testMissingValueFails() {
        if case .failure = parseOptions(["--app"]) {} else { XCTFail("expected failure") }
        // Un flag no puede consumir otro flag como valor.
        if case .failure = parseOptions(["--app", "--system"]) {} else { XCTFail("expected failure") }
    }
}
