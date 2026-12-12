import Darwin
import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// Host-enforced Kubernetes pod quota grants (MTLV_OP_QUOTA_GRANT / REVOKE / ATTACH):
/// - fail-closed when an admin key is configured (unattached contexts cannot run GPU work)
/// - constant-time admin key and token validation
/// - multiple render-node FDs opened by one pod share ONE QuotaGroup (no multi-FD bypass)
/// - per-pod memory (blobs + private metal-cpp), aperture, blob count, and context limits
/// - per-pod working-set reporting and clean grant revocation
final class PodQuotaGrantTests: XCTestCase {
    private let q = DispatchQueue(label: "test.podquota.device")
    private let adminKey = Data((1...32).map { UInt8($0) })
    private let wrongKey = Data((1...32).map { UInt8($0 ^ 0xFF) })
    private let tokenA = Data((1...32).map { UInt8(0xA0 ^ $0) })
    private let tokenB = Data((1...32).map { UInt8(0xB0 ^ $0) })

    override func setUpWithError() throws {
        MetalExecutor.executorPathOverride = try builtExecutorPath()
    }

    override func tearDown() {
        MetalExecutor.executorPathOverride = nil
    }

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    private func query(_ exec: MetalExecutor, ctx: UInt32, replyRes: UInt32, op: UInt32, seq: UInt32,
                       _ body: [UInt8] = []) -> (Int32, Data) {
        let payload = Data(le32(op) + le32(UInt32(12 + body.count)) + le32(seq) + body)
        let done = expectation(description: "query \(ctx):\(op):\(seq)")
        q.async { exec.query(exec.context(ctx)!, payload: payload, deviceQueue: self.q) { done.fulfill() } }
        wait(for: [done], timeout: 20)
        let p = exec.resource(replyRes)!.ptr
        let err = Int32(littleEndian: p.load(fromByteOffset: 4, as: Int32.self))
        let len = Int(UInt32(littleEndian: p.load(fromByteOffset: 8, as: UInt32.self)))
        return (err, Data(bytes: p + 16, count: len))
    }

    private func runMetalCpp(_ exec: MetalExecutor, ctx: UInt32, replyRes: UInt32, seq: UInt32,
                             harness: MsgExecHarness, _ msgs: [MsgExecHarness.Message]) -> MsgExecHarness.Reply {
        let body = harness.body(msgs)
        let (err, data) = query(exec, ctx: ctx, replyRes: replyRes, op: MV.opMsgBatch, seq: seq, le32(replyRes) + body)
        return MsgExecHarness.Reply(err: err, bytes: Array(data))
    }

    private func setupCtx(_ exec: MetalExecutor, id: UInt32, name: String, replyRes: UInt32, statusRes: UInt32) throws {
        try exec.createContext(id: id, capset: MV.capsetID, name: name)
        try exec.createResource(id: replyRes, size: exec.pageSize, owner: id)
        try exec.createResource(id: statusRes, size: exec.pageSize, owner: id)
        exec.context(id)!.replyRes = replyRes
        exec.context(id)!.statusRes = statusRes
    }

    func testUnattachedContextIsFailClosedWhenAdminKeyConfigured() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        var limits = Limits.defaults(for: dev)
        limits.quotaAdminKey = adminKey
        let exec = try MetalExecutor(limits: limits)
        defer { q.sync { exec.reset() } }

        try setupCtx(exec, id: 1, name: "unattached", replyRes: 10, statusRes: 11)

        // Bootstrap allows at most 2 blobs (reply + status); a 3rd blob before QUOTA_ATTACH is refused.
        XCTAssertThrowsError(try exec.createResource(id: 12, size: exec.pageSize, owner: 1))

        // GPU queries and command buffers are refused until attached.
        let (qErr, _) = query(exec, ctx: 1, replyRes: 10, op: MV.opMemoryInfo, seq: 1)
        XCTAssertNotEqual(qErr, 0, "unattached context must not run mtlv queries")

        let h = MsgExecHarness()
        let devH = h.handle()
        let rMsg = runMetalCpp(exec, ctx: 1, replyRes: 10, seq: 2, harness: h, [
            h.function("MTLCreateSystemDefaultDevice", result: devH),
        ])
        XCTAssertNotEqual(rMsg.err, 0, "unattached context must not run metal-cpp batches")

