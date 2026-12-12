import Foundation
import Metal
import XCTest
@testable import mvgpu_host

/// Tests for per-context active command-buffer shaping (`Limits.maxActiveCommandBuffersPerContext`).
final class CommandBufferShapingTests: XCTestCase {
    override func setUpWithError() throws {
        MetalExecutor.executorPathOverride = try builtExecutorPath()
    }

    override func tearDown() {
        MetalExecutor.executorPathOverride = nil
    }

    private static let noopShader = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void touch(device uint *buf [[buffer(0)]], uint gid [[thread_position_in_grid]]) {
        buf[gid] = buf[gid] + 1;
    }
    """

    private func record(_ op: UInt32, _ body: (inout Writer) -> Void) -> Data {
        var b = Writer()
        body(&b)
        var out = Writer()
        out.u32(op)
        out.u32(UInt32(8 + b.data.count))
        out.append(b.data)
        return out.data
    }

    private func putString(_ w: inout Writer, _ s: String) {
        let bytes = Data(s.utf8)
        w.u32(UInt32(bytes.count))
        w.append(bytes)
        let rem = bytes.count % 4
        if rem != 0 { w.append(Data(count: 4 - rem)) }
    }

    private func setupMtlvContext(_ exec: MetalExecutor, id: UInt32, baseRes: UInt32, q: DispatchQueue) throws -> (MetalExecutor.Context, UInt32, UInt32) {
        try exec.createContext(id: id, capset: MV.capsetID, name: "shape-\(id)")
        let ctx = exec.context(id)!
        let replyRes = baseRes
        let statusRes = baseRes + 1
        let dataRes = baseRes + 2
        try exec.createResource(id: replyRes, size: 65536, owner: id)
        try exec.createResource(id: statusRes, size: 65536, owner: id)
        try exec.createResource(id: dataRes, size: 16384, owner: id)

        func runQuery(_ payload: Data) {
            let exp = expectation(description: "query")
            q.async { exec.query(ctx, payload: payload, deviceQueue: q) { exp.fulfill() } }
            wait(for: [exp], timeout: 10)
        }

        runQuery(record(MV.opSetup) { w in
            w.u32(1); w.u32(replyRes); w.u32(statusRes)
        })
        runQuery(record(MV.opLibraryNew) { w in
            w.u32(2); w.u32(1); w.u32(0); w.u32(0); putString(&w, Self.noopShader)
        })
        runQuery(record(MV.opPipelineNew) { w in
            w.u32(3); w.u32(1); w.u32(1); w.u32(0); putString(&w, "touch")
        })
        return (ctx, statusRes, dataRes)
    }

    private func makeCB(seq: UInt32, dataRes: UInt32) -> Data {
        var cb = Data()
        cb.append(record(MV.opCBBegin) { w in w.u32(seq); w.u32(seq) })
        cb.append(record(MV.opEncCompute) { w in w.u32(0) })
        cb.append(record(MV.opSetPipeline) { w in w.u32(1) })
        cb.append(record(MV.opSetBuffer) { w in w.u32(0); w.u32(dataRes); w.u64(0) })
        cb.append(record(MV.opDispatch) { w in
            w.u32(1); w.u32(1); w.u32(1)
            w.u32(1); w.u32(1); w.u32(1)
        })
        cb.append(record(MV.opEncEnd) { _ in })
        return cb
    }

    func testShapingCapsActiveCommandBuffersAndPreservesFIFOOrder() throws {
        guard let dev = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        var limits = Limits.defaults(for: dev)
        limits.maxActiveCommandBuffersPerContext = 1
        XCTAssertEqual(limits.effectiveMaxActiveCommandBuffersPerContext, 1)
        XCTAssertTrue(limits.contextQuotaSummary?.contains("active-cbs=1") == true)

        let exec = try MetalExecutor(limits: limits)
        defer { exec.deviceStopped() }
        let q = DispatchQueue(label: "test.shape.fifo")

        let (ctx, statusRes, dataRes) = try setupMtlvContext(exec, id: 1, baseRes: 100, q: q)

        let count = 6
        var completedOrder: [UInt32] = []
        let allDone = expectation(description: "all 6 CBs complete")
        allDone.expectedFulfillmentCount = count

        q.async {
            for seq in UInt32(1)...UInt32(count) {
                let payload = self.makeCB(seq: seq, dataRes: dataRes)
                exec.submitCommandBuffer(ctx, payload: payload, deviceQueue: q) {
                    completedOrder.append(seq)
                    allDone.fulfill()
                }
            }
            // Only 1 CB may be actively dispatched while the remaining 5 wait in pendingCBs.
            XCTAssertEqual(ctx.activeCBs, 1)
            XCTAssertEqual(ctx.pendingCBs.count, count - 1)
            XCTAssertEqual(ctx.inFlight, count)
        }

        wait(for: [allDone], timeout: 15)

        q.sync {
            XCTAssertEqual(ctx.peakActiveCBs, 1, "active CBs must never exceed configured cap of 1")
            XCTAssertEqual(ctx.activeCBs, 0)
            XCTAssertEqual(ctx.pendingCBs.count, 0)
            XCTAssertEqual(ctx.inFlight, 0)
            XCTAssertEqual(completedOrder, [1, 2, 3, 4, 5, 6], "shaped CBs must complete in FIFO submission order")

            let status = exec.ownedResource(statusRes, by: ctx)!
            for seq in 1...count {
                let err = status.ptr.loadUnaligned(fromByteOffset: seq * MV.statusSlotSize + 4, as: Int32.self).littleEndian
                XCTAssertEqual(err, 0, "cb \(seq) should succeed")
            }
            let data = exec.ownedResource(dataRes, by: ctx)!
            let counter = data.ptr.loadUnaligned(as: UInt32.self).littleEndian
            XCTAssertEqual(counter, UInt32(count), "every shaped compute dispatch should have executed")
        }
    }

    func testDestroyContextDrainsQueuedCommandBuffersWithoutHangingFences() throws {
        guard let dev = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        var limits = Limits.defaults(for: dev)
        limits.maxActiveCommandBuffersPerContext = 1

        let exec = try MetalExecutor(limits: limits)
        defer { exec.deviceStopped() }
        let q = DispatchQueue(label: "test.shape.destroy")

        let (ctx, _, dataRes) = try setupMtlvContext(exec, id: 2, baseRes: 200, q: q)

        let count = 5
        let allDone = expectation(description: "all submitted CBs complete or drain on destroy")
        allDone.expectedFulfillmentCount = count

        q.async {
            for seq in UInt32(1)...UInt32(count) {
                let payload = self.makeCB(seq: seq, dataRes: dataRes)
                exec.submitCommandBuffer(ctx, payload: payload, deviceQueue: q) {
                    allDone.fulfill()
                }
            }
            XCTAssertEqual(ctx.pendingCBs.count, count - 1)
            exec.destroyContext(2)
            XCTAssertEqual(ctx.pendingCBs.count, 0)
        }

        wait(for: [allDone], timeout: 15)
    }
}
