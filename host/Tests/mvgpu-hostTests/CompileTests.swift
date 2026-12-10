import Darwin
import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// Shader compiles run in each context's own executor process, off the device queue. One context's stuck
/// executor must not hold up another's compiles, and a context cannot create objects without bound. Map
/// offsets the guest kernel sends are checked without an addition that could overflow.
final class CompileTests: XCTestCase {
    private let q = DispatchQueue(label: "test.device")
    private var execs: [MetalExecutor] = []

    override func setUpWithError() throws {
        MetalExecutor.executorPathOverride = try builtExecutorPath()
    }

    override func tearDown() {
        q.sync { for e in execs { e.reset() } }
        execs.removeAll()
        MetalExecutor.executorPathOverride = nil
    }

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private func str(_ s: String) -> [UInt8] {
        let b = Array(s.utf8)
        return le32(UInt32(b.count)) + b + [UInt8](repeating: 0, count: (4 - b.count % 4) % 4)
    }

    private func make(_ limits: ((inout Limits) -> Void)? = nil) throws -> MetalExecutor {
        var l = Limits.defaults(for: MTLCreateSystemDefaultDevice()!)
        limits?(&l)
        let e = try MetalExecutor(limits: l)
        execs.append(e)
        for (ctx, reply) in [(UInt32(1), UInt32(12)), (2, 22)] {
            try e.createContext(id: ctx, capset: MV.capsetID, name: "c\(ctx)")
            try e.createResource(id: reply, size: e.pageSize, owner: ctx)
            e.context(ctx)!.replyRes = reply
        }
        return e
    }

    /// Sends a ring-1 query from `ctx` and returns its reply's error code once the reply arrives.
    private func query(_ e: MetalExecutor, _ ctx: UInt32, op: UInt32, seq: UInt32, _ body: [UInt8], timeout: Double = 20) -> Int32? {
        let payload = Data(le32(op) + le32(UInt32(12 + body.count)) + le32(seq) + body)
        let done = expectation(description: "query \(op) from \(ctx)")
        q.async { e.query(e.context(ctx)!, payload: payload, deviceQueue: self.q) { done.fulfill() } }
        guard XCTWaiter().wait(for: [done], timeout: timeout) == .completed else { return nil }
        let p = e.resource(ctx * 10 + 2)!.ptr
        XCTAssertEqual(UInt32(littleEndian: p.load(fromByteOffset: 0, as: UInt32.self)), seq)
        return Int32(littleEndian: p.load(fromByteOffset: 4, as: Int32.self))
    }

    func testOneContextsCompileDoesNotBlockAnother() throws {
        let e = try make()
        // Start context 1's executor and freeze it completely with SIGSTOP, then send it a compile.
        XCTAssertEqual(query(e, 1, op: MV.opEventNew, seq: 1, le32(1)), 0)
        let pid1 = try XCTUnwrap(q.sync { e.context(1)?.exec?.pid })
        kill(pid1, SIGSTOP)
        defer { kill(pid1, SIGCONT) }
        let src = "kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i; }"
        let c1Payload = Data(le32(MV.opLibraryNew) + le32(UInt32(12 + 12 + str(src).count)) + le32(2) + le32(1) + le32(0) + le32(0) + str(src))
        q.async { e.query(e.context(1)!, payload: c1Payload, deviceQueue: self.q) {} }

        let err = query(e, 2, op: MV.opLibraryNew, seq: 3, le32(1) + le32(0) + le32(0) + str(src), timeout: 20)
        XCTAssertEqual(err, 0, "context 2's compile waited behind context 1's")
    }

    func testObjectsPerContextAreCapped() throws {
        let e = try make { $0.maxObjectsPerContext = 3 }
        for id in 1...3 { XCTAssertEqual(query(e, 2, op: MV.opEventNew, seq: UInt32(id), le32(UInt32(id))), 0) }
        XCTAssertEqual(query(e, 2, op: MV.opEventNew, seq: 9, le32(4)), -1, "a fourth object past the cap")
    }

    func testMapRangeIsCheckedWithoutOverflow() {
        let page = UInt64(getpagesize()), region: UInt64 = 8 << 30
        XCTAssertTrue(MetalVirtioGPU.mapFits(offset: 0, size: page, regionSize: region))
        XCTAssertTrue(MetalVirtioGPU.mapFits(offset: region - page, size: page, regionSize: region))
        XCTAssertFalse(MetalVirtioGPU.mapFits(offset: region - page, size: 2 * page, regionSize: region))
        XCTAssertFalse(MetalVirtioGPU.mapFits(offset: UInt64.max - (page - 1), size: page, regionSize: region), "would wrap")
    }
}
