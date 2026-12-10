import Darwin
import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// Re-review findings on the mtlv path: a function-constant index that trips Metal's always-on assertion
/// (N4), blobs pinned by waiting command buffers outside the limits (N1), and compile macros that become
/// compiler arguments (N9). Runs against real sandboxed `mvgpu-exec` processes.
final class MtlvFixTests: XCTestCase {
    private let q = DispatchQueue(label: "test.device")
    private var page: Int { Int(getpagesize()) }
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
    private func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private func rec(_ op: UInt32, _ body: [UInt8] = []) -> [UInt8] { le32(op) + le32(UInt32(8 + body.count)) + body }
    private func str(_ s: String) -> [UInt8] {
        let b = Array(s.utf8)
        return le32(UInt32(b.count)) + b + [UInt8](repeating: 0, count: (4 - b.count % 4) % 4)
    }

    private func make(_ tune: ((inout Limits) -> Void)? = nil) throws -> MetalExecutor {
        var l = Limits.defaults(for: MTLCreateSystemDefaultDevice()!)
        tune?(&l)
        let e = try MetalExecutor(limits: l)
        execs.append(e)
        try e.createContext(id: 1, capset: MV.capsetID, name: "a")
        try e.createResource(id: 100, size: page, owner: 1)
        try e.createResource(id: 101, size: page, owner: 1)
        e.context(1)!.statusRes = 100
        e.context(1)!.replyRes = 101
        return e
    }

    private func query(_ e: MetalExecutor, op: UInt32, seq: UInt32, _ body: [UInt8], timeout: Double = 20) -> Int32? {
        let payload = Data(le32(op) + le32(UInt32(12 + body.count)) + le32(seq) + body)
        let done = expectation(description: "query \(op)")
        q.async { e.query(e.context(1)!, payload: payload, deviceQueue: self.q) { done.fulfill() } }
        guard XCTWaiter().wait(for: [done], timeout: timeout) == .completed else { return nil }
        return Int32(littleEndian: e.resource(101)!.ptr.load(fromByteOffset: 4, as: Int32.self))
    }

    private func library(_ e: MetalExecutor, _ src: String, macros: [(String, String)] = []) -> Int32? {
        var body = le32(1) + le32(0) + le32(UInt32(macros.count))
        for (k, v) in macros { body += str(k) + str(v) }
        return query(e, op: MV.opLibraryNew, seq: 1, body + str(src))
    }

