import XCTest

/// Release Metal does not range-check encoder argument indexes (natively: index 1,000 returns "normally",
/// 1,000,000 dies with SIGBUS), so the executor checks every argument-table index and range a guest
/// passes to an encoder, an argument table or an indirect command against Metal's limits. Other
/// methods with "index" in their name (NSArray objectAtIndex:) are not affected.
final class IndexTests: XCTestCase {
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

    private func assertIndexRefused(_ r: MsgExecHarness.Reply, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotEqual(r.err, 0, "\(what) ran", file: file, line: line)
        XCTAssertTrue(r.error.contains("index") || r.error.contains("range") || r.error.contains("length"), "\(what): \(r.error)", file: file, line: line)
    }

    private func range(_ loc: UInt64, _ len: UInt64) -> MsgExecHarness.Arg {
        .value(withUnsafeBytes(of: loc.littleEndian) { Array($0) } + withUnsafeBytes(of: len.littleEndian) { Array($0) })
    }

    func testBufferIndexAtTheLimitIsRefused() {
        XCTAssertEqual(h.run(h.msg(enc, "setBuffer:offset:atIndex:", [.object(buf), .u64(0), .u64(30)])).err, 0)
        assertIndexRefused(h.run(h.msg(enc, "setBuffer:offset:atIndex:", [.object(buf), .u64(0), .u64(31)])), "buffer index 31")
    }

    func testBytesIndexAtTheLimitIsRefused() {
        let bytes = MsgExecHarness.Arg(kind: UInt8(ascii: "Z"), bytes: [1, 2, 3, 4])
        XCTAssertEqual(h.run(h.msg(enc, "setBytes:length:atIndex:", [bytes, .u64(4), .u64(30)])).err, 0)
        assertIndexRefused(h.run(h.msg(enc, "setBytes:length:atIndex:", [bytes, .u64(4), .u64(31)])), "bytes index 31")
    }

    func testTextureIndexAtTheLimitIsRefused() {
        XCTAssertEqual(h.run(h.msg(enc, "setTexture:atIndex:", [.object(0), .u64(127)])).err, 0)
        assertIndexRefused(h.run(h.msg(enc, "setTexture:atIndex:", [.object(0), .u64(128)])), "texture index 128")
    }

    func testSamplerIndexAtTheLimitIsRefused() {
        XCTAssertEqual(h.run(h.msg(enc, "setSamplerState:atIndex:", [.object(0), .u64(15)])).err, 0)
        assertIndexRefused(h.run(h.msg(enc, "setSamplerState:atIndex:", [.object(0), .u64(16)])), "sampler index 16")
    }

    func testThreadgroupMemoryIsCheckedOnTheMetalCppPath() {
        XCTAssertEqual(h.run(h.msg(enc, "setThreadgroupMemoryLength:atIndex:", [.u64(16), .u64(0)])).err, 0)
        assertIndexRefused(h.run(h.msg(enc, "setThreadgroupMemoryLength:atIndex:", [.u64(16), .u64(31)])), "threadgroup memory index 31")
        assertIndexRefused(h.run(h.msg(enc, "setThreadgroupMemoryLength:atIndex:", [.u64(8), .u64(0)])), "threadgroup memory length 8")
        assertIndexRefused(h.run(h.msg(enc, "setThreadgroupMemoryLength:atIndex:", [.u64(1 << 20), .u64(0)])), "threadgroup memory length 1 MiB")
    }

    func testRangeBeyondTheTableIsRefused() {
        let offsets = MsgExecHarness.Arg(kind: UInt8(ascii: "Z"), bytes: [UInt8](repeating: 0, count: 16))
        XCTAssertEqual(h.run(h.msg(enc, "setBuffers:offsets:withRange:", [.objects([buf, buf]), offsets, range(29, 2)])).err, 0)
        assertIndexRefused(h.run(h.msg(enc, "setBuffers:offsets:withRange:", [.objects([buf, buf]), offsets, range(30, 2)])), "buffers 30..31")
    }

    func testArrayObjectAtIndexIsNotAffected() {
        let all = h.handle(), first = h.handle()
        XCTAssertEqual(h.run(h.function("MTLCopyAllDevices", result: all)).err, 0)
        let r = h.run(h.msg(all, "objectAtIndex:", result: first, [.u64(0)]))
        XCTAssertEqual(r.err, 0, r.error)
    }
}
