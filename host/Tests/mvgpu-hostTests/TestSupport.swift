import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// Locates the built `mvgpu-exec` binary next to the SwiftPM build output (debug or release).
func builtExecutorPath(file: StaticString = #filePath) throws -> String {
    let buildDir = URL(fileURLWithPath: "\(file)").deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".build")
    for sub in ["debug/mvgpu-exec", "arm64-apple-macosx/debug/mvgpu-exec", "release/mvgpu-exec", "arm64-apple-macosx/release/mvgpu-exec"] {
        let p = buildDir.appendingPathComponent(sub).path
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    throw XCTSkip("mvgpu-exec is not built under \(buildDir.path)")
}

/// Two contexts on the host's own Metal device, each backed by a real sandboxed `mvgpu-exec` process.
/// Context 1 (A) owns resource 10; context 2 (B) owns 20, 22, 21 (status) and 23 (reply). Tests submit
/// command buffers as B and read B's status slot.
class DeviceTestCase: XCTestCase {
    var exec: MetalExecutor!
    let deviceQueue = DispatchQueue(label: "test.device")
    var page: Int { exec.pageSize }

    let ctxA: UInt32 = 1, ctxB: UInt32 = 2
    let aBuf: UInt32 = 10, bDst: UInt32 = 20, bStatus: UInt32 = 21, bSrc: UInt32 = 22, bReply: UInt32 = 23

    override func setUpWithError() throws {
        MetalExecutor.executorPathOverride = try builtExecutorPath()
        exec = try MetalExecutor()
        try exec.createContext(id: ctxA, capset: MV.capsetID, name: "a")
        try exec.createContext(id: ctxB, capset: MV.capsetID, name: "b")
        try exec.createResource(id: aBuf, size: page, owner: ctxA)
        try exec.createResource(id: bDst, size: page, owner: ctxB)
        try exec.createResource(id: bStatus, size: page, owner: ctxB)
        try exec.createResource(id: bSrc, size: page, owner: ctxB)
        try exec.createResource(id: bReply, size: page, owner: ctxB)
        exec.context(ctxB)!.statusRes = bStatus
        exec.context(ctxB)!.replyRes = bReply
        fill(aBuf, 0xAB)
        fill(bDst, 0x00)
        fill(bSrc, 0xCD)
    }

    override func tearDown() {
        deviceQueue.sync { exec?.reset() }
        MetalExecutor.executorPathOverride = nil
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

    func str(_ s: String) -> [UInt8] {
        let b = Array(s.utf8)
        return le32(UInt32(b.count)) + b + [UInt8](repeating: 0, count: (4 - b.count % 4) % 4)
    }

    func blitCopy(_ src: UInt32, _ dst: UInt32, srcOff: UInt64 = 0, dstOff: UInt64 = 0, _ size: UInt64) -> [UInt8] {
        record(MV.opBlitCopy, le32(src) + le32(dst) + le64(srcOff) + le64(dstOff) + le64(size))
    }

    func queryAsB(op: UInt32, seq: UInt32, _ body: [UInt8]) -> Int32 {
        let payload = Data(le32(op) + le32(UInt32(12 + body.count)) + le32(seq) + body)
        let done = expectation(description: "query \(op)")
        deviceQueue.async { self.exec.query(self.exec.context(self.ctxB)!, payload: payload, deviceQueue: self.deviceQueue) { done.fulfill() } }
        wait(for: [done], timeout: 20)
        return Int32(littleEndian: exec.resource(bReply)!.ptr.load(fromByteOffset: 4, as: Int32.self))
    }

    /// Gives B a trivial compute pipeline at id 1 inside B's executor process.
    func addPipelineForB() throws {
        let src = "kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i; }"
        XCTAssertEqual(queryAsB(op: MV.opLibraryNew, seq: 1, le32(1) + le32(0) + le32(0) + str(src)), 0)
        XCTAssertEqual(queryAsB(op: MV.opPipelineNew, seq: 2, le32(1) + le32(1) + le32(0) + str("k")), 0)
    }

    /// Submits B's command buffer (sequence 7, status slot 0) and returns B's status slot: (seq, err, message).
    func submitAsB(_ records: [[UInt8]]) -> (UInt32, Int32, String) {
        let payload = Data(record(MV.opCBBegin, le32(7) + le32(0)) + records.flatMap { $0 })
        let done = expectation(description: "done")
        deviceQueue.async {
            self.exec.submitCommandBuffer(self.exec.context(self.ctxB)!, payload: payload, deviceQueue: self.deviceQueue) { done.fulfill() }
        }
        wait(for: [done], timeout: 20)
        let p = exec.resource(bStatus)!.ptr
        let seq = UInt32(littleEndian: p.load(fromByteOffset: 0, as: UInt32.self))
        let err = Int32(littleEndian: p.load(fromByteOffset: 4, as: Int32.self))
        let msg = String(cString: (p + 8).assumingMemoryBound(to: CChar.self))
        return (seq, err, msg)
    }
}
