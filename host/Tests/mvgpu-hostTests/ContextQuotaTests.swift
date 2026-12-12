import Darwin
import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// Per-context GPU memory, aperture and blob-count quotas for shared node VMs: one context
/// exhausting its own share fails cleanly while co-located contexts keep allocating and serving.
final class ContextQuotaTests: XCTestCase {
    private let q = DispatchQueue(label: "test.ctxquota.device")

    override func setUpWithError() throws {
        MetalExecutor.executorPathOverride = try builtExecutorPath()
    }

    override func tearDown() {
        MetalExecutor.executorPathOverride = nil
    }

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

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

    func testPerContextMemoryQuotaIsolatesBlobsAndPrivateAllocations() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        let mib: UInt64 = 1 << 20
        let page = UInt64(getpagesize())
        var limits = Limits.defaults(for: dev)
        limits.maxBlobBytes = 8 * mib
        limits.maxBytesPerContext = page + 2 * mib
        let exec = try MetalExecutor(limits: limits)
        defer { q.sync { exec.reset() } }

        try exec.createContext(id: 1, capset: MV.capsetID, name: "hog")
        try exec.createContext(id: 2, capset: MV.capsetID, name: "neighbor-blobs")
        try exec.createContext(id: 3, capset: MV.capsetID, name: "neighbor-metalcpp")
        let gen1 = exec.context(1)!.gen
        let gen2 = exec.context(2)!.gen
        let gen3 = exec.context(3)!.gen

        // Context 1 fills its 2 MiB + 1 page per-context memory quota via blobs.
        try exec.createResource(id: 10, size: Int(page), owner: 1)
        try exec.createResource(id: 11, size: Int(2 * mib), owner: 1)
        XCTAssertThrowsError(try exec.createResource(id: 12, size: Int(page), owner: 1),
                             "context 1 exceeded its per-context memory quota")
        XCTAssertEqual(exec.budget.bytes(forGen: gen1), page + 2 * mib)

        // Context 2 (co-located tenant) still has its full per-context quota available.
        XCTAssertNoThrow(try exec.createResource(id: 20, size: Int(2 * mib), owner: 2))
        XCTAssertEqual(exec.budget.bytes(forGen: gen2), 2 * mib)

        // Context 3 (metal-cpp in real sandboxed mvgpu-exec) also has its own per-context quota.
        try exec.createResource(id: 30, size: Int(page), owner: 3)
        exec.context(3)!.replyRes = 30
        let h = MsgExecHarness()
        let devH = h.handle()
        let buf1 = h.handle()
        let r1 = runMetalCpp(exec, ctx: 3, replyRes: 30, seq: 1, harness: h, [
            h.function("MTLCreateSystemDefaultDevice", result: devH),
            h.msg(devH, "newBufferWithLength:options:", result: buf1, [.u64(mib), .u64(0)]),
        ])
        XCTAssertEqual(r1.err, 0, r1.error)
        XCTAssertEqual(r1.present, true)
        XCTAssertEqual(exec.budget.privateBytes(forGen: gen3), mib)

        // Context 3 tries a 2 MiB private buffer (would take it to 3 MiB > 2 MiB quota) -> nil,
        // even though the VM-wide budget still has plenty of headroom.
        let buf2 = h.handle()
        let r2 = runMetalCpp(exec, ctx: 3, replyRes: 30, seq: 2, harness: h, [
            h.msg(devH, "newBufferWithLength:options:", result: buf2, [.u64(2 * mib), .u64(0)]),
        ])
        XCTAssertEqual(r2.err, 0, r2.error)
        XCTAssertEqual(r2.present, false, "per-context quota must bound private metal-cpp allocations")

        // Dropping context 3's 1 MiB buffer restores its per-context quota without affecting contexts 1 or 2.
        let rDrop = runMetalCpp(exec, ctx: 3, replyRes: 30, seq: 3, harness: h, [
            MsgExecHarness.Message(flags: 2, receiver: buf1, result: 0, selector: "__mtlcpp_drop", cls: nil, args: []),
        ])
        XCTAssertEqual(rDrop.err, 0, rDrop.error)
        XCTAssertTrue(waitUntil { exec.budget.privateBytes(forGen: gen3) == 0 })

