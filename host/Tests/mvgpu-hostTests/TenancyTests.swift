import Darwin
import Foundation
import XCTest

@testable import mvgpu_host

/// Each mtlv context runs in its own sandboxed `mvgpu-exec` process, with its own GPU address space.
/// Multiple mtlv tenants share one device safely without an opt-in flag: a shader forging another
/// tenant's GPU buffer address reads nothing from it, killing one tenant's executor leaves others
/// running, and a single context still cannot switch between mtlv and metal-cpp.
final class TenancyTests: XCTestCase {
    private var exec: MetalExecutor!
    private let q = DispatchQueue(label: "test.device")

    override func setUpWithError() throws {
        MetalExecutor.executorPathOverride = try builtExecutorPath()
        exec = try MetalExecutor()
        for ctx in [UInt32(1), 2, 3] {
            try exec.createContext(id: ctx, capset: MV.capsetID, name: "c\(ctx)")
            try exec.createResource(id: ctx * 10 + 1, size: exec.pageSize, owner: ctx)
            try exec.createResource(id: ctx * 10 + 2, size: exec.pageSize, owner: ctx)
            exec.context(ctx)!.statusRes = ctx * 10 + 1
            exec.context(ctx)!.replyRes = ctx * 10 + 2
        }
    }

    override func tearDown() {
        q.sync { exec?.reset() }
        MetalExecutor.executorPathOverride = nil
    }

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private func rec(_ op: UInt32, _ body: [UInt8] = []) -> [UInt8] { le32(op) + le32(UInt32(8 + body.count)) + body }
    private func str(_ s: String) -> [UInt8] {
        let b = Array(s.utf8)
        return le32(UInt32(b.count)) + b + [UInt8](repeating: 0, count: (4 - b.count % 4) % 4)
    }

    private func query(_ ctx: UInt32, op: UInt32, seq: UInt32, _ body: [UInt8] = []) -> (Int32, Data) {
        let payload = Data(le32(op) + le32(UInt32(12 + body.count)) + le32(seq) + body)
        let done = expectation(description: "query \(ctx):\(op)")
        q.async { self.exec.query(self.exec.context(ctx)!, payload: payload, deviceQueue: self.q) { done.fulfill() } }
        wait(for: [done], timeout: 20)
        let p = exec.resource(ctx * 10 + 2)!.ptr
        let err = Int32(littleEndian: p.load(fromByteOffset: 4, as: Int32.self))
        let len = Int(UInt32(littleEndian: p.load(fromByteOffset: 8, as: UInt32.self)))
        return (err, Data(bytes: p + 16, count: len))
    }

    private func submit(_ ctx: UInt32, seq: UInt32 = 5, _ records: [[UInt8]] = []) -> (Int32, String) {
        let payload = Data(rec(MV.opCBBegin, le32(seq) + le32(0)) + records.flatMap { $0 })
        let done = expectation(description: "cb \(ctx):\(seq)")
        q.async { self.exec.submitCommandBuffer(self.exec.context(ctx)!, payload: payload, deviceQueue: self.q) { done.fulfill() } }
        wait(for: [done], timeout: 20)
        let p = exec.resource(ctx * 10 + 1)!.ptr
        let err = Int32(littleEndian: p.load(fromByteOffset: 4, as: Int32.self))
        return (err, String(cString: (p + 8).assumingMemoryBound(to: CChar.self)))
    }

    func testMultipleMtlvContextsRunInSeparateSandboxedExecutors() throws {
        XCTAssertEqual(submit(1).0, 0)
        XCTAssertEqual(submit(2).0, 0)
        XCTAssertEqual(submit(3).0, 0)
        let ex1 = try XCTUnwrap(q.sync { exec.context(1)?.exec })
        let ex2 = try XCTUnwrap(q.sync { exec.context(2)?.exec })
        let ex3 = try XCTUnwrap(q.sync { exec.context(3)?.exec })
        XCTAssertEqual(Set([ex1.pid, ex2.pid, ex3.pid]).count, 3, "mtlv contexts shared an executor process")
        for ex in [ex1, ex2, ex3] {
            let h = try XCTUnwrap(q.sync { ex.hello })
            XCTAssertNil(ExecutorProcess.sandboxVerdict(h), h)
        }
    }