    /// Waits until context 1's executor has been granted blob `id`.
    private func waitBlobGranted(_ e: MetalExecutor, _ id: UInt32, timeout: Double = 5) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if q.sync(execute: { e.context(1)?.exec?.blobsGiven.contains(id) ?? false }) { return true }
            usleep(10_000)
        }
        return false
    }

    // MARK: N4

    private let constantKernel = "constant int c [[function_constant(0)]];\nkernel void k(device int* o [[buffer(0)]]) { o[0] = c; }"

    func testFunctionConstantIndexPastTheLimitIsRefused() throws {
        let e = try make()
        XCTAssertEqual(library(e, constantKernel), 0)
        let r = query(e, op: MV.opPipelineNew, seq: 2, le32(1) + le32(1) + le32(1) + str("k") + le32(65_536) + le32(MV.constInt) + le32(7))
        XCTAssertEqual(r, -1, "index 65,536 reached MTLFunctionConstantValues")
    }

    func testFunctionConstantIndexWithinTheLimitIsAccepted() throws {
        let e = try make()
        XCTAssertEqual(library(e, constantKernel), 0)
        XCTAssertEqual(query(e, op: MV.opPipelineNew, seq: 2, le32(1) + le32(1) + le32(1) + str("k") + le32(0) + le32(MV.constInt) + le32(7)), 0)
    }

    /// Only the protocol's three types (short, int, bool) are accepted; any other number used to be taken as bool.
    func testUnknownFunctionConstantTypeIsRefused() throws {
        let e = try make()
        XCTAssertEqual(library(e, "constant bool c [[function_constant(0)]];\nkernel void k(device int* o [[buffer(0)]]) { o[0] = c; }"), 0)
        XCTAssertEqual(query(e, op: MV.opPipelineNew, seq: 2, le32(1) + le32(1) + le32(1) + str("k") + le32(0) + le32(MV.constBool) + le32(1)), 0)
        XCTAssertEqual(query(e, op: MV.opPipelineNew, seq: 3, le32(2) + le32(1) + le32(1) + str("k") + le32(0) + le32(99) + le32(1)), -1)
    }

    // MARK: N1

    /// A command buffer from context 1 that fills blob `id` and then waits on event 7 for value 1.
    private func submitFillAndWait(_ e: MetalExecutor, blob id: UInt32, size: Int, done: @escaping () -> Void) {
        var p = rec(MV.opCBBegin, le32(id) + le32(0))
        p += rec(MV.opEncBlit) + rec(MV.opBlitFill, le32(id) + le32(0x5A) + le64(0) + le64(UInt64(size))) + rec(MV.opEncEnd)
        p += rec(MV.opEventWait, le32(7) + le32(0) + le64(1))
        q.sync { e.submitCommandBuffer(e.context(1)!, payload: Data(p), deviceQueue: q, done: done) }
    }

    func testBlobHeldByAWaitingCommandBufferStillCounts() throws {
        let blob = 64 * page
        let e = try make { $0.maxBlobBytes = UInt64(blob + 2 * self.page) }
        XCTAssertEqual(query(e, op: MV.opEventNew, seq: 1, le32(7)), 0)
        try e.createResource(id: 200, size: blob, owner: 1)
        submitFillAndWait(e, blob: 200, size: blob) {}
        XCTAssertTrue(waitBlobGranted(e, 200), "executor never fetched blob 200")
        q.sync { _ = e.removeResource(200) }  // the guest's UNREF while the command buffer still holds it
        XCTAssertThrowsError(try e.createResource(id: 201, size: blob, owner: 1), "a pinned blob stopped counting")
    }

    /// The guest frees the event its command buffer waits on, then closes the context: destroy must still
    /// end the waiting command buffer, or it and its blobs stay on the GPU for good.
    func testDestroyReleasesAWaitOnAFreedEvent() throws {
        let e = try make()
        XCTAssertEqual(query(e, op: MV.opEventNew, seq: 1, le32(7)), 0)
        try e.createResource(id: 200, size: page, owner: 1)
        let drained = expectation(description: "the waiting command buffer completes")
        submitFillAndWait(e, blob: 200, size: page) { drained.fulfill() }
        XCTAssertEqual(query(e, op: MV.opObjectFree, seq: 2, le32(3) + le32(7)), 0)
        q.sync { e.destroyContext(1) }
        wait(for: [drained], timeout: 3)
    }

    func testBlobBytesReturnOnceTheBufferIsFreed() throws {
        let blob = 64 * page
        let e = try make { $0.maxBlobBytes = UInt64(blob + 2 * self.page) }
        XCTAssertEqual(query(e, op: MV.opEventNew, seq: 1, le32(7)), 0)
        try e.createResource(id: 200, size: blob, owner: 1)
        let drained = expectation(description: "drained")
        submitFillAndWait(e, blob: 200, size: blob) { drained.fulfill() }
        XCTAssertTrue(waitBlobGranted(e, 200))
        q.sync { _ = e.removeResource(200) }
        q.sync { e.destroyContext(1) }
        wait(for: [drained], timeout: 3)
        q.sync {}
        try e.createContext(id: 1, capset: MV.capsetID, name: "again")
        let end = Date().addingTimeInterval(3)
        var made = false
        while !made && Date() < end {
            made = (try? e.createResource(id: 202, size: blob, owner: 1)) != nil
            if !made { usleep(50_000); q.sync {} }
        }
        XCTAssertTrue(made, "the freed blob's bytes never came back to the budget")
    }

    /// Even without destroying the context, once a waiting CB finishes and Metal frees its MTLBuffer in the
    /// executor, EXEC_MSG_BLOB_FREED returns the bytes to the host's BlobBudget.
    func testBlobBytesReturnWhenWaitingCommandBufferCompletes() throws {
        let blob = 64 * page
        let e = try make { $0.maxBlobBytes = UInt64(blob + 2 * self.page) }
        XCTAssertEqual(query(e, op: MV.opEventNew, seq: 1, le32(7)), 0)
        try e.createResource(id: 200, size: blob, owner: 1)
        let drained = expectation(description: "waiting cb completes after signal")
        submitFillAndWait(e, blob: 200, size: blob) { drained.fulfill() }
        XCTAssertTrue(waitBlobGranted(e, 200))
        q.sync { _ = e.removeResource(200) }
        XCTAssertThrowsError(try e.createResource(id: 201, size: blob, owner: 1))
        // Signal event 7 from a second CB in the same context.
        let sigDone = expectation(description: "signal cb")
        let sig = rec(MV.opCBBegin, le32(2) + le32(1)) + rec(MV.opEventSignal, le32(7) + le32(0) + le64(1))
        q.sync { e.submitCommandBuffer(e.context(1)!, payload: Data(sig), deviceQueue: q) { sigDone.fulfill() } }
        wait(for: [drained, sigDone], timeout: 10)
        let end = Date().addingTimeInterval(3)
        var made = false
        while !made && Date() < end {
            made = (try? e.createResource(id: 202, size: blob, owner: 1)) != nil
            if !made { usleep(20_000) }
        }
        XCTAssertTrue(made, "the executor's freed blob did not return its bytes to the budget")
    }

    // MARK: N9

    func testMacroValuesCannotCarryCompilerArguments() throws {
        let e = try make()
        let src = "#ifndef INJECTED\n#error not injected\n#endif\nkernel void k(device int* o [[buffer(0)]]) { o[0] = X; }"
        XCTAssertEqual(library(e, src, macros: [("X", "1 -DINJECTED=1")]), -1, "a macro value became a compiler argument")
    }

    func testOrdinaryMacrosStillWork() throws {
        let e = try make()
        // Without Metal's shared PCH (the executor's sandbox blocks the user-wide cache), metal_stdlib is
        // parsed with the guest's macros in scope, so single-letter names like X/Y collide with Metal's own
        // template parameters; ordinary macro names (like llama.cpp's) compile cleanly.
        XCTAssertEqual(library(e, "kernel void k(device int* o [[buffer(0)]]) { o[0] = FOO + BAR; }", macros: [("FOO", "1"), ("BAR", "-2")]), 0)
    }

    func testMacroNamesMustBeIdentifiers() throws {
        let e = try make()
        XCTAssertEqual(library(e, "kernel void k(device int* o [[buffer(0)]]) { o[0] = 1; }", macros: [("X -DY", "1")]), -1)
    }
}
