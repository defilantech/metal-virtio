import Darwin
import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// Per-container GPU memory budget: enforced across virtio-gpu blobs and private Metal allocations
/// (buffers, heaps, textures) created inside sandboxed `mvgpu-exec` processes, and reported consistently
/// through caps, mtlv MEMORY_INFO and metal-cpp recommendedMaxWorkingSetSize.
final class MemoryBudgetTests: XCTestCase {
    private let q = DispatchQueue(label: "test.budget.device")

    override func setUpWithError() throws {
        MetalExecutor.executorPathOverride = try builtExecutorPath()
    }

    override func tearDown() {
        MetalExecutor.executorPathOverride = nil
    }

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    /// Runs a metal-cpp batch against a real sandboxed `mvgpu-exec` context owned by `exec`.
    private func runMetalCpp(_ exec: MetalExecutor, ctx: UInt32, replyRes: UInt32, seq: UInt32,
                             harness: MsgExecHarness, _ msgs: [MsgExecHarness.Message]) -> MsgExecHarness.Reply {
        let body = harness.body(msgs)
        let payload = Data(le32(MV.opMsgBatch) + le32(UInt32(16 + body.count)) + le32(seq) + le32(replyRes) + body)
        let done = expectation(description: "metal-cpp \(ctx):\(seq)")
        q.async { exec.query(exec.context(ctx)!, payload: payload, deviceQueue: self.q) { done.fulfill() } }
        wait(for: [done], timeout: 20)
        let p = exec.resource(replyRes)!.ptr
        let err = Int32(littleEndian: p.load(fromByteOffset: 4, as: Int32.self))
        let len = Int(UInt32(littleEndian: p.load(fromByteOffset: 8, as: UInt32.self)))
        let bytes = Array(UnsafeBufferPointer(start: (p + 16).assumingMemoryBound(to: UInt8.self), count: len))
        return MsgExecHarness.Reply(err: err, bytes: bytes)
    }

    /// Runs a ring-1 mtlv query against `exec`.
    private func runMtlvQuery(_ exec: MetalExecutor, ctx: UInt32, replyRes: UInt32, op: UInt32, seq: UInt32,
                              _ body: [UInt8] = []) -> (Int32, Data) {
        let payload = Data(le32(op) + le32(UInt32(12 + body.count)) + le32(seq) + body)
        let done = expectation(description: "mtlv \(ctx):\(op)")
        q.async { exec.query(exec.context(ctx)!, payload: payload, deviceQueue: self.q) { done.fulfill() } }
        wait(for: [done], timeout: 20)
        let p = exec.resource(replyRes)!.ptr
        let err = Int32(littleEndian: p.load(fromByteOffset: 4, as: Int32.self))
        let len = Int(UInt32(littleEndian: p.load(fromByteOffset: 8, as: UInt32.self)))
        return (err, Data(bytes: p + 16, count: len))
    }

