import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// Two contexts on the host's own Metal device. Context 1 (A) owns resource 10; context 2 (B) owns 20 and
/// 22, and 21 is B's status blob. Tests submit command buffers as B and read B's status slot.
class DeviceTestCase: XCTestCase {
    var exec: MetalExecutor!
    let deviceQueue = DispatchQueue(label: "test.device")
    var page: Int { exec.pageSize }

    let ctxA: UInt32 = 1, ctxB: UInt32 = 2
    let aBuf: UInt32 = 10, bDst: UInt32 = 20, bStatus: UInt32 = 21, bSrc: UInt32 = 22

    override func setUpWithError() throws {
        exec = try MetalExecutor()
        try exec.createContext(id: ctxA, capset: MV.capsetID, name: "a")
        try exec.createContext(id: ctxB, capset: MV.capsetID, name: "b")
        try exec.createResource(id: aBuf, size: page, owner: ctxA)
        try exec.createResource(id: bDst, size: page, owner: ctxB)
        try exec.createResource(id: bStatus, size: page, owner: ctxB)
        try exec.createResource(id: bSrc, size: page, owner: ctxB)
        exec.context(ctxB)!.statusRes = bStatus
        fill(aBuf, 0xAB)
        fill(bDst, 0x00)
        fill(bSrc, 0xCD)
    }

    func fill(_ res: UInt32, _ byte: UInt8) {
        let r = exec.resource(res)!
        memset(r.ptr, Int32(byte), r.size)
    }

    func bytes(_ res: UInt32, _ n: Int = 64) -> [UInt8] {
        let r = exec.resource(res)!
        return Array(UnsafeBufferPointer(start: r.ptr.assumingMemoryBound(to: UInt8.self), count: n))
    }

    func record(_ op: UInt32, _ body: [UInt8] = []) -> [UInt8] {
        le32(op) + le32(UInt32(8 + body.count)) + body
    }

    func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    func blitCopy(_ src: UInt32, _ dst: UInt32, srcOff: UInt64 = 0, dstOff: UInt64 = 0, _ size: UInt64) -> [UInt8] {
        record(MV.opBlitCopy, le32(src) + le32(dst) + le64(srcOff) + le64(dstOff) + le64(size))
    }

    /// Gives B a trivial compute pipeline at id 1.
    func addPipelineForB() throws {
        let src = "kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i; }"
        let lib = try exec.device.makeLibrary(source: src, options: nil)
        let fn = try XCTUnwrap(lib.makeFunction(name: "k"))
        exec.context(ctxB)!.pipelines[1] = try exec.device.makeComputePipelineState(function: fn)
    }

    /// Submits B's command buffer (sequence 7, status slot 0) and returns B's status slot: (seq, err, message).
    func submitAsB(_ records: [[UInt8]]) -> (UInt32, Int32, String) {
        let payload = Data(record(MV.opCBBegin, le32(7) + le32(0)) + records.flatMap { $0 })
        let done = expectation(description: "done")
        exec.submitCommandBuffer(exec.context(ctxB)!, payload: payload, deviceQueue: deviceQueue) { done.fulfill() }
        wait(for: [done], timeout: 10)
        let p = exec.resource(bStatus)!.ptr
        let seq = UInt32(littleEndian: p.load(fromByteOffset: 0, as: UInt32.self))
        let err = Int32(littleEndian: p.load(fromByteOffset: 4, as: Int32.self))
        let msg = String(cString: (p + 8).assumingMemoryBound(to: CChar.self))
        return (seq, err, msg)
    }
}
