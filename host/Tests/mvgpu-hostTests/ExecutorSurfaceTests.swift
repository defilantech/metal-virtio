import XCTest

/// Re-review findings on the metal-cpp path. Release Metal writes and reads CPU-side tables at whatever
/// index, offset or range it is given (N2), takes raw MTLResourceID numbers that it dereferences (N3), and
/// takes NSArrays without looking at their elements (N10); a compile macro reaches the compiler's command
/// line (N9). What MLX and the project's own tests need is kept and checked; the rest is off the allowlist.
final class ExecutorSurfaceTests: XCTestCase {
    var h: MsgExecHarness!
    var dev: UInt64 = 0

    override func setUp() {
        h = MsgExecHarness()
        dev = h.device()
    }

    private func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private func range(_ loc: UInt64, _ len: UInt64) -> MsgExecHarness.Arg { .value(le64(loc) + le64(len)) }

    @discardableResult
    private func ok(_ m: MsgExecHarness.Message, _ what: String, file: StaticString = #filePath, line: UInt = #line) -> MsgExecHarness.Reply {
        let r = h.run(m)
        XCTAssertEqual(r.err, 0, "\(what): \(r.error)", file: file, line: line)
        return r
    }

    private func refused(_ m: MsgExecHarness.Message, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let r = h.run(m)
        XCTAssertNotEqual(r.err, 0, "\(what) ran", file: file, line: line)
    }

    private func notAllowed(_ m: MsgExecHarness.Message, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let r = h.run(m)
        XCTAssertNotEqual(r.err, 0, "\(what) ran", file: file, line: line)
        XCTAssertTrue(r.error.contains("not allowed"), "\(what): \(r.error)", file: file, line: line)
    }

    private func make(_ cls: String) -> UInt64 {
        let a = h.handle(), o = h.handle()
        ok(h.classMsg(cls, "alloc", result: a), "\(cls) alloc")
        ok(h.msg(a, "init", result: o), "\(cls) init")
        return o
    }

    private func computeEncoder() -> UInt64 {
        let q = h.handle(), cb = h.handle(), enc = h.handle()
        ok(h.msg(dev, "newCommandQueue", result: q), "newCommandQueue")
        ok(h.msg(q, "commandBuffer", result: cb), "commandBuffer")
        ok(h.msg(cb, "computeCommandEncoder", result: enc), "computeCommandEncoder")
        return enc
    }

    private func buffer(_ n: UInt64) -> UInt64 {
        let b = h.handle()
        ok(h.msg(dev, "newBufferWithLength:options:", result: b, [.u64(n), .u64(0)]), "newBufferWithLength")
        return b
    }

    private func function(_ src: String, _ name: String) -> UInt64 {
        let s = h.string(src), lib = h.handle(), n = h.string(name), fn = h.handle()
        ok(h.msg(dev, "newLibraryWithSource:options:error:", result: lib, [.object(s), .null, .null]), "newLibraryWithSource")
        ok(h.msg(lib, "newFunctionWithName:", result: fn, [.object(n)]), "newFunctionWithName")
        return fn
    }

    private func array(_ objs: [UInt64]) -> UInt64 {
        let a = h.handle()
        ok(h.classMsg("NSArray", "arrayWithObjects:count:", result: a, [.objects(objs), .u64(UInt64(objs.count))]), "NSArray")
        return a
    }

    // MARK: N2, families taken off the allowlist

    func testFunctionTableBindingIsNotAllowed() {
        let enc = computeEncoder()
        notAllowed(h.msg(enc, "setVisibleFunctionTables:withBufferRange:", [.objects([0]), range(1000, 1)]), "setVisibleFunctionTables")
        notAllowed(h.msg(enc, "setIntersectionFunctionTables:withBufferRange:", [.objects([0]), range(1000, 1)]), "setIntersectionFunctionTables")
    }

    func testIndirectCommandBuffersAreNotAllowed() {
        let d = make("MTLIndirectCommandBufferDescriptor")
        notAllowed(h.msg(dev, "newIndirectCommandBufferWithDescriptor:maxCommandCount:options:", result: h.handle(), [.object(d), .u64(1), .u64(0)]), "new ICB")
    }

    func testViewPoolsRateMapsAndCountersAreNotAllowed() {
        notAllowed(h.msg(dev, "newTextureViewPoolWithDescriptor:error:", result: h.handle(), [.object(make("MTLResourceViewPoolDescriptor")), .null]), "view pool")
        notAllowed(h.msg(dev, "newRasterizationRateMapWithDescriptor:", result: h.handle(), [.object(make("MTLRasterizationRateMapDescriptor"))]), "rate map")
        notAllowed(h.msg(dev, "newCounterSampleBufferWithDescriptor:error:", result: h.handle(), [.object(make("MTLCounterSampleBufferDescriptor")), .null]), "counter sample buffer")
    }

