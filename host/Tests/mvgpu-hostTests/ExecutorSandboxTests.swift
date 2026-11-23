import Darwin
import Foundation
import XCTest

@testable import mvgpu_host

/// The executor is where a guest's Metal work runs; if a guest corrupts it, its sandbox is what is left.
/// It gets a private directory (no user-wide cache or temp dir, no other app's files, no shared Metal
/// shader cache), no view of other processes, and only the environment it needs; mvgpu-host refuses an
/// executor whose self-check reports anything allowed, and kills one that sends an oversize message.
final class ExecutorSandboxTests: XCTestCase {
    private var exec: MetalExecutor!
    private let q = DispatchQueue(label: "test.device")
    private var stubDir: URL?

    private var realExecutor: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/mvgpu-exec").path
    }

    override func setUpWithError() throws {
        guard FileManager.default.isExecutableFile(atPath: realExecutor) else { throw XCTSkip("mvgpu-exec not built") }
        MetalExecutor.executorPathOverride = realExecutor
        exec = try MetalExecutor()
        try exec.createContext(id: 2, capset: MV.capsetID, name: "b")
    }

    override func tearDown() {
        exec?.reset()
        MetalExecutor.executorPathOverride = nil
        if let d = stubDir { try? FileManager.default.removeItem(at: d) }
        unsetenv("MVGPU_TEST_CANARY")
    }

    private func start() throws -> ExecutorProcess {
        let ex = q.sync { exec.executorProcess(exec.context(2)!, deviceQueue: q) }
        return try XCTUnwrap(ex)
    }

    /// The executor's HELLO (its sandbox self-check), once it has arrived.
    private func hello(_ ex: ExecutorProcess, timeout: Double = 10) -> String? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let h = q.sync(execute: { ex.hello }) { return h }
            usleep(20_000)
        }
        return nil
    }

    private func stub(_ script: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mvgpu-stub-\(getpid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stubDir = dir
        let f = dir.appendingPathComponent("mvgpu-exec")
        try script.write(to: f, atomically: true, encoding: .utf8)
        chmod(f.path, 0o755)
        return f.path
    }

    private func gone(_ pid: pid_t, within seconds: Double) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            usleep(20_000)
        }
        return false
    }

    // MARK: the real executor's self-check

    func testExecutorCannotReadOtherCacheEntries() throws {
        let h = try XCTUnwrap(hello(try start()))
        XCTAssertTrue(h.contains("reading other cache entries denied"), h)
    }

    func testExecutorCannotWriteOutsideItsDir() throws {
        let h = try XCTUnwrap(hello(try start()))
        XCTAssertTrue(h.contains("writing outside its own directory denied"), h)
    }

    func testExecutorCannotListProcesses() throws {
        let h = try XCTUnwrap(hello(try start()))
        XCTAssertTrue(h.contains("listing processes denied"), h)
    }

    func testEverySelfCheckIsDenied() throws {
        let h = try XCTUnwrap(hello(try start()))
        XCTAssertFalse(h.contains("ALLOWED"), h)
        XCTAssertFalse(h.contains("NO METAL DEVICE"), h)
    }

    /// The narrowed sandbox must still let Metal compile, build a pipeline and dispatch.
    func testExecutorStillCompilesAndRuns() throws {
        let ex = try start()
        let enc = MsgExecHarness()
        let dev = enc.handle(), src = enc.handle(), lib = enc.handle(), name = enc.handle(), fn = enc.handle(), ps = enc.handle()
        let body = enc.body([
            enc.function("MTLCreateSystemDefaultDevice", result: dev),
            enc.classMsg("NSString", "stringWithCString:encoding:", result: src,
                         [.cstring("kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i; }"), .u64(4)]),
            enc.msg(dev, "newLibraryWithSource:options:error:", result: lib, [.object(src), .null, .null]),
            enc.classMsg("NSString", "stringWithCString:encoding:", result: name, [.cstring("k"), .u64(4)]),
            enc.msg(lib, "newFunctionWithName:", result: fn, [.object(name)]),
            enc.msg(dev, "newComputePipelineStateWithFunction:error:", result: ps, [.object(fn), .null]),
        ])
        let done = expectation(description: "batch")
        var result: (Int32, Data) = (0, Data())
        q.async { ex.runBatch(Data(body)) { err, reply in result = (err, reply); done.fulfill() } }
        wait(for: [done], timeout: 20)
        XCTAssertEqual(result.0, 0, String(decoding: result.1.prefix { $0 != 0 }, as: UTF8.self))
        XCTAssertGreaterThanOrEqual(result.1.count, 12)
        if result.1.count >= 12 {
            XCTAssertEqual(result.1[0], UInt8(ascii: "O"))
            XCTAssertEqual(result.1[8], 1, "no pipeline came back")
        }
    }

    // MARK: what mvgpu-host enforces

    func testExecutorEnvironmentIsScrubbed() throws {
        setenv("MVGPU_TEST_CANARY", "leaked", 1)
        MetalExecutor.executorPathOverride = try stub("#!/bin/sh\n/usr/bin/env > \"${TMPDIR}env.tmp\" && /bin/mv \"${TMPDIR}env.tmp\" \"${TMPDIR}env.txt\"\nexec /bin/sleep 5\n")
        let ex = try start()
        let file = URL(fileURLWithPath: ex.privateDir).appendingPathComponent("env.txt")
        let end = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: file.path) && Date() < end { usleep(20_000) }
        let env = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(env.contains("MVGPU_TEST_CANARY"), "the executor inherited mvgpu-host's environment")
        XCTAssertTrue(env.contains("TMPDIR=\(ex.privateDir)/"), env)
        XCTAssertTrue(env.contains("HOME=\(ex.privateDir)\n"), env)
        XCTAssertTrue(env.contains("PATH=/usr/bin:/bin\n"), env)
    }

    func testPrivateDirIsPerExecutorAndRemoved() throws {
        let ex = try start()
        let dir = ex.privateDir
        var st = stat()
        XCTAssertEqual(stat(dir, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        exec.destroyContext(2)
        let end = Date().addingTimeInterval(3)
        while FileManager.default.fileExists(atPath: dir) && Date() < end { usleep(20_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir), "the private directory outlived its executor")
    }

    func testHostRefusesAnExecutorReportingAllowed() throws {
        let hello = "pid 1, sandbox: network ALLOWED"
        MetalExecutor.executorPathOverride = try stub("""
            #!/usr/bin/python3
            import os, struct, time
            m = b"\(hello)"
            os.write(3, struct.pack("<IIQQ", 13, 0, 0, len(m)) + m)
            time.sleep(30)
            """)
        let ex = try start()
        let pid = ex.pid
        let done = expectation(description: "batch refused")
        var err: Int32 = 0
        usleep(500_000)
        q.async { ex.runBatch(Data([0, 0, 0, 0])) { e, _ in err = e; done.fulfill() } }
        wait(for: [done], timeout: 5)
        XCTAssertNotEqual(err, 0, "a batch ran on an executor whose sandbox self-check failed")
        XCTAssertTrue(gone(pid, within: 3), "the refused executor was left running")
    }

    func testOversizeExecutorMessageKillsExecutor() throws {
        MetalExecutor.executorPathOverride = try stub("""
            #!/usr/bin/python3
            import os, struct, time
            os.write(3, struct.pack("<IIQQ", 10, 0, 1, (64 << 20) + 1))
            time.sleep(30)
            """)
        let pid = try start().pid
        XCTAssertTrue(gone(pid, within: 4), "an executor that announced an oversize message was left running")
    }
}