        let buf3 = h.handle()
        let r3 = runMetalCpp(exec, ctx: 3, replyRes: 30, seq: 4, harness: h, [
            h.msg(devH, "newBufferWithLength:options:", result: buf3, [.u64(2 * mib), .u64(0)]),
        ])
        XCTAssertEqual(r3.err, 0, r3.error)
        XCTAssertEqual(r3.present, true)
        XCTAssertEqual(exec.budget.bytes(forGen: gen1), page + 2 * mib)
        XCTAssertEqual(exec.budget.bytes(forGen: gen2), 2 * mib)
    }

    func testPerContextBlobCountQuotaIsolatesTenants() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        var limits = Limits.defaults(for: dev)
        limits.maxBlobs = 10
        limits.maxBlobsPerContext = 2
        let exec = try MetalExecutor(limits: limits)
        defer { exec.reset() }

        try exec.createContext(id: 1, capset: MV.capsetID, name: "a")
        try exec.createContext(id: 2, capset: MV.capsetID, name: "b")
        let gen1 = exec.context(1)!.gen

        try exec.createResource(id: 1, size: exec.pageSize, owner: 1)
        try exec.createResource(id: 2, size: exec.pageSize, owner: 1)
        XCTAssertThrowsError(try exec.createResource(id: 3, size: exec.pageSize, owner: 1))
        XCTAssertEqual(exec.budget.count(forGen: gen1), 2)

        // Co-located context 2 is unaffected.
        XCTAssertNoThrow(try exec.createResource(id: 10, size: exec.pageSize, owner: 2))
        XCTAssertNoThrow(try exec.createResource(id: 11, size: exec.pageSize, owner: 2))
        XCTAssertThrowsError(try exec.createResource(id: 12, size: exec.pageSize, owner: 2))

        // Removing one of context 1's blobs frees its slot.
        _ = exec.removeResource(1)
        XCTAssertNoThrow(try exec.createResource(id: 3, size: exec.pageSize, owner: 1))
    }

    func testPerContextApertureQuotaIsolatesTenantsAndGenerations() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        let mib: UInt64 = 1 << 20
        var limits = Limits.defaults(for: dev)
        limits.maxApertureBytesPerContext = 2 * mib
        let exec = try MetalExecutor(limits: limits)
        defer { exec.reset() }

        try exec.createContext(id: 1, capset: MV.capsetID, name: "a")
        try exec.createContext(id: 2, capset: MV.capsetID, name: "b")
        let gen1 = exec.context(1)!.gen
        let gen2 = exec.context(2)!.gen

        try exec.createResource(id: 10, size: Int(mib), owner: 1)
        try exec.createResource(id: 11, size: Int(mib), owner: 1)
        try exec.createResource(id: 12, size: exec.pageSize, owner: 1)
        try exec.createResource(id: 20, size: Int(2 * mib), owner: 2)

        XCTAssertNil(exec.tryReserveAperture(for: exec.resource(10)!))
        XCTAssertNil(exec.tryReserveAperture(for: exec.resource(11)!))
        XCTAssertNotNil(exec.tryReserveAperture(for: exec.resource(12)!),
                        "mapping past context 1's 2 MiB aperture quota must be refused")
        XCTAssertEqual(exec.apertureBudget.bytes(forGen: gen1), 2 * mib)

        // Context 2 can still map its full 2 MiB aperture quota.
        XCTAssertNil(exec.tryReserveAperture(for: exec.resource(20)!))
        XCTAssertEqual(exec.apertureBudget.bytes(forGen: gen2), 2 * mib)
        XCTAssertEqual(exec.apertureBudget.bytes, 4 * mib)

        // Unmapping resource 10 releases 1 MiB for context 1.
        exec.resource(10)!.apertureLease = nil
        XCTAssertNil(exec.tryReserveAperture(for: exec.resource(12)!))

        // Destroying context 1 and recreating ctxID 1 (new generation) while a gen-1 resource stays
        // pinned must not charge gen 2's aperture quota, while VM-wide aperture bytes stay accurate.
        let pinned = exec.removeResource(11)!
        exec.destroyContext(1)
        try exec.createContext(id: 1, capset: MV.capsetID, name: "a-reborn")
        let gen1Reborn = exec.context(1)!.gen
        XCTAssertNotEqual(gen1Reborn, gen1)
        try exec.createResource(id: 15, size: Int(2 * mib), owner: 1)
        XCTAssertNil(exec.tryReserveAperture(for: exec.resource(15)!),
                     "recreated context should get a fresh per-context aperture quota")
        XCTAssertEqual(exec.apertureBudget.bytes(forGen: gen1Reborn), 2 * mib)
        XCTAssertEqual(exec.apertureBudget.bytes(forGen: gen1), mib + UInt64(exec.pageSize))
        withExtendedLifetime(pinned) {}
    }

    func testPerContextQuotasReportedInCapsMtlvAndMetalCpp() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        let mib: UInt64 = 1 << 20
        var limits = Limits.defaults(for: dev)
        limits.maxBlobBytes = 128 * mib
        limits.maxBytesPerContext = 32 * mib
        limits.maxApertureBytesPerContext = 64 * mib
        let exec = try MetalExecutor(limits: limits)
        defer { q.sync { exec.reset() } }

        // capsData: offset 8 = shm_size, offset 160 = recommendedMaxWorkingSetSize
        let caps = exec.capsData(shmSize: 1 << 30)
        let capsShm = caps.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
        let capsWS = caps.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 160, as: UInt64.self)) }
        XCTAssertEqual(capsShm, 64 * mib)
        XCTAssertEqual(capsWS, 32 * mib)

        // mtlv MEMORY_INFO
        try exec.createContext(id: 1, capset: MV.capsetID, name: "mtlv")
        try exec.createResource(id: 11, size: exec.pageSize, owner: 1)
        exec.context(1)!.replyRes = 11
        let (err, data) = runMtlvQuery(exec, ctx: 1, replyRes: 11, op: MV.opMemoryInfo, seq: 1)
        XCTAssertEqual(err, 0)
        let mtlvWS = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
        XCTAssertEqual(mtlvWS, 32 * mib)

        // metal-cpp recommendedMaxWorkingSetSize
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
        XCTAssertEqual(r.u64, 32 * mib)
    }
}
