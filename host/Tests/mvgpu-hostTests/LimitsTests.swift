import Darwin
import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// One guest must not exhaust the Mac: contexts, executor processes, blobs (count and bytes) and request
/// sizes have limits, and a request beyond one fails instead of being served.
final class LimitsTests: XCTestCase {
    private let q = DispatchQueue(label: "test.device")

    private func executor(_ limits: (inout Limits) -> Void) throws -> MetalExecutor {
        var l = Limits.defaults(for: MTLCreateSystemDefaultDevice()!)
        limits(&l)
        return try MetalExecutor(limits: l)
    }

    func testDefaultsAreTheDocumentedOnes() throws {
        let dev = MTLCreateSystemDefaultDevice()!
        let l = Limits.defaults(for: dev)
        XCTAssertEqual(l.maxContexts, 64)
        XCTAssertEqual(l.maxExecutors, 32)
        XCTAssertEqual(l.maxBlobs, 16_384)
        XCTAssertEqual(l.maxBlobBytes, dev.recommendedMaxWorkingSetSize)
        XCTAssertEqual(l.maxRequestBytes, 64 << 20)
        XCTAssertEqual(l.maxInFlightPerContext, 32)
    }

    func testContextsBeyondTheCapAreRefused() throws {
        let e = try executor { $0.maxContexts = 2 }
        try e.createContext(id: 1, capset: MV.capsetID, name: "a")
        try e.createContext(id: 2, capset: MV.capsetID, name: "b")
        XCTAssertThrowsError(try e.createContext(id: 3, capset: MV.capsetID, name: "c"))
        XCTAssertNoThrow(try e.createContext(id: 2, capset: MV.capsetID, name: "b again"), "replacing a live id is not a new context")
        e.destroyContext(1)
        XCTAssertNoThrow(try e.createContext(id: 3, capset: MV.capsetID, name: "c"))
    }

    func testExecutorsBeyondTheCapAreRefused() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/mvgpu-exec").path
        guard FileManager.default.isExecutableFile(atPath: path) else { throw XCTSkip("mvgpu-exec not built") }
        MetalExecutor.executorPathOverride = path
        defer { MetalExecutor.executorPathOverride = nil }
        let e = try executor { $0.maxExecutors = 1 }
        defer { e.reset() }
        try e.createContext(id: 1, capset: MV.capsetID, name: "a")
        try e.createContext(id: 2, capset: MV.capsetID, name: "b")
        XCTAssertNotNil(q.sync { e.executorProcess(e.context(1)!, deviceQueue: q) })
        XCTAssertNil(q.sync { e.executorProcess(e.context(2)!, deviceQueue: q) }, "a second executor started past the cap")
        e.destroyContext(1)
        XCTAssertNotNil(q.sync { e.executorProcess(e.context(2)!, deviceQueue: q) }, "the freed slot is usable")
    }

    func testBlobCountCap() throws {
        let e = try executor { $0.maxBlobs = 3 }
        try e.createContext(id: 1, capset: MV.capsetID, name: "a")
        for id in 1...3 { try e.createResource(id: UInt32(id), size: e.pageSize, owner: 1) }
        XCTAssertThrowsError(try e.createResource(id: 4, size: e.pageSize, owner: 1))
        _ = e.removeResource(2)
        XCTAssertNoThrow(try e.createResource(id: 4, size: e.pageSize, owner: 1))
    }

    func testBlobBytesCap() throws {
        let e = try executor { $0.maxBlobBytes = UInt64(3 * Int(getpagesize())) }
        try e.createContext(id: 1, capset: MV.capsetID, name: "a")
        try e.createResource(id: 1, size: 2 * e.pageSize, owner: 1)
        try e.createResource(id: 2, size: e.pageSize, owner: 1)
        XCTAssertThrowsError(try e.createResource(id: 3, size: e.pageSize, owner: 1))
        _ = e.removeResource(1)
        XCTAssertNoThrow(try e.createResource(id: 3, size: 2 * e.pageSize, owner: 1))
        _ = e.takeAllResources()
        XCTAssertNoThrow(try e.createResource(id: 4, size: 3 * e.pageSize, owner: 1), "a reset frees the budget")
    }

    func testOversizeRequestIsRefused() {
        let l = Limits.defaults(for: MTLCreateSystemDefaultDevice()!)
        XCTAssertTrue(MetalVirtioGPU.acceptRequest(byteCount: 64 << 20, limits: l))
        XCTAssertFalse(MetalVirtioGPU.acceptRequest(byteCount: (64 << 20) + 1, limits: l))
    }

    /// launchd starts processes with 256 open files; every blob holds one, so the device raises its limit to
    /// cover the blob and executor caps, or refuses to start.
    func testFileLimitCoversTheCaps() throws {
        let l = Limits.defaults(for: MTLCreateSystemDefaultDevice()!)
        try raiseFileLimit(for: l)
        var rl = rlimit()
        getrlimit(RLIMIT_NOFILE, &rl)
        XCTAssertGreaterThanOrEqual(UInt64(rl.rlim_cur), UInt64(l.maxBlobs + l.maxExecutors + 256))
        var tooMany = l
        tooMany.maxBlobs = 10_000_000
        XCTAssertThrowsError(try raiseFileLimit(for: tooMany), "a cap no file limit can cover must stop the device")
    }
}
