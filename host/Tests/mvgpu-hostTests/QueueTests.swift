import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// One context's command buffers must not hold up another's, and a context must not be able to block the
/// device: each context has its own command queue, a cap on outstanding command buffers that fails at
/// once instead of blocking, and destroying a context releases whatever it left waiting.
final class QueueTests: XCTestCase {
    private var exec: MetalExecutor!
    private let q = DispatchQueue(label: "test.device")

    override func setUpWithError() throws {
        exec = try MetalExecutor(allowSharedMtlv: true)  // two mtlv tenants, on purpose
        for (ctx, status) in [(UInt32(1), UInt32(11)), (2, 21)] {
            try exec.createContext(id: ctx, capset: MV.capsetID, name: "c\(ctx)")
            try exec.createResource(id: status, size: exec.pageSize, owner: ctx)
            exec.context(ctx)!.statusRes = status
        }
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
    @discardableResult
    private func submitWaitingAsB(seq: UInt32, slot: UInt32, done: @escaping () -> Void = {}) -> MTLSharedEvent {
        let ctx = exec.context(2)!
        let ev = ctx.events[1] ?? exec.device.makeSharedEvent()!
        ctx.events[1] = ev
        let p = header(seq: seq, slot: slot) + le32(MV.opEventWait) + le32(24) + le32(1) + le32(0) + le64(1)
        exec.submitCommandBuffer(ctx, payload: Data(p), deviceQueue: q, done: done)
        return ev
    }

    func testStuckContextDoesNotBlockAnother() {
        let ev = submitWaitingAsB(seq: 1, slot: 0)
        defer { ev.signaledValue = 1 }
        let done = expectation(description: "A's command buffer completes")
        exec.submitCommandBuffer(exec.context(1)!, payload: Data(header(seq: 5, slot: 0)), deviceQueue: q) { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(status(1).0, 5, "A's status was not written while B is stuck")
    }

    func testInFlightCapFailsInsteadOfBlocking() {
        let cap = exec.limits.maxInFlightPerContext
        let ev = submitWaitingAsB(seq: 1, slot: 0)
        defer { ev.signaledValue = 1 }
        for i in 1..<cap { submitWaitingAsB(seq: UInt32(1 + i), slot: UInt32(i)) }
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
        exec.destroyContext(2)
        wait(for: [drained], timeout: 2)
    }
}
