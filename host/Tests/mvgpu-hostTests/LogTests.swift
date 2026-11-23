import XCTest

@testable import mvgpu_host

/// Guest-controlled text reaches the host's log (context names, compiler output that echoes guest source,
/// executor messages): control characters and terminal escapes are escaped, long lines are cut, and a
/// guest cannot flood the log.
final class LogTests: XCTestCase {
    func testControlCharactersAreEscaped() {
        XCTAssertEqual(safeLogText("a\nb\r\tc\u{1b}[31md\u{7f}"), "a\\nb\\r\\tc\\u{1b}[31md\\u{7f}")
        XCTAssertEqual(safeLogText("plain text, 100% ok"), "plain text, 100% ok")
    }

    func testLongLinesAreCut() {
        let s = safeLogText(String(repeating: "x", count: 5000))
        XCTAssertTrue(s.hasPrefix(String(repeating: "x", count: 1000)))
        XCTAssertTrue(s.hasSuffix("... (4000 more)"), String(s.suffix(30)))
    }

    func testFloodIsLimitedPerSecond() {
        let l = LogLimiter(perSecond: 200)
        var admitted = 0
        for _ in 0..<250 where l.admit(at: 10.0).admit { admitted += 1 }
        XCTAssertEqual(admitted, 200)
        let next = l.admit(at: 11.0)
        XCTAssertTrue(next.admit)
        XCTAssertEqual(next.suppressedBefore, 50, "the next second's first line says how many were dropped")
        XCTAssertEqual(l.admit(at: 11.1).suppressedBefore, 0)
    }
}