    private func waitUntil(_ timeout: TimeInterval = 3, _ pred: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if pred() { return true }
            usleep(10_000)
        }
        return pred()
    }

    func testParseAndFormatByteSize() throws {
        XCTAssertEqual(try Limits.parseByteSize("4g"), 4 << 30)
        XCTAssertEqual(try Limits.parseByteSize("4GiB"), 4 << 30)
        XCTAssertEqual(try Limits.parseByteSize("512m"), 512 << 20)
        XCTAssertEqual(try Limits.parseByteSize("64MiB"), 64 << 20)
        XCTAssertEqual(try Limits.parseByteSize("16k"), 16 << 10)
        XCTAssertEqual(try Limits.parseByteSize("4096"), 4096)

        XCTAssertThrowsError(try Limits.parseByteSize("0"))
        XCTAssertThrowsError(try Limits.parseByteSize("0g"))
        XCTAssertThrowsError(try Limits.parseByteSize("-4g"))
        XCTAssertThrowsError(try Limits.parseByteSize("abc"))
        XCTAssertThrowsError(try Limits.parseByteSize("99999999999999999g"))

        XCTAssertEqual(Limits.formatBytes(4 << 30), "4 GiB")
        XCTAssertEqual(Limits.formatBytes(512 << 20), "512 MiB")
        XCTAssertEqual(Limits.formatBytes(16 << 10), "16 KiB")
        XCTAssertEqual(Limits.formatBytes(123), "123 bytes")
    }

    func testBudgetIsReportedInCapsMtlvAndMetalCpp() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        let cap: UInt64 = 64 << 20  // 64 MiB, well below any Apple silicon working set
        var limits = Limits.defaults(for: dev)
        limits.maxBlobBytes = cap
        let exec = try MetalExecutor(limits: limits)
        defer { q.sync { exec.reset() } }

        // 1. capsData offset 160 = recommendedMaxWorkingSetSize (u64)
        let caps = exec.capsData(shmSize: 1 << 30)
        let capsWorkingSet = caps.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 160, as: UInt64.self)) }
        XCTAssertEqual(capsWorkingSet, cap)

        // 2. mtlv MEMORY_INFO
        try exec.createContext(id: 1, capset: MV.capsetID, name: "mtlv")
        try exec.createResource(id: 11, size: exec.pageSize, owner: 1)
        exec.context(1)!.replyRes = 11
        let (err, data) = runMtlvQuery(exec, ctx: 1, replyRes: 11, op: MV.opMemoryInfo, seq: 1)
        XCTAssertEqual(err, 0)
        XCTAssertEqual(data.count, 16)
        let mtlvWorkingSet = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
        XCTAssertEqual(mtlvWorkingSet, cap)

        // 3. metal-cpp -[MTLDevice recommendedMaxWorkingSetSize]
        try exec.createContext(id: 2, capset: MV.capsetID, name: "metal-cpp")
        try exec.createResource(id: 21, size: exec.pageSize, owner: 2)
        exec.context(2)!.replyRes = 21
        let h = MsgExecHarness()
        let devH = h.handle()
        let r = runMetalCpp(exec, ctx: 2, replyRes: 21, seq: 1, harness: h, [
            h.function("MTLCreateSystemDefaultDevice", result: devH),
            h.msg(devH, "recommendedMaxWorkingSetSize"),
        ])
        XCTAssertEqual(r.err, 0, r.error)
        XCTAssertEqual(r.u64, cap)
    }

    func testPrivateBuffersCountAgainstBudgetAndReleaseOnDrop() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        let mib: UInt64 = 1 << 20
        let page = UInt64(getpagesize())
        var limits = Limits.defaults(for: dev)
        // Room for the 1-page reply blob plus 2 MiB of private allocations.
        limits.maxBlobBytes = page + 2 * mib
        let exec = try MetalExecutor(limits: limits)
        defer { q.sync { exec.reset() } }

        try exec.createContext(id: 1, capset: MV.capsetID, name: "metal-cpp")
        try exec.createResource(id: 11, size: Int(page), owner: 1)
        exec.context(1)!.replyRes = 11

        let h = MsgExecHarness()
        let devH = h.handle()
        let buf1 = h.handle()
        let r1 = runMetalCpp(exec, ctx: 1, replyRes: 11, seq: 1, harness: h, [
            h.function("MTLCreateSystemDefaultDevice", result: devH),
            h.msg(devH, "newBufferWithLength:options:", result: buf1, [.u64(mib), .u64(0)]),
        ])
        XCTAssertEqual(r1.err, 0, r1.error)
        XCTAssertEqual(r1.present, true, "1 MiB buffer within 2 MiB budget should succeed")
        XCTAssertEqual(exec.budget.privateBytes, mib)
        XCTAssertEqual(exec.budget.bytes, page + mib)
        XCTAssertEqual(exec.budget.count, 1, "private allocation must not consume a blob slot")

        // A 2 MiB buffer pushes total over budget -> returns nil (present == false), not a batch error.
        let buf2 = h.handle()
        let r2 = runMetalCpp(exec, ctx: 1, replyRes: 11, seq: 2, harness: h, [
            h.msg(devH, "newBufferWithLength:options:", result: buf2, [.u64(2 * mib), .u64(0)]),
        ])
        XCTAssertEqual(r2.err, 0, r2.error)
        XCTAssertEqual(r2.present, false, "2 MiB buffer exceeding budget must return nil")
        XCTAssertEqual(exec.budget.privateBytes, mib)

        // Overflow size (UINT64_MAX) must also be refused cleanly without calling Metal.
        let bufOverflow = h.handle()
        let rOv = runMetalCpp(exec, ctx: 1, replyRes: 11, seq: 3, harness: h, [
            h.msg(devH, "newBufferWithLength:options:", result: bufOverflow, [.u64(UInt64.max), .u64(0)]),
        ])
        XCTAssertEqual(rOv.err, 0, rOv.error)
        XCTAssertEqual(rOv.present, false)

        // Dropping buf1 frees its Metal object and releases its lease back to the host.
        let rDrop = runMetalCpp(exec, ctx: 1, replyRes: 11, seq: 4, harness: h, [
            h.function("__mtlcpp_drop").withReceiver(buf1),
        ])
        XCTAssertEqual(rDrop.err, 0, rDrop.error)
        XCTAssertTrue(waitUntil { exec.budget.privateBytes == 0 }, "dropping buffer did not release private budget")

        // Now the 2 MiB buffer fits.
        let buf3 = h.handle()
        let r3 = runMetalCpp(exec, ctx: 1, replyRes: 11, seq: 5, harness: h, [
            h.msg(devH, "newBufferWithLength:options:", result: buf3, [.u64(2 * mib), .u64(0)]),
        ])
        XCTAssertEqual(r3.err, 0, r3.error)
        XCTAssertEqual(r3.present, true, "2 MiB buffer should fit after earlier buffer was dropped")
        XCTAssertEqual(exec.budget.privateBytes, 2 * mib)
    }

    func testSharedBudgetAcrossBlobsAndPrivateAllocationsAndExecutorDeath() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        let mib: UInt64 = 1 << 20
        let page = UInt64(getpagesize())
        var limits = Limits.defaults(for: dev)
        limits.maxBlobBytes = page + 3 * mib
        let exec = try MetalExecutor(limits: limits)
        defer { q.sync { exec.reset() } }

        try exec.createContext(id: 1, capset: MV.capsetID, name: "blobs")
        try exec.createContext(id: 2, capset: MV.capsetID, name: "metal-cpp")
        try exec.createResource(id: 21, size: Int(page), owner: 2)
        exec.context(2)!.replyRes = 21

        // Context 1 takes 2 MiB as a virtio-gpu blob.
        try exec.createResource(id: 100, size: Int(2 * mib), owner: 1)
        XCTAssertEqual(exec.budget.bytes, page + 2 * mib)

        // Context 2 tries 2 MiB privately -> refused; 1 MiB privately -> succeeds.
        let h = MsgExecHarness()
        let devH = h.handle()
        let bigBuf = h.handle()
        let rBig = runMetalCpp(exec, ctx: 2, replyRes: 21, seq: 1, harness: h, [
            h.function("MTLCreateSystemDefaultDevice", result: devH),
            h.msg(devH, "newBufferWithLength:options:", result: bigBuf, [.u64(2 * mib), .u64(0)]),
        ])
        XCTAssertEqual(rBig.err, 0, rBig.error)
        XCTAssertEqual(rBig.present, false, "private allocation must account for live blobs")

        let fitBuf = h.handle()
        let rFit = runMetalCpp(exec, ctx: 2, replyRes: 21, seq: 2, harness: h, [
            h.msg(devH, "newBufferWithLength:options:", result: fitBuf, [.u64(mib), .u64(0)]),
        ])
        XCTAssertEqual(rFit.err, 0, rFit.error)
        XCTAssertEqual(rFit.present, true)
        XCTAssertEqual(exec.budget.bytes, page + 3 * mib)

        // Context 1 now cannot create another blob because context 2 holds the remaining 1 MiB.
        XCTAssertThrowsError(try exec.createResource(id: 101, size: Int(page), owner: 1))

        // Destroying context 2 ends its executor and returns its private lease to the VM budget.
        q.sync { exec.destroyContext(2) }
        XCTAssertTrue(waitUntil { exec.budget.privateBytes == 0 }, "destroying context did not release private budget")
        XCTAssertNoThrow(try exec.createResource(id: 101, size: Int(mib), owner: 1))
    }

    func testPrivateHeapsAndTexturesCountAgainstBudget() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        let mib: UInt64 = 1 << 20
        let page = UInt64(getpagesize())
        var limits = Limits.defaults(for: dev)
        limits.maxBlobBytes = page + 2 * mib
        let exec = try MetalExecutor(limits: limits)
        defer { q.sync { exec.reset() } }

        try exec.createContext(id: 1, capset: MV.capsetID, name: "metal-cpp")
        try exec.createResource(id: 11, size: Int(page), owner: 1)
        exec.context(1)!.replyRes = 11

        let h = MsgExecHarness()
        let devH = h.handle()
        let hdH = h.handle()
        let heapH = h.handle()
        let subBufH = h.handle()
        // Create a 1 MiB heap and sub-allocate a 512 KiB buffer inside it (sub-allocation must not double-charge).
        let rHeap = runMetalCpp(exec, ctx: 1, replyRes: 11, seq: 1, harness: h, [
            h.function("MTLCreateSystemDefaultDevice", result: devH),
            h.classMsg("MTLHeapDescriptor", "alloc", result: hdH),
            h.msg(hdH, "init", result: hdH),
            h.msg(hdH, "setSize:", [.u64(mib)]),
            h.msg(hdH, "setStorageMode:", [.u64(UInt64(MTLStorageMode.private.rawValue))]),
            h.msg(devH, "newHeapWithDescriptor:", result: heapH, [.object(hdH)]),
            h.msg(heapH, "newBufferWithLength:options:", result: subBufH, [
                .u64(512 << 10),
                .u64(UInt64(MTLResourceOptions.storageModePrivate.rawValue)),
            ]),
        ])
        XCTAssertEqual(rHeap.err, 0, rHeap.error)
        XCTAssertEqual(rHeap.present, true)
        XCTAssertEqual(exec.budget.privateBytes, mib, "heap sub-allocation should not double-charge budget")

        // A second 2 MiB heap exceeds the remaining 1 MiB -> refused.
        let heap2H = h.handle()
        let rHeap2 = runMetalCpp(exec, ctx: 1, replyRes: 11, seq: 2, harness: h, [
            h.msg(hdH, "setSize:", [.u64(2 * mib)]),
            h.msg(devH, "newHeapWithDescriptor:", result: heap2H, [.object(hdH)]),
        ])
        XCTAssertEqual(rHeap2.err, 0, rHeap2.error)
        XCTAssertEqual(rHeap2.present, false)

        // A 1024x1024 RGBA8Unorm texture (~4 MiB) exceeds the remaining 1 MiB -> refused.
        let tdH = h.handle()
        let texBigH = h.handle()
        let rTexBig = runMetalCpp(exec, ctx: 1, replyRes: 11, seq: 3, harness: h, [
            h.classMsg("MTLTextureDescriptor", "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", result: tdH, [
                .u64(UInt64(MTLPixelFormat.rgba8Unorm.rawValue)),
                .u64(1024),
                .u64(1024),
                .bool(false),
            ]),
            h.msg(devH, "newTextureWithDescriptor:", result: texBigH, [.object(tdH)]),
        ])
        XCTAssertEqual(rTexBig.err, 0, rTexBig.error)
        XCTAssertEqual(rTexBig.present, false, "4 MiB texture exceeding budget must return nil")

        // A 256x256 RGBA8Unorm texture (~256 KiB) fits in the remaining 1 MiB -> succeeds and charges budget.
        let texSmallH = h.handle()
        let rTexSmall = runMetalCpp(exec, ctx: 1, replyRes: 11, seq: 4, harness: h, [
            h.classMsg("MTLTextureDescriptor", "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", result: tdH, [
                .u64(UInt64(MTLPixelFormat.rgba8Unorm.rawValue)),
                .u64(256),
                .u64(256),
                .bool(false),
            ]),
            h.msg(devH, "newTextureWithDescriptor:", result: texSmallH, [.object(tdH)]),
        ])
        XCTAssertEqual(rTexSmall.err, 0, rTexSmall.error)
        XCTAssertEqual(rTexSmall.present, true)
        XCTAssertGreaterThan(exec.budget.privateBytes, mib)
    }
}

private extension MsgExecHarness.Message {
    func withReceiver(_ r: UInt64) -> MsgExecHarness.Message {
        MsgExecHarness.Message(flags: flags, receiver: r, result: result, selector: selector, cls: cls, args: args)
    }
}
