import Foundation
import XCTest

/// Objective-C type encodings reduce every object parameter to `@`, so the executor must check each object
/// argument against the class or protocol metal-cpp declares for it: Metal reads its own classes'
/// internals at fixed offsets, and a wrong-class object makes it follow pointers the guest wrote.
final class ArgumentClassTests: XCTestCase {
    var h: MsgExecHarness!
    var dev: UInt64 = 0, enc: UInt64 = 0, buf: UInt64 = 0

    override func setUp() {
        h = MsgExecHarness()
        dev = h.device()
        let q = h.handle(), cb = h.handle()
        enc = h.handle()
        buf = h.handle()
        XCTAssertEqual(h.run(h.msg(dev, "newCommandQueue", result: q)).err, 0)
        XCTAssertEqual(h.run(h.msg(q, "commandBuffer", result: cb)).err, 0)
        XCTAssertEqual(h.run(h.msg(cb, "computeCommandEncoder", result: enc)).err, 0)
        XCTAssertEqual(h.run(h.msg(dev, "newBufferWithLength:options:", result: buf, [.u64(256), .u64(0)])).err, 0)
    }

    private func assertTypeRefused(_ r: MsgExecHarness.Reply, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotEqual(r.err, 0, "\(what) ran", file: file, line: line)
        XCTAssertTrue(r.error.contains("argument type"), "\(what): \(r.error)", file: file, line: line)
    }

    private func pipeline() -> UInt64 {
        let src = h.string("kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i; }")
        let lib = h.handle(), fn = h.handle(), ps = h.handle()
        let l = h.run(h.msg(dev, "newLibraryWithSource:options:error:", result: lib, [.object(src), .null, .null]))
        XCTAssertEqual(l.err, 0, l.error)
        XCTAssertEqual(h.run(h.msg(lib, "newFunctionWithName:", result: fn, [.object(h.string("k"))])).err, 0)
        let p = h.run(h.msg(dev, "newComputePipelineStateWithFunction:error:", result: ps, [.object(fn), .null]))
        XCTAssertEqual(p.err, 0, p.error)
        return ps
    }

    // MARK: controls

    func testRealPipelineStateIsAccepted() {
        let r = h.run(h.msg(enc, "setComputePipelineState:", [.object(pipeline())]))
        XCTAssertEqual(r.err, 0, r.error)
    }

    func testRealBufferIsAccepted() {
        let r = h.run(h.msg(enc, "setBuffer:offset:atIndex:", [.object(buf), .u64(0), .u64(0)]))
        XCTAssertEqual(r.err, 0, r.error)
    }

    func testNilObjectIsStillAccepted() {
        let r = h.run(h.msg(enc, "setBuffer:offset:atIndex:", [.object(0), .u64(0), .u64(0)]))
        XCTAssertEqual(r.err, 0, r.error)
    }

    // MARK: wrong class

    func testPipelineStateSlotRejectsAString() {
        let s = h.string(String(repeating: "A", count: 511))
        assertTypeRefused(h.run(h.msg(enc, "setComputePipelineState:", [.object(s)])), "an NSString as a pipeline state")
    }

    func testUseResourceRejectsAString() {
        let s = h.string("not a resource")
        assertTypeRefused(h.run(h.msg(enc, "useResource:usage:", [.object(s), .u64(1)])), "an NSString as a resource")
    }

    func testSetTextureRejectsABuffer() {
        assertTypeRefused(h.run(h.msg(enc, "setTexture:atIndex:", [.object(buf), .u64(0)])), "a buffer as a texture")
    }

    func testSetBufferRejectsAString() {
        let s = h.string("not a buffer")
        assertTypeRefused(h.run(h.msg(enc, "setBuffer:offset:atIndex:", [.object(s), .u64(0), .u64(0)])), "an NSString as a buffer")
    }

    func testSetSamplerStateRejectsANumber() {
        let n = h.handle()
        XCTAssertEqual(h.run(h.classMsg("NSNumber", "numberWithUnsignedInt:", result: n, [.value([7, 0, 0, 0])])).err, 0)
        assertTypeRefused(h.run(h.msg(enc, "setSamplerState:atIndex:", [.object(n), .u64(0)])), "an NSNumber as a sampler")
    }

    func testObjectArrayElementIsChecked() {
        let s = h.string("not a buffer")
        let offsets = MsgExecHarness.Arg(kind: UInt8(ascii: "Z"), bytes: [UInt8](repeating: 0, count: 16))
        let range = MsgExecHarness.Arg.value([0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0])
        let r = h.run(h.msg(enc, "setBuffers:offsets:withRange:", [.objects([buf, s]), offsets, range]))
        assertTypeRefused(r, "an NSString in a buffer array")
    }

    // MARK: the table itself

    /// Every expected type the generated allowlist names must exist on this Mac, or the executor would
    /// refuse that method for everyone (it fails closed on a name it cannot resolve).
    func testEveryExpectedTypeResolves() throws {
        let inc = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/MsgExec/mtlcpp_allowlist.inc")
        let text = try String(contentsOf: inc, encoding: .utf8)
        let rows = text.split(separator: "\n").filter { $0.hasPrefix("    {\"") && $0.filter { $0 == "\"" }.count >= 6 }
        var names = Set<String>()
        for row in rows {
            let fields = row.split(separator: "\"", omittingEmptySubsequences: false)
            guard fields.count >= 6 else { continue }
            for t in fields[5].split(separator: ",") where t != "*" { names.insert(String(t)) }
        }
        XCTAssertGreaterThan(names.count, 20, "the table carries expected types")
        // NSArray<P>: an array whose elements must conform to protocol P.
        let missing = names.filter { n in
            if n.hasPrefix("NSArray<") && n.hasSuffix(">") { return NSProtocolFromString(String(n.dropFirst(8).dropLast())) == nil }
            return NSProtocolFromString(n) == nil && NSClassFromString(n) == nil
        }.sorted()
        XCTAssertEqual(missing, [], "expected types that resolve to nothing on this Mac")
    }
}