        let cbPayload = Data(le32(MV.opCBBegin) + le32(16) + le32(1) + le32(0))
        let cbDone = expectation(description: "cb refused")
        q.async { exec.submitCommandBuffer(exec.context(1)!, payload: cbPayload, deviceQueue: self.q) { cbDone.fulfill() } }
        wait(for: [cbDone], timeout: 10)
        let cbErr = Int32(littleEndian: exec.resource(11)!.ptr.load(fromByteOffset: 4, as: Int32.self))
        XCTAssertNotEqual(cbErr, 0, "unattached context must not submit command buffers")
    }

    func testWrongAdminKeyCannotGrantOrRevoke() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        var limits = Limits.defaults(for: dev)
        limits.quotaAdminKey = adminKey
        let exec = try MetalExecutor(limits: limits)
        defer { q.sync { exec.reset() } }

        try setupCtx(exec, id: 1, name: "rogue", replyRes: 10, statusRes: 11)
        let badGrant = Array(wrongKey) + Array(tokenA) + le64(64 << 20) + le64(16 << 20) + le32(16) + le32(2)
        XCTAssertNotEqual(query(exec, ctx: 1, replyRes: 10, op: MV.opQuotaGrant, seq: 1, badGrant).0, 0)

        // Attaching with the ungranted token fails.
        XCTAssertNotEqual(query(exec, ctx: 1, replyRes: 10, op: MV.opQuotaAttach, seq: 2, Array(tokenA)).0, 0)
    }

    func testMultiFDContextsInSamePodShareOneQuotaGroup() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        let mib: UInt64 = 1 << 20
        let page = UInt64(getpagesize())
        var limits = Limits.defaults(for: dev)
        limits.maxBlobBytes = 32 * mib
        limits.quotaAdminKey = adminKey
        let exec = try MetalExecutor(limits: limits)
        defer { q.sync { exec.reset() } }

        // Admin context registers Pod A (2 MiB + 4 bootstrap pages, 2 MiB aperture, 8 blobs, max 2 contexts)
        // and Pod B (6 MiB, 4 MiB aperture, 8 blobs, max 2 contexts).
        try setupCtx(exec, id: 1, name: "admin", replyRes: 10, statusRes: 11)
        let podAMem = 2 * mib + 4 * page
        let podAAp = 2 * mib
        let grantA = Array(adminKey) + Array(tokenA) + le64(podAMem) + le64(podAAp) + le32(8) + le32(2)
        XCTAssertEqual(query(exec, ctx: 1, replyRes: 10, op: MV.opQuotaGrant, seq: 1, grantA).0, 0)

        let podBMem = 6 * mib
        let grantB = Array(adminKey) + Array(tokenB) + le64(podBMem) + le64(4 * mib) + le32(8) + le32(2)
        XCTAssertEqual(query(exec, ctx: 1, replyRes: 10, op: MV.opQuotaGrant, seq: 2, grantB).0, 0)

        // Pod A opens two FDs (ctx 2 for blobs/mtlv, ctx 3 for metal-cpp) and attaches both to tokenA.
        try setupCtx(exec, id: 2, name: "podA-fd1", replyRes: 20, statusRes: 21)
        try setupCtx(exec, id: 3, name: "podA-fd2", replyRes: 30, statusRes: 31)
        let (a1Err, a1Data) = query(exec, ctx: 2, replyRes: 20, op: MV.opQuotaAttach, seq: 1, Array(tokenA))
        XCTAssertEqual(a1Err, 0)
        XCTAssertEqual(a1Data.count, 16)
        let repMemA = a1Data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self)) }
        let repApA = a1Data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
        XCTAssertEqual(repMemA, podAMem)
        XCTAssertEqual(repApA, podAAp)

        XCTAssertEqual(query(exec, ctx: 3, replyRes: 30, op: MV.opQuotaAttach, seq: 1, Array(tokenA)).0, 0)

        // Pod A trying to open a 3rd FD past maxContexts=2 is refused.
        try setupCtx(exec, id: 4, name: "podA-fd3", replyRes: 40, statusRes: 41)
        XCTAssertNotEqual(query(exec, ctx: 4, replyRes: 40, op: MV.opQuotaAttach, seq: 1, Array(tokenA)).0, 0)

        // FD 1 takes 1 MiB as a blob; FD 2 takes 1 MiB as a private metal-cpp buffer -> hits Pod A's 2 MiB budget.
        try exec.createResource(id: 22, size: Int(mib), owner: 2)
        let h = MsgExecHarness()
        let devH = h.handle()
        let buf1 = h.handle()
        let r1 = runMetalCpp(exec, ctx: 3, replyRes: 30, seq: 2, harness: h, [
            h.function("MTLCreateSystemDefaultDevice", result: devH),
            h.msg(devH, "newBufferWithLength:options:", result: buf1, [.u64(mib), .u64(0)]),
        ])
        XCTAssertEqual(r1.err, 0, r1.error)
        XCTAssertEqual(r1.present, true)

        // Neither FD 1 nor FD 2 can allocate past the shared Pod A group budget.
        XCTAssertThrowsError(try exec.createResource(id: 23, size: Int(page), owner: 2),
                             "Pod A FD 1 must share the same memory quota as FD 2")
        let buf2 = h.handle()
        let r2 = runMetalCpp(exec, ctx: 3, replyRes: 30, seq: 3, harness: h, [
            h.msg(devH, "newBufferWithLength:options:", result: buf2, [.u64(page), .u64(0)]),
        ])
        XCTAssertEqual(r2.err, 0, r2.error)
        XCTAssertEqual(r2.present, false, "Pod A FD 2 must share the same memory quota as FD 1")

        // Shared aperture across both FDs of Pod A (2 MiB total).
        XCTAssertNil(exec.tryReserveAperture(for: exec.resource(22)!))  // 1 MiB
        XCTAssertNil(exec.tryReserveAperture(for: exec.resource(20)!))  // 1 page
        XCTAssertNil(exec.tryReserveAperture(for: exec.resource(30)!))  // 1 page

        // Meanwhile Pod B attaches to tokenB, sees its own 6 MiB budget in MEMORY_INFO, and allocates 4 MiB freely.
        try setupCtx(exec, id: 5, name: "podB", replyRes: 50, statusRes: 51)
        XCTAssertEqual(query(exec, ctx: 5, replyRes: 50, op: MV.opQuotaAttach, seq: 1, Array(tokenB)).0, 0)
        let (mErr, mData) = query(exec, ctx: 5, replyRes: 50, op: MV.opMemoryInfo, seq: 2)
        XCTAssertEqual(mErr, 0)
        let wsB = mData.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
        XCTAssertEqual(wsB, podBMem)
        XCTAssertNoThrow(try exec.createResource(id: 52, size: Int(4 * mib), owner: 5))

        // Revoking tokenA prevents any new context from attaching to it.
        let revA = Array(adminKey) + Array(tokenA)
        XCTAssertEqual(query(exec, ctx: 1, replyRes: 10, op: MV.opQuotaRevoke, seq: 3, revA).0, 0)
        q.sync { exec.destroyContext(2) }  // frees a context slot, but tokenA is revoked
        XCTAssertNotEqual(query(exec, ctx: 4, replyRes: 40, op: MV.opQuotaAttach, seq: 2, Array(tokenA)).0, 0)
    }

    func testLoadAdminKeyFromHexAndRawFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mvgpu-key-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hexFile = dir.appendingPathComponent("hex.key")
        let hex = adminKey.map { String(format: "%02x", $0) }.joined()
        try (hex + "\n").write(to: hexFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(try Limits.loadAdminKey(fromPath: hexFile.path), adminKey)

        let rawFile = dir.appendingPathComponent("raw.key")
        try adminKey.write(to: rawFile)
        XCTAssertEqual(try Limits.loadAdminKey(fromPath: rawFile.path), adminKey)

        let zeroFile = dir.appendingPathComponent("zero.key")
        try String(repeating: "00", count: 32).write(to: zeroFile, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try Limits.loadAdminKey(fromPath: zeroFile.path))
    }
}