    func testBufferBackedTexturesAreNotAllowed() {
        let buf = buffer(1 << 16), td = h.handle()
        ok(h.classMsg("MTLTextureDescriptor", "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", result: td,
                      [.u64(70), .u64(16), .u64(16), .bool(false)]), "texture descriptor")
        notAllowed(h.msg(buf, "newTextureWithDescriptor:offset:bytesPerRow:", result: h.handle(), [.object(td), .u64(1 << 20), .u64(64)]), "texture over a buffer")
    }

    // MARK: N3

    func testRawResourceIDsAreNotAllowed() {
        let d = make("MTL4ArgumentTableDescriptor"), t = h.handle()
        ok(h.msg(d, "setMaxSamplerStateBindCount:", [.u64(1)]), "setMaxSamplerStateBindCount")
        ok(h.msg(d, "setMaxTextureBindCount:", [.u64(1)]), "setMaxTextureBindCount")
        ok(h.msg(dev, "newArgumentTableWithDescriptor:error:", result: t, [.object(d), .null]), "newArgumentTable")
        notAllowed(h.msg(t, "setSamplerState:atIndex:", [.u64(0x4141_4141), .u64(0)]), "MTL4 setSamplerState (raw id)")
        notAllowed(h.msg(t, "setTexture:atIndex:", [.u64(2), .u64(0)]), "MTL4 setTexture (raw id)")
        let sd = make("MTLSamplerDescriptor"), s = h.handle()
        ok(h.msg(sd, "setSupportArgumentBuffers:", [.bool(true)]), "setSupportArgumentBuffers")
        ok(h.msg(dev, "newSamplerStateWithDescriptor:", result: s, [.object(sd)]), "newSamplerState")
        notAllowed(h.msg(s, "gpuResourceID"), "gpuResourceID")
    }

    // MARK: N2, kept and checked

    private let boundKernel = "struct A { device float* p [[id(0)]]; };\nkernel void k(constant A& a [[buffer(0)]], device float* o [[buffer(1)]]) { o[0] = a.p[0]; }"

    func testArgumentEncoderOffsetMustFitTheBuffer() {
        let fn = function(boundKernel, "k"), ae = h.handle(), buf = buffer(16384)
        ok(h.msg(fn, "newArgumentEncoderWithBufferIndex:", result: ae, [.u64(0)]), "newArgumentEncoder")
        let len = h.run(h.msg(ae, "encodedLength")).u64 ?? 8
        refused(h.msg(ae, "setArgumentBuffer:offset:", [.object(buf), .u64(16384)]), "offset at the end")
        refused(h.msg(ae, "setArgumentBuffer:offset:", [.object(buf), .u64(16384 - len + 1)]), "offset one past room")
        ok(h.msg(ae, "setArgumentBuffer:offset:", [.object(buf), .u64(16384 - len)]), "last slot")
        ok(h.msg(ae, "setBuffer:offset:atIndex:", [.object(buf), .u64(0), .u64(0)]), "encode into the last slot")
    }

    func testArgumentEncoderArrayElementMustFitTheBuffer() {
        let fn = function(boundKernel, "k"), ae = h.handle(), buf = buffer(16384)
        ok(h.msg(fn, "newArgumentEncoderWithBufferIndex:", result: ae, [.u64(0)]), "newArgumentEncoder")
        refused(h.msg(ae, "setArgumentBuffer:startOffset:arrayElement:", [.object(buf), .u64(0), .u64(1 << 20)]), "element 2^20")
        refused(h.msg(ae, "setArgumentBuffer:startOffset:arrayElement:", [.object(buf), .u64(UInt64.max - 4), .u64(0)]), "overflowing start")
        ok(h.msg(ae, "setArgumentBuffer:startOffset:arrayElement:", [.object(buf), .u64(0), .u64(1)]), "element 1")
    }

    func testArgumentEncoderBufferIndexIsChecked() {
        let fn = function(boundKernel, "k")
        refused(h.msg(fn, "newArgumentEncoderWithBufferIndex:", result: h.handle(), [.u64(1_000_000)]), "buffer index 1,000,000")
    }

