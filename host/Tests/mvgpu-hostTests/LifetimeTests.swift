import XCTest

/// Object lifetime belongs to the guest runtime's handle table (`__mtlcpp_drop`), never to messages a guest
/// names: a raw release, autorelease or second init on a live object is a use-after-free in the executor.
/// Introspection that leaks host addresses (hash, description) and calls that reach host files or Mach
/// ports (newDefaultLibrary, newSharedTextureHandle) stay off the wire too.
final class LifetimeTests: XCTestCase {
    var h: MsgExecHarness!

    override func setUp() { h = MsgExecHarness() }

    private func assertRefused(_ r: MsgExecHarness.Reply, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotEqual(r.err, 0, "\(what) ran", file: file, line: line)
        XCTAssertTrue(r.error.contains("is not allowed"), "\(what): \(r.error)", file: file, line: line)
    }

    func testStringWithCStringReturnsAHandle() {
        let s = h.string("hello")
        XCTAssertEqual(h.length(s), 5)
    }

    func testRawReleaseIsRefused() {
        let s = h.string("hello")
        assertRefused(h.run(h.msg(s, "release")), "-release")
        XCTAssertEqual(h.length(s), 5, "the object must still be alive")
    }

    func testRawRetainIsRefused() {
        let s = h.string("hello")
        assertRefused(h.run(h.msg(s, "retain")), "-retain")
        XCTAssertEqual(h.length(s), 5)
    }

    func testAutoreleaseIsRefused() {
        let s = h.string("hello")
        assertRefused(h.run(h.msg(s, "autorelease")), "-autorelease")
        XCTAssertEqual(h.length(s), 5)
    }

    func testRetainCountIsRefused() {
        assertRefused(h.run(h.msg(h.string("hello"), "retainCount")), "-retainCount")
    }

    func testAutoreleasePoolIsRefused() {
        let p = h.handle()
        let r = h.run(h.classMsg("NSAutoreleasePool", "alloc", result: p))
        XCTAssertNotEqual(r.err, 0, "+[NSAutoreleasePool alloc] ran")
    }

    func testInitOnAnInitializedObjectIsRefused() {
        let s = h.string("hello")
        assertRefused(h.run(h.msg(s, "init", result: h.handle())), "-init on an initialized object")
        XCTAssertEqual(h.length(s), 5)
    }

    func testMessageToAnUninitializedObjectIsRefused() {
        let a = h.handle()
        XCTAssertEqual(h.run(h.classMsg("MTLCompileOptions", "alloc", result: a)).err, 0)
        assertRefused(h.run(h.msg(a, "fastMathEnabled")), "a getter on an object that was never initialized")
    }

    func testAllocThenInitOnceIsAccepted() {
        let a = h.handle(), o = h.handle()
        XCTAssertEqual(h.run(h.classMsg("MTLCompileOptions", "alloc", result: a)).err, 0)
        let r = h.run(h.msg(a, "init", result: o))
        XCTAssertEqual(r.err, 0, r.error)
        XCTAssertEqual(h.run(h.msg(o, "fastMathEnabled")).err, 0, "the initialized object works")
        assertRefused(h.run(h.msg(o, "init", result: h.handle())), "a second -init")
    }

    func testHashAndDescriptionAreRefused() {
        let s = h.string("hello")
        assertRefused(h.run(h.msg(s, "hash")), "-hash")
        assertRefused(h.run(h.msg(s, "description", result: h.handle())), "-description")
    }

    func testNewDefaultLibraryIsRefused() {
        let d = h.device()
        assertRefused(h.run(h.msg(d, "newDefaultLibrary", result: h.handle())), "-newDefaultLibrary")
    }

    func testNewSharedTextureHandleIsRefused() {
        let d = h.device(), desc = h.handle(), tex = h.handle()
        let mk = h.classMsg("MTLTextureDescriptor", "texture2DDescriptorWithPixelFormat:width:height:mipmapped:",
                            result: desc, [.u64(70), .u64(4), .u64(4), .bool(false)])
        XCTAssertEqual(h.run(mk).err, 0, "descriptor")
        let t = h.run(h.msg(d, "newTextureWithDescriptor:", result: tex, [.object(desc)]))
        XCTAssertEqual(t.err, 0, "texture: \(t.error)")
        assertRefused(h.run(h.msg(tex, "newSharedTextureHandle", result: h.handle())), "-newSharedTextureHandle")
    }
}
