import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// One context's command buffers must not hold up another's, and a context must not be able to block the
/// device: each context has its own executor process and command queue, a cap on outstanding command
/// buffers that fails at once instead of blocking, and destroying a context ends whatever it left waiting.
final class QueueTests: XCTestCase {
    private var exec: MetalExecutor!
    private let q = DispatchQueue(label: "test.device")

    override func setUpWithError() throws {
        MetalExecutor.executorPathOverride = try builtExecutorPath()
        exec = try MetalExecutor()
        for ctx in [UInt32(1), 2] {
            try exec.createContext(id: ctx, capset: MV.capsetID, name: "c\(ctx)")
            try exec.createResource(id: ctx * 10 + 1, size: exec.pageSize, owner: ctx)
            try exec.createResource(id: ctx * 10 + 2, size: exec.pageSize, owner: ctx)
            exec.context(ctx)!.statusRes = ctx * 10 + 1
            exec.context(ctx)!.replyRes = ctx * 10 + 2
        }
        // Create event 1 in context 2's executor.
        let done = expectation(description: "event new")
        let payload = Data(le32(MV.opEventNew) + le32(16) + le32(1) + le32(1))
        q.async { self.exec.query(self.exec.context(2)!, payload: payload, deviceQueue: self.q) { done.fulfill() } }
        wait(for: [done], timeout: 20)
        XCTAssertEqual(Int32(littleEndian: exec.resource(22)!.ptr.load(fromByteOffset: 4, as: Int32.self)), 0)
    }

    override func tearDown() {
        q.sync { exec?.reset() }
        MetalExecutor.executorPathOverride = nil
    }

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    private func header(seq: UInt32, slot: UInt32) -> [UInt8] { le32(MV.opCBBegin) + le32(16) + le32(seq) + le32(slot) }

    /// Status slot `slot` of context `ctx`: (seq, err).
    private func status(_ ctx: UInt32, slot: UInt32 = 0) -> (UInt32, Int32) {
        let p = exec.resource(ctx * 10 + 1)!.ptr + Int(slot) * MV.statusSlotSize
        return (UInt32(littleEndian: p.load(fromByteOffset: 0, as: UInt32.self)),
                Int32(littleEndian: p.load(fromByteOffset: 4, as: Int32.self)))
    }

    /// Context 2 submits a command buffer waiting on event 1 for value 1; `done` runs when it completes.
    private func submitWaitingAsB(seq: UInt32, slot: UInt32, done: @escaping () -> Void = {}) {
        let p = header(seq: seq, slot: slot) + le32(MV.opEventWait) + le32(24) + le32(1) + le32(0) + le64(1)
        q.sync { exec.submitCommandBuffer(exec.context(2)!, payload: Data(p), deviceQueue: q, done: done) }
    }

    func testStuckContextDoesNotBlockAnother() {
        submitWaitingAsB(seq: 1, slot: 0)
        let done = expectation(description: "A's command buffer completes")
        q.async { self.exec.submitCommandBuffer(self.exec.context(1)!, payload: Data(self.header(seq: 5, slot: 0)), deviceQueue: self.q) { done.fulfill() } }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(status(1).0, 5, "A's status was not written while B is stuck")
    }

    func testInFlightCapFailsInsteadOfBlocking() {
        let cap = exec.limits.maxInFlightPerContext
        for i in 0..<cap { submitWaitingAsB(seq: UInt32(1 + i), slot: UInt32(i)) }
        let t0 = Date()
        let refused = expectation(description: "the command buffer past the cap fails")
        submitWaitingAsB(seq: 999, slot: UInt32(cap)) { refused.fulfill() }
        wait(for: [refused], timeout: 1)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.5, "the submit blocked")
        let (seq, err) = status(2, slot: UInt32(cap))
        XCTAssertEqual(seq, 999)
        XCTAssertEqual(err, -1, "a command buffer past the cap was accepted")
    }

    func testDestroyDrainsStuckCommandBuffers() {
        let drained = expectation(description: "B's stuck command buffer completes after destroy")
        submitWaitingAsB(seq: 1, slot: 0) { drained.fulfill() }
        q.sync { exec.destroyContext(2) }
        wait(for: [drained], timeout: 3)
    }
}