    func testDescriptorArrayIndexMustBeInRange() {
        let rp = h.handle(), colors = h.handle()
        ok(h.classMsg("MTLRenderPassDescriptor", "renderPassDescriptor", result: rp), "renderPassDescriptor")
        ok(h.msg(rp, "colorAttachments", result: colors), "colorAttachments")
        ok(h.msg(colors, "objectAtIndexedSubscript:", result: h.handle(), [.u64(7)]), "color attachment 7")
        refused(h.msg(colors, "objectAtIndexedSubscript:", result: h.handle(), [.u64(8)]), "color attachment 8")
        refused(h.msg(colors, "setObject:atIndexedSubscript:", [.null, .u64(1_000_000)]), "set color attachment 1,000,000")
        let vd = h.handle(), attrs = h.handle()
        ok(h.classMsg("MTLVertexDescriptor", "vertexDescriptor", result: vd), "vertexDescriptor")
        ok(h.msg(vd, "attributes", result: attrs), "attributes")
        ok(h.msg(attrs, "objectAtIndexedSubscript:", result: h.handle(), [.u64(30)]), "attribute 30")
        refused(h.msg(attrs, "objectAtIndexedSubscript:", result: h.handle(), [.u64(31)]), "attribute 31")
    }

    /// Metal asserts at a constant index of 65,536 (always on); the executor answers an error instead.
    func testFunctionConstantIndexIsChecked() {
        let cv = make("MTLFunctionConstantValues")
        let four = MsgExecHarness.Arg(kind: UInt8(ascii: "Z"), bytes: [1, 0, 0, 0])
        ok(h.msg(cv, "setConstantValue:type:atIndex:", [four, .u64(29), .u64(65_535)]), "index 65,535")
        refused(h.msg(cv, "setConstantValue:type:atIndex:", [four, .u64(29), .u64(65_536)]), "index 65,536")
        let eight = MsgExecHarness.Arg(kind: UInt8(ascii: "Z"), bytes: [UInt8](repeating: 0, count: 8))
        refused(h.msg(cv, "setConstantValues:type:withRange:", [eight, .u64(29), range(65_535, 2)]), "range 65,535..65,536")
    }

    // MARK: N10

    func testLinkedFunctionsTakeOnlyFunctions() {
        let lf = h.handle()
        ok(h.classMsg("MTLLinkedFunctions", "linkedFunctions", result: lf), "linkedFunctions")
        refused(h.msg(lf, "setPrivateFunctions:", [.object(array([h.string("not a function")]))]), "array of a string")
        let fn = function("kernel void k(device int* o [[buffer(0)]]) { o[0] = 1; }", "k")
        ok(h.msg(lf, "setPrivateFunctions:", [.object(array([fn]))]), "array of a function")
    }

    func testOtherArraySettersAreNotAllowed() {
        let co = make("MTLCompileOptions")
        notAllowed(h.msg(co, "setLibraries:", [.object(array([h.string("x")]))]), "setLibraries")
        notAllowed(h.msg(dev, "newArgumentEncoderWithArguments:", result: h.handle(), [.object(array([h.string("x")]))]), "newArgumentEncoderWithArguments")
    }

    // MARK: N9

    func testPreprocessorMacrosAreNotAllowed() {
        notAllowed(h.msg(make("MTLCompileOptions"), "setPreprocessorMacros:", [.null]), "setPreprocessorMacros")
    }

    // MARK: what MLX and the tests use still works

    func testEncoderOffsetsStillWork() {
        let enc = computeEncoder(), buf = buffer(4096)
        ok(h.msg(enc, "setBuffer:offset:atIndex:", [.object(buf), .u64(256), .u64(0)]), "setBuffer at an offset")
        ok(h.msg(enc, "endEncoding"), "endEncoding")
        let q = h.handle(), cb = h.handle(), bl = h.handle(), dst = buffer(4096)
        ok(h.msg(dev, "newCommandQueue", result: q), "queue")
        ok(h.msg(q, "commandBuffer", result: cb), "commandBuffer")
        ok(h.msg(cb, "blitCommandEncoder", result: bl), "blitCommandEncoder")
        ok(h.msg(bl, "fillBuffer:range:value:", [.object(buf), range(0, 4096), .value([0x3C])]), "fillBuffer")
        ok(h.msg(bl, "copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:", [.object(buf), .u64(128), .object(dst), .u64(256), .u64(512)]), "copyFromBuffer")
        ok(h.msg(bl, "endEncoding"), "endEncoding")
    }

    func testArrayObjectAtIndexOutOfRangeIsAnError() {
        let a = array([h.string("x")])
        refused(h.msg(a, "objectAtIndex:", result: h.handle(), [.u64(5)]), "objectAtIndex 5 of 1")
    }
}