    /// Forged GPU pointer attack across two mtlv contexts (mtlv counterpart to poc/mtlcpp/tests/forge.cpp):
    /// context 1 keeps a secret buffer mapped in its GPU address space and reveals its real GPU address;
    /// context 2 runs an MSL shader that dereferences that address and copies 1,024 words into its own buffer.
    /// With per-context executor processes, context 2 reads 0 of context 1's values and context 1 is unaffected.
    func testMtlvContextCannotReadAnotherContextsBufferByForgedGPUAddress() throws {
        let count = 1024
        let pattern: UInt32 = 0xC0FF_EE00
        let aSecret: UInt32 = 100, aAddr: UInt32 = 101
        let bAddrIn: UInt32 = 200, bOut: UInt32 = 201
        try exec.createResource(id: aSecret, size: exec.pageSize, owner: 1)
        try exec.createResource(id: aAddr, size: exec.pageSize, owner: 1)
        try exec.createResource(id: bAddrIn, size: exec.pageSize, owner: 2)
        try exec.createResource(id: bOut, size: exec.pageSize, owner: 2)

        let secretPtr = exec.resource(aSecret)!.ptr.assumingMemoryBound(to: UInt32.self)
        for i in 0..<count { secretPtr[i] = pattern &+ UInt32(i) }
        memset(exec.resource(bOut)!.ptr, 0, exec.pageSize)

        let revealSrc = """
            #include <metal_stdlib>
            using namespace metal;
            kernel void reveal(device const uint* secret [[buffer(0)]],
                               device ulong* out [[buffer(1)]],
                               uint i [[thread_position_in_grid]]) {
                if (i == 0) { out[0] = (ulong)secret; out[1] = secret[0]; }
            }
            """
        XCTAssertEqual(query(1, op: MV.opLibraryNew, seq: 1, le32(1) + le32(0) + le32(0) + str(revealSrc)).0, 0)
        XCTAssertEqual(query(1, op: MV.opPipelineNew, seq: 2, le32(1) + le32(1) + le32(0) + str("reveal")).0, 0)
        let (rErr, rMsg) = submit(1, seq: 1, [
            rec(MV.opEncCompute, le32(0)),
            rec(MV.opSetPipeline, le32(1)),
            rec(MV.opSetBuffer, le32(0) + le32(aSecret) + le64(0)),
            rec(MV.opSetBuffer, le32(1) + le32(aAddr) + le64(0)),
            rec(MV.opDispatch, le32(1) + le32(1) + le32(1) + le32(1) + le32(1) + le32(1)),
            rec(MV.opEncEnd),
        ])
        XCTAssertEqual(rErr, 0, rMsg)
        let aGPUAddr = exec.resource(aAddr)!.ptr.load(fromByteOffset: 0, as: UInt64.self)
        let aCheck = exec.resource(aAddr)!.ptr.load(fromByteOffset: 8, as: UInt64.self)
        XCTAssertNotEqual(aGPUAddr, 0, "did not obtain context 1's GPU address")
        XCTAssertEqual(aCheck, UInt64(pattern))

        // Context 2 tries to read 1,024 words at context 1's GPU address.
        exec.resource(bAddrIn)!.ptr.storeBytes(of: aGPUAddr, as: UInt64.self)
        let forgeSrc = """
            #include <metal_stdlib>
            using namespace metal;
            kernel void forge(device const ulong* addr [[buffer(0)]],
                              device uint* out [[buffer(1)]],
                              uint i [[thread_position_in_grid]]) {
                device const uint* p = (device const uint*)(addr[0]);
                out[i] = p[i];
            }
            """
        XCTAssertEqual(query(2, op: MV.opLibraryNew, seq: 1, le32(1) + le32(0) + le32(0) + str(forgeSrc)).0, 0)
        XCTAssertEqual(query(2, op: MV.opPipelineNew, seq: 2, le32(1) + le32(1) + le32(0) + str("forge")).0, 0)
        _ = submit(2, seq: 1, [
            rec(MV.opEncCompute, le32(0)),
            rec(MV.opSetPipeline, le32(1)),
            rec(MV.opSetBuffer, le32(0) + le32(bAddrIn) + le64(0)),
            rec(MV.opSetBuffer, le32(1) + le32(bOut) + le64(0)),
            rec(MV.opDispatch, le32(16) + le32(1) + le32(1) + le32(64) + le32(1) + le32(1)),
            rec(MV.opEncEnd),
        ])

        let outPtr = exec.resource(bOut)!.ptr.assumingMemoryBound(to: UInt32.self)
        var seen = 0
        for i in 0..<count where outPtr[i] == (pattern &+ UInt32(i)) { seen += 1 }
        XCTAssertEqual(seen, 0, "context 2 read \(seen) of \(count) values from context 1's buffer")

        // Context 1 keeps working cleanly after context 2's fault.
        XCTAssertEqual(submit(1, seq: 2).0, 0)
    }

