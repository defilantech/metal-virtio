import Foundation
import XCTest

@testable import mvgpu_host

/// A guest names blobs by number, and may only use its own: a command buffer from one context must not
/// read, write or bind a buffer another context created. Runs on the host's own Metal device, no VM.
final class OwnershipTests: XCTestCase {
    private var exec: MetalExecutor!
    private let deviceQueue = DispatchQueue(label: "test.device")
    private var page: Int { exec.pageSize }

    // Context 1 (A) owns resource 10. Context 2 (B) owns 20 and 22, and 21 is B's status blob.
    private let ctxA: UInt32 = 1, ctxB: UInt32 = 2
    private let aBuf: UInt32 = 10, bDst: UInt32 = 20, bStatus: UInt32 = 21, bSrc: UInt32 = 22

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

    // MARK: helpers

    private func fill(_ res: UInt32, _ byte: UInt8) {
        let r = exec.resource(res)!
        memset(r.ptr, Int32(byte), r.size)
    }

    private func bytes(_ res: UInt32, _ n: Int = 64) -> [UInt8] {
        let r = exec.resource(res)!
        return Array(UnsafeBufferPointer(start: r.ptr.assumingMemoryBound(to: UInt8.self), count: n))
    }

    private func record(_ op: UInt32, _ body: [UInt8] = []) -> [UInt8] {
        var out = le32(op) + le32(UInt32(8 + body.count))
        out += body
        return out
    }

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    /// Submits B's command buffer (sequence 7, status slot 0) and returns B's status slot: (seq, err, message).
    private func submitAsB(_ records: [[UInt8]]) -> (UInt32, Int32, String) {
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

    private func blitCopy(_ src: UInt32, _ dst: UInt32, _ size: UInt64) -> [UInt8] {
        record(MV.opBlitCopy, le32(src) + le32(dst) + le64(0) + le64(0) + le64(size))
    }

    // MARK: control

    func testCopyBetweenOwnBuffersSucceeds() {
        let (seq, err, msg) = submitAsB([record(MV.opEncBlit), blitCopy(bSrc, bDst, 64), record(MV.opEncEnd)])
        XCTAssertEqual(seq, 7)
        XCTAssertEqual(err, 0, msg)
        XCTAssertEqual(bytes(bDst), [UInt8](repeating: 0xCD, count: 64))
    }

    // MARK: another context's buffer

    func testBlitCopyFromAnotherContextsBufferIsRejected() {
        let (seq, err, msg) = submitAsB([record(MV.opEncBlit), blitCopy(aBuf, bDst, 64), record(MV.opEncEnd)])
        XCTAssertEqual(seq, 7)
        XCTAssertEqual(err, -1, "B read A's buffer")
        XCTAssertTrue(msg.contains("not this context's"), msg)
        XCTAssertEqual(bytes(bDst), [UInt8](repeating: 0x00, count: 64))
    }

    func testBlitCopyIntoAnotherContextsBufferIsRejected() {
        let (_, err, msg) = submitAsB([record(MV.opEncBlit), blitCopy(bSrc, aBuf, 64), record(MV.opEncEnd)])
        XCTAssertEqual(err, -1, "B wrote A's buffer")
        XCTAssertTrue(msg.contains("not this context's"), msg)
        XCTAssertEqual(bytes(aBuf), [UInt8](repeating: 0xAB, count: 64))
    }

    func testBlitFillOnAnotherContextsBufferIsRejected() {
        let fillA = record(MV.opBlitFill, le32(aBuf) + le32(0x11) + le64(0) + le64(64))
        let (_, err, msg) = submitAsB([record(MV.opEncBlit), fillA, record(MV.opEncEnd)])
        XCTAssertEqual(err, -1, "B filled A's buffer")
        XCTAssertTrue(msg.contains("not this context's"), msg)
        XCTAssertEqual(bytes(aBuf), [UInt8](repeating: 0xAB, count: 64))
    }

    func testSetBufferWithAnotherContextsBufferIsRejected() {
        let bindA = record(MV.opSetBuffer, le32(0) + le32(aBuf) + le64(0))
        let (_, err, msg) = submitAsB([record(MV.opEncCompute, le32(0)), bindA, record(MV.opEncEnd)])
        XCTAssertEqual(err, -1, "B bound A's buffer")
        XCTAssertTrue(msg.contains("not this context's"), msg)
    }
}
