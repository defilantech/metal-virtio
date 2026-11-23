import XCTest

/// A selector argument (respondsToSelector:, methodSignatureForSelector:) registers its name with the
/// Objective-C runtime; a guest may only name selectors metal-cpp itself sends.
final class SelectorArgumentTests: XCTestCase {
    var h: MsgExecHarness!

    override func setUp() { h = MsgExecHarness() }

    private func sel(_ name: String) -> MsgExecHarness.Arg { MsgExecHarness.Arg(kind: UInt8(ascii: "S"), bytes: Array(name.utf8)) }

    func testAllowlistedSelectorIsAccepted() {
        let r = h.run(h.msg(h.string("hello"), "respondsToSelector:", [sel("length")]))
        XCTAssertEqual(r.err, 0, r.error)
    }

    func testUnknownSelectorIsRefused() {
        let r = h.run(h.msg(h.string("hello"), "respondsToSelector:", [sel("mvgpuTestSelectorNobodyHas\(UUID().uuidString.prefix(8)):")]))
        XCTAssertNotEqual(r.err, 0, "a selector outside metal-cpp was registered")
        XCTAssertTrue(r.error.contains("selector"), r.error)
    }

    func testDeniedSelectorIsRefusedAsAnArgumentToo() {
        let r = h.run(h.msg(h.string("hello"), "methodSignatureForSelector:", result: h.handle(), [sel("release")]))
        XCTAssertNotEqual(r.err, 0, "a denied selector was accepted as an argument")
    }
}
