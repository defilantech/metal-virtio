import Darwin
import Foundation
import XCTest

@testable import mvgpu_host

/// Re-review findings on the executor's lifecycle, assuming a compromised executor: one that stops reading
/// must not wedge the device queue (N5); executors end when the device stops, even one that ignores its
/// socket and SIGTERM (N6); each runs in its own process group, cannot read the device process's arguments,
/// and gets no guest work before its sandbox check passes (N8); its output reaches the device's log only
/// escaped and rate-limited (N11).
final class ExecutorLifecycleTests: XCTestCase {
    private var exec: MetalExecutor!
    private let q = DispatchQueue(label: "test.device")
    private var stubDir: URL?
    private var started: [pid_t] = []

    private var realExecutor: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/mvgpu-exec").path
    }

    override func setUpWithError() throws {
        exec = try MetalExecutor()
        try exec.createContext(id: 2, capset: MV.capsetID, name: "b")
    }

    override func tearDown() {
        for p in started { kill(p, SIGKILL) }
        exec?.reset()
        MetalExecutor.executorPathOverride = nil
        logSink = nil
        if let d = stubDir { try? FileManager.default.removeItem(at: d) }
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

    private func start() throws -> ExecutorProcess {
        let ex = try XCTUnwrap(q.sync { exec.executorProcess(exec.context(2)!, deviceQueue: q) })
        started.append(ex.pid)
        return ex
    }

    private func hello(_ ex: ExecutorProcess, timeout: Double = 10) -> String? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let h = q.sync(execute: { ex.hello }) { return h }
            usleep(20_000)
        }
        return nil
    }

    private func gone(_ pid: pid_t, within seconds: Double) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            usleep(20_000)
        }
        return false
    }

    /// Whether the device queue runs a block within `seconds`.
    private func deviceQueueAnswers(within seconds: Double) -> Bool {
        let done = expectation(description: "device queue")
        q.async { done.fulfill() }
        return XCTWaiter().wait(for: [done], timeout: seconds) == .completed
    }

    private let helloOK = """
        #!/usr/bin/python3
        import os, signal, struct, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        m = b"pid 0, sandbox: \(ExecutorProcess.sandboxChecks.map { "\($0) denied" }.joined(separator: ", "))"
        os.write(3, struct.pack("<IIQQ", 13, 0, 0, len(m)) + m)
        time.sleep(60)
        """

    // MARK: N5

    func testExecutorThatStopsReadingDoesNotBlockTheDeviceQueue() throws {
        MetalExecutor.executorPathOverride = try stub(helloOK)
        let ex = try start()
        XCTAssertNotNil(hello(ex))
        let big = Data(count: 16 << 20)
        q.async { ex.runBatch(big) { _, _ in } }
        q.async { ex.runBatch(big) { _, _ in } }
        XCTAssertTrue(deviceQueueAnswers(within: 2), "one executor's full socket held up the device queue")
    }

    func testExecutorPastItsWriteBacklogIsKilled() throws {
        MetalExecutor.executorPathOverride = try stub(helloOK)
        let ex = try start()
        XCTAssertNotNil(hello(ex))
        let big = Data(count: 32 << 20)
        var failed = 0
        for _ in 0..<6 { q.async { ex.runBatch(big) { err, _ in if err != 0 { failed += 1 } } } }
        XCTAssertTrue(gone(ex.pid, within: 5), "an executor that stopped reading kept its backlog growing")
        XCTAssertTrue(deviceQueueAnswers(within: 2))
        XCTAssertEqual(q.sync { failed }, 6, "its batches did not fail")
    }

    // MARK: N6

    func testKillAllEndsAnExecutorThatIgnoresItsSocket() throws {
        MetalExecutor.executorPathOverride = try stub(helloOK)
        let ex = try start()
        XCTAssertNotNil(hello(ex))
        ExecutorProcess.killAll()
        XCTAssertTrue(gone(ex.pid, within: 2), "an executor outlived the device")
    }

    func testDeviceStopEndsExecutors() throws {
        MetalExecutor.executorPathOverride = try stub(helloOK)
        let ex = try start()
        XCTAssertNotNil(hello(ex))
        q.sync { exec.deviceStopped() }
        XCTAssertTrue(gone(ex.pid, within: 2), "an executor outlived the device")
        XCTAssertTrue(exec.contexts.isEmpty)
    }

    // MARK: N8

    func testExecutorRunsInItsOwnProcessGroup() throws {
        MetalExecutor.executorPathOverride = try stub(helloOK)
        let ex = try start()
        XCTAssertEqual(getpgid(ex.pid), ex.pid, "the executor shares a process group with the device and its siblings")
    }

    func testExecutorCannotReadTheDeviceProcess() throws {
        guard FileManager.default.isExecutableFile(atPath: realExecutor) else { throw XCTSkip("mvgpu-exec not built") }
        MetalExecutor.executorPathOverride = realExecutor
        let h = try XCTUnwrap(hello(try start()))
        XCTAssertTrue(h.contains("reading the device process's arguments denied"), h)
        XCTAssertTrue(h.contains("reading the device process's path denied"), h)
    }

    /// The stub looks for guest work before it reports (a failing) sandbox check: there must be none.
    func testNoGuestWorkBeforeTheSandboxCheckPasses() throws {
        let path = try stub("""
            #!/usr/bin/python3
            import os, select, struct, time
            time.sleep(0.5)
            r, _, _ = select.select([3], [], [], 0)
            if r:
                open(os.environ["TMPDIR"] + "got-work", "w").close()
            m = b"pid 0, sandbox: network ALLOWED"
            os.write(3, struct.pack("<IIQQ", 13, 0, 0, len(m)) + m)
            time.sleep(30)
            """)
        MetalExecutor.executorPathOverride = path
        let ex = try start()
        let done = expectation(description: "batch refused")
        var err: Int32 = 0
        q.async { ex.runBatch(Data([0, 0, 0, 0])) { e, _ in err = e; done.fulfill() } }
        wait(for: [done], timeout: 5)
        XCTAssertNotEqual(err, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ex.privateDir + "/got-work"), "the executor got guest work before its check")
    }

    /// The gate is exact: every expected check must report denied. A HELLO that lists none, or leaves
    /// one out, gets no guest work (re-review of #1).
    func testSandboxVerdictNeedsEveryCheckDenied() {
        let all = ExecutorProcess.sandboxChecks.map { "\($0) denied" }
        XCTAssertNil(ExecutorProcess.sandboxVerdict("pid 1, sandbox: " + all.joined(separator: ", ")))
        XCTAssertNotNil(ExecutorProcess.sandboxVerdict("pid 1, sandbox: "), "a HELLO with no checks passed")
        XCTAssertNotNil(ExecutorProcess.sandboxVerdict("pid 1, sandbox: " + all.dropLast().joined(separator: ", ")),
                        "a HELLO missing a check passed")
        var one = all
        one[0] = "\(ExecutorProcess.sandboxChecks[0]) ALLOWED"
        XCTAssertNotNil(ExecutorProcess.sandboxVerdict("pid 1, sandbox: " + one.joined(separator: ", ")))
        XCTAssertNotNil(ExecutorProcess.sandboxVerdict("sandbox: could not apply the profile: x"))
    }

    func testHelloWithoutChecksGetsNoGuestWork() throws {
        MetalExecutor.executorPathOverride = try stub("""
            #!/usr/bin/python3
            import os, struct, time
            m = b"pid 0, sandbox: "
            os.write(3, struct.pack("<IIQQ", 13, 0, 0, len(m)) + m)
            time.sleep(30)
            """)
        let ex = try start()
        let done = expectation(description: "batch refused")
        var err: Int32 = 0
        q.async { ex.runBatch(Data([0, 0, 0, 0])) { e, _ in err = e; done.fulfill() } }
        wait(for: [done], timeout: 5)
        XCTAssertNotEqual(err, 0, "an executor that reported no checks got guest work")
    }

    func testTheRealExecutorPassesTheGate() throws {
        guard FileManager.default.isExecutableFile(atPath: realExecutor) else { throw XCTSkip("mvgpu-exec not built") }
        MetalExecutor.executorPathOverride = realExecutor
        let h = try XCTUnwrap(hello(try start()))
        XCTAssertNil(ExecutorProcess.sandboxVerdict(h), h)
    }

    // MARK: N11

    func testExecutorOutputIsEscapedAndRateLimited() throws {
        var lines: [String] = []
        let lock = NSLock()
        logSink = { s in lock.lock(); lines.append(s); lock.unlock() }
        MetalExecutor.executorPathOverride = try stub("""
            #!/usr/bin/python3
            import os, sys, time
            for i in range(2000):
                sys.stderr.write("\\x1b[2Jmarker %d\\n" % i)
            sys.stderr.flush()
            time.sleep(30)
            """)
        _ = try start()
        usleep(1_500_000)
        lock.lock()
        let mine = lines.filter { $0.contains("marker") }
        lock.unlock()
        XCTAssertGreaterThan(mine.count, 0, "the executor's output did not go through the device's log")
        XCTAssertFalse(mine.contains { $0.contains("\u{1b}") }, "an escape sequence reached the log")
        XCTAssertLessThan(mine.count, 600, "the executor's output was not rate-limited")
    }
}