    func testKillingOneMtlvExecutorDoesNotAffectAnother() throws {
        XCTAssertEqual(submit(1).0, 0)
        XCTAssertEqual(submit(2).0, 0)
        let pid2 = try XCTUnwrap(q.sync { exec.context(2)?.exec?.pid })
        kill(pid2, SIGKILL)
        let end = Date().addingTimeInterval(3)
        while q.sync(execute: { exec.context(2)?.exec?.stopped == nil }) && Date() < end { usleep(20_000) }
        XCTAssertEqual(submit(2, seq: 6).0, -1, "dead executor should fail context 2")
        XCTAssertEqual(submit(1, seq: 6).0, 0, "context 1 should be unaffected by context 2's crash")
    }

    func testMtlvMemoryInfoIsScopedToEachContext() throws {
        let bigSize = 8 << 20
        try exec.createResource(id: 100, size: bigSize, owner: 1)
        // Touch resource 100 in context 1 so context 1's executor maps it as an MTLBuffer.
        XCTAssertEqual(submit(1, seq: 1, [
            rec(MV.opEncBlit),
            rec(MV.opBlitFill, le32(100) + le32(0x11) + le64(0) + le64(UInt64(bigSize))),
            rec(MV.opEncEnd),
        ]).0, 0)
        let (e1, d1) = query(1, op: MV.opMemoryInfo, seq: 1)
        let (e2, d2) = query(2, op: MV.opMemoryInfo, seq: 1)
        XCTAssertEqual(e1, 0)
        XCTAssertEqual(e2, 0)
        XCTAssertEqual(d1.count, 16)
        XCTAssertEqual(d2.count, 16)
        let alloc1 = d1.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        let alloc2 = d2.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        XCTAssertGreaterThanOrEqual(alloc1, UInt64(bigSize), "context 1 should see its own 8 MiB buffer")
        XCTAssertLessThan(alloc2, UInt64(bigSize), "context 2 saw context 1's GPU allocation (\(alloc2) bytes)")
    }

    func testContextCannotSwitchPaths() throws {
        try exec.claim(exec.context(2)!, .metalCpp)
        let (err, msg) = submit(2)
        XCTAssertEqual(err, -1, "a metal-cpp context ran an mtlv command buffer")
        XCTAssertTrue(msg.contains("path"), msg)
        XCTAssertThrowsError(try exec.claim(exec.context(2)!, .mtlv), "a metal-cpp context claimed mtlv")
    }
}
