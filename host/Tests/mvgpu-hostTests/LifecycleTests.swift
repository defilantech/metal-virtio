import Darwin
import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// Contexts and executors must end cleanly: on destroy, on device reset (a guest reboot) and when the guest
/// reuses a live context id. Linux restarts resource and context ids at boot, so ownership must not match
/// across a reset, a stale executor must get nothing, and a completion that outlives its context must not
/// write into the next context's blobs.
final class LifecycleTests: XCTestCase {
    private var exec: MetalExecutor!
    private let q = DispatchQueue(label: "test.device")

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/mvgpu-exec").path
        guard FileManager.default.isExecutableFile(atPath: dir) else {
            throw XCTSkip("mvgpu-exec is not built at \(dir)")
        }
        MetalExecutor.executorPathOverride = dir
        exec = try MetalExecutor()
        try exec.createContext(id: 2, capset: MV.capsetID, name: "b")
        try exec.createResource(id: 21, size: exec.pageSize, owner: 2)
        exec.context(2)!.statusRes = 21
    }

    override func tearDown() {
        exec?.reset()
        MetalExecutor.executorPathOverride = nil
    }

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    private func gone(_ pid: pid_t, within seconds: Double = 2) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            usleep(20_000)
        }
        return false
    }

    private func startExecutor(_ ctx: UInt32) throws -> ExecutorProcess {
        let ex = q.sync { exec.executorProcess(exec.context(ctx)!, deviceQueue: q) }
        return try XCTUnwrap(ex, "executor did not start")
    }

    /// Submits a command buffer from context 2 that waits on event 1 (value 1); returns the event.
    private func submitWaiting() -> MTLSharedEvent {
        let ev = exec.device.makeSharedEvent()!
        exec.context(2)!.events[1] = ev
        var p = le32(MV.opCBBegin) + le32(16) + le32(9) + le32(0)
        p += le32(MV.opEventWait) + le32(24) + le32(1) + le32(0) + le64(1)
        exec.submitCommandBuffer(exec.context(2)!, payload: Data(p), deviceQueue: q) {}
        return ev
    }

    private func statusSeq(_ res: UInt32) -> UInt32 {
        UInt32(littleEndian: exec.resource(res)!.ptr.load(fromByteOffset: 0, as: UInt32.self))
    }

    // MARK: ownership across a reset

    func testOldContextCannotSeeNextBootsResource() throws {
        let old = exec.context(2)!
        exec.reset()
        _ = exec.takeAllResources()
        try exec.createContext(id: 2, capset: MV.capsetID, name: "b, next boot")
        try exec.createResource(id: 21, size: exec.pageSize, owner: 2)
        XCTAssertNil(exec.ownedResource(21, by: old), "the old boot's context owns the next boot's blob")
        XCTAssertNotNil(exec.ownedResource(21, by: exec.context(2)!))
    }

    // MARK: executors end

    func testDestroyTerminatesExecutors() throws {
        let pid = try startExecutor(2).pid
        exec.destroyContext(2)
        XCTAssertTrue(gone(pid), "executor \(pid) still running after destroy")
    }

    /// A compromised executor ignores the closed socket; the device kills it after a short grace period.
    func testDestroyKillsAnExecutorThatIgnoresShutdown() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mvgpu-stubborn-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stub = dir.appendingPathComponent("mvgpu-exec")
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: stub, atomically: true, encoding: .utf8)
        chmod(stub.path, 0o755)
        defer { try? FileManager.default.removeItem(at: dir) }
        MetalExecutor.executorPathOverride = stub.path
        let pid = try startExecutor(2).pid
        XCTAssertFalse(gone(pid, within: 0.2), "the stub should still be running")
        exec.destroyContext(2)
        XCTAssertTrue(gone(pid, within: 3), "an executor that ignores shutdown was left running")
    }

    func testResetTerminatesExecutors() throws {
        let pid = try startExecutor(2).pid
        exec.reset()
        XCTAssertTrue(gone(pid), "executor \(pid) still running after reset")
    }

    func testReplacingALiveContextTearsItDown() throws {
        let pid = try startExecutor(2).pid
        try exec.createContext(id: 2, capset: MV.capsetID, name: "b again")
        XCTAssertTrue(gone(pid), "executor \(pid) of the replaced context still running")
    }

    func testStaleExecutorIsNotGrantedBlobs() throws {
        let ex = try startExecutor(2)
        exec.destroyContext(2)
        try exec.createContext(id: 2, capset: MV.capsetID, name: "b, reused id")
        _ = exec.removeResource(21)
        try exec.createResource(id: 21, size: exec.pageSize, owner: 2)
        q.sync { exec.grantBlob(to: ex, request: 1, res: 21) }
        XCTAssertFalse(ex.blobsGiven.contains(21), "a stale executor was granted the reused id's blob")
    }

    // MARK: completions that outlive their context

    func testCompletionAfterDestroyIsDropped() throws {
        let ev = submitWaiting()
        exec.destroyContext(2)
        try exec.createContext(id: 2, capset: MV.capsetID, name: "b, reused id")
        _ = exec.removeResource(21)
        try exec.createResource(id: 21, size: exec.pageSize, owner: 2)
        exec.context(2)!.statusRes = 21
        ev.signaledValue = 1
        q.sync {}
        usleep(300_000)
        q.sync {}
        XCTAssertEqual(statusSeq(21), 0, "the old context's completion wrote into the new context's status blob")
    }

    func testCompletionAfterResetIsDropped() throws {
        let ev = submitWaiting()
        exec.reset()
        _ = exec.takeAllResources()
        try exec.createContext(id: 2, capset: MV.capsetID, name: "b, next boot")
        try exec.createResource(id: 21, size: exec.pageSize, owner: 2)
        exec.context(2)!.statusRes = 21
        ev.signaledValue = 1
        q.sync {}
        usleep(300_000)
        q.sync {}
        XCTAssertEqual(statusSeq(21), 0, "the old boot's completion wrote into the next boot's status blob")
    }

    // MARK: churn

    func testContextChurnLeavesNothing() throws {
        let before = exec.contexts.count
        for i in 0..<1000 {
            try exec.createContext(id: 5, capset: MV.capsetID, name: "churn")
            try exec.createResource(id: UInt32(1000 + i), size: exec.pageSize, owner: 5)
            _ = exec.removeResource(UInt32(1000 + i))
            exec.destroyContext(5)
        }
        var pids: [pid_t] = []
        for _ in 0..<10 {
            try exec.createContext(id: 6, capset: MV.capsetID, name: "churn with executor")
            pids.append(try startExecutor(6).pid)
            exec.destroyContext(6)
        }
        XCTAssertEqual(exec.contexts.count, before)
        XCTAssertNil(exec.resources[1999])
        for pid in pids { XCTAssertTrue(gone(pid), "executor \(pid) left running") }
    }
}
