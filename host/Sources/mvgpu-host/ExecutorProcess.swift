import Darwin
import ExecIPC
import Foundation

/// One guest context's Metal executor, running as its own sandboxed process (mvgpu-exec, design.md
/// 7.2). Batches and event waits go to it over a socket; replies, events and blob requests come
/// back on a reader thread and are handled on the device queue, which owns everything here except
/// `sock` and the write backlog. Writes run on the executor's own writer queue, never the device queue: a
/// compromised executor that stops reading holds up only itself, and one whose backlog passes
/// `maxBacklog` is ended.
final class ExecutorProcess {
    private let ctxIDLock = NSLock()
    private var _ctxID: UInt32
    var ctxID: UInt32 {
        ctxIDLock.lock()
        defer { ctxIDLock.unlock() }
        return _ctxID
    }
    let binaryPath: String
    let pid: pid_t
    private let sock: Int32
    private let writeQueue: DispatchQueue
    private let backlogLock = NSLock()
    private var backlog = 0
    /// Bytes waiting to be written to one executor: two of the largest requests.
    static let maxBacklog = 128 << 20
    /// How long an executor has to report its sandbox check before it is refused.
    static let helloDeadline: TimeInterval = 10
    private let deviceQueue: DispatchQueue
    private weak var owner: MetalExecutor?

    // Device queue only.
    private var nextID: UInt64 = 1
    private var nextLeaseID: UInt64 = 1
    private var batches: [UInt64: (Int32, Data) -> Void] = [:]
    private var mtlvCBs: [UInt64: (seq: UInt32, slot: UInt32, done: (UInt32, UInt32, Int32, String?, UInt32) -> Void)] = [:]
    private var eventWaits: [UInt64: (UInt32, Data) -> Void] = [:]
    private(set) var blobsGiven = Set<UInt32>()
    /// Blob and private-allocation budget leases held by this executor until freed or reaped.
    private let leaseLock = NSLock()
    private var leasedBlobs: [UInt64: BlobLease] = [:]
    private var leasedMemory: [UInt64: BlobLease] = [:]
    private(set) var mtlvConfigured = false
    private(set) var stopped: String?
    /// The executor's sandbox self-check, as its HELLO reported it.
    private(set) var hello: String?
    /// Messages for the executor, held until its sandbox check passes: it gets no guest work before.
    private var held: [(UInt32, UInt64, Data)]? = []
    /// The executor's own directory (mode 0700, under the user's cache directory): its only writable place,
    /// its TMPDIR and HOME. Removed once the process is collected.
    let privateDir: String
    private var cleaned = false

    // Collecting the process: every waitpid and kill goes through `reapLock`, and kill only runs while
    // the process has not been collected, so it can never reach a recycled pid.
    private let reapLock = NSLock()
    private var exitStatus: Int32?

    init(path: String, ctxID: UInt32, deviceQueue: DispatchQueue, owner: MetalExecutor) throws {
        let dir = try ExecutorProcess.makePrivateDir()
        // Exactly this environment: nothing of mvgpu-host's (tokens, paths, settings) reaches the executor.
        let env = ["TMPDIR=\(dir)/", "HOME=\(dir)", "PATH=/usr/bin:/bin"]
        var cenv: [UnsafeMutablePointer<CChar>?] = env.map { strdup($0) } + [nil]
        defer { for p in cenv { free(p) } }
        _ = ExecutorProcess.killAllAtExit
        var s: Int32 = -1, logFD: Int32 = -1
        let pid = cenv.withUnsafeMutableBufferPointer { exec_spawn(path, $0.baseAddress, &s, &logFD) }
        guard pid > 0 else {
            try? FileManager.default.removeItem(atPath: dir)
            throw ProtocolError("starting \(path) failed: errno \(-pid)")
        }
        self.privateDir = dir
        self.binaryPath = path
        self._ctxID = ctxID
        self.pid = pid
        self.sock = s
        self.writeQueue = DispatchQueue(label: "mvgpu.exec.write.\(ctxID)")
        self.deviceQueue = deviceQueue
        self.owner = owner
        let reader = Thread { [weak self] in self?.readLoop() }
        reader.name = "mvgpu-exec reader \(ctxID)"
        reader.start()
        let output = Thread { ExecutorProcess.relayOutput(logFD, ctxID: ctxID) }
        output.name = "mvgpu-exec output \(ctxID)"
        output.start()
        deviceQueue.asyncAfter(deadline: .now() + ExecutorProcess.helloDeadline) { [weak self] in
            guard let self, self.hello == nil else { return }
            self.refuse("no sandbox check within \(Int(ExecutorProcess.helloDeadline)) s")
        }
    }

    /// Assigns a pre-warmed standby executor (ctxID == 0) to a live guest context.
    func assign(ctxID: UInt32) {
        ctxIDLock.lock()
        _ctxID = ctxID
        ctxIDLock.unlock()
    }

    deinit { close(sock) }

    /// Ends every executor this process started, at once: the device is stopping or the process exits. A
    /// compromised executor would ignore its closed socket and keep running.
    static func killAll() { exec_kill_all() }

    /// The checks mvgpu-exec runs inside its sandbox (`self_check` in mvgpu-exec/main.m), by the names it
    /// reports them under. Each must come back denied.
    static let sandboxChecks = [
        "reading the home directory",
        "reading other cache entries",
        "writing outside its own directory",
        "listing processes",
        "reading the device process's arguments",
        "reading the device process's path",
        "writing to /private/tmp",
        "network",
        "starting processes",
        "other Mach services (the pasteboard)",
    ]

    /// nil when the executor's HELLO reports every expected check denied and none allowed; otherwise why
    /// it gets no guest work. Exact, so a HELLO that lists no checks, or leaves one out, fails.
    static func sandboxVerdict(_ hello: String) -> String? {
        if hello.contains("could not apply") { return "its sandbox was not applied" }
        if hello.contains("ALLOWED") { return "its sandbox self-check failed" }
        let missing = sandboxChecks.filter { !hello.contains("\($0) denied") }
        return missing.isEmpty ? nil : "its sandbox self-check did not report: \(missing.joined(separator: "; "))"
    }

    private static let killAllAtExit: Void = { atexit { exec_kill_all() } }()

    /// The executor's standard output and error, line by line into the device's log, escaped and under its
    /// rate limit like everything else there. Ends when the executor does.
    private static func relayOutput(_ fd: Int32, ctxID: UInt32) {
        defer { close(fd) }
        var line = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            for b in buf[0..<n] {
                if b == 0x0A || line.count >= 512 {
                    log("ctx \(ctxID) executor: \(String(decoding: line, as: UTF8.self))")
                    line.removeAll(keepingCapacity: true)
                    if b == 0x0A { continue }
                }
                line.append(b)
            }
        }
        if !line.isEmpty { log("ctx \(ctxID) executor: \(String(decoding: line, as: UTF8.self))") }
    }

    /// <user cache dir>/mvgpu-exec/<uuid>, mode 0700, with symlinks resolved (the sandbox profile needs the
    /// real path).
    private static func makePrivateDir() throws -> String {
        var raw = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_CACHE_DIR, &raw, raw.count) > 0 else { throw ProtocolError("no user cache directory") }
        let base = URL(fileURLWithPath: String(cString: raw)).appendingPathComponent("mvgpu-exec")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dir = base.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var real = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(dir.path, &real) != nil else { throw ProtocolError("resolving \(dir.path) failed") }
        return String(cString: real)
    }

    /// Removes the private directory and releases any remaining blob leases, once the process is gone.
    private func cleanup() {
        reapLock.lock()
        let first = !cleaned
        cleaned = true
        reapLock.unlock()
        if first {
            leaseLock.lock()
            leasedBlobs.removeAll()
            leasedMemory.removeAll()
            leaseLock.unlock()
            try? FileManager.default.removeItem(atPath: privateDir)
        }
    }

    /// Configures the device's GPU memory budget in this executor (reported by MEMORY_INFO and
    /// recommendedMaxWorkingSetSize).
    func configureMemoryBudget(_ maxGpuBytes: UInt64) {
        var w = Writer()
        w.u64(maxGpuBytes)
        _ = send(UInt32(EXEC_MSG_MEM_CONFIG), 0, w.data)
    }

    /// Answers a private GPU memory reservation request from this executor.
    func answerMemory(request: UInt64, lease: BlobLease?) {
        var leaseID: UInt64 = 0
        if let lease {
            leaseID = nextLeaseID
            nextLeaseID += 1
            leaseLock.lock()
            leasedMemory[leaseID] = lease
            leaseLock.unlock()
        }
        var w = Writer()
        w.u32(lease != nil ? 1 : 0)
        w.u32(0)
        w.u64(leaseID)
        if !send(UInt32(EXEC_MSG_MEM_RESULT), request, w.data), leaseID != 0 {
            leaseLock.lock()
            leasedMemory.removeValue(forKey: leaseID)
            leaseLock.unlock()
        }
    }

    /// Configures mtlv per-context limits in this executor (once, before its first mtlv work).
    func configureMtlv(maxObjects: UInt32, maxInFlight: UInt32) {
        guard !mtlvConfigured else { return }
        mtlvConfigured = true
        var w = Writer()
        w.u32(maxObjects)
        w.u32(maxInFlight)
        _ = send(UInt32(EXEC_MSG_MTLV_CONFIG), 0, w.data)
    }

    /// Runs a ring-1 mtlv query; `done` runs on the device queue with the executor's error and reply.
    func runMtlvQuery(_ payload: Data, done: @escaping (Int32, Data) -> Void) {
        if let stopped { return done(-1, Data("executor stopped: \(stopped)".utf8) + Data([0])) }
        let id = nextID
        nextID += 1
        batches[id] = done
        if !send(UInt32(EXEC_MSG_MTLV_QUERY), id, payload), batches.removeValue(forKey: id) != nil {
            done(-1, Data("executor unreachable".utf8) + Data([0]))
        }
    }

    /// Runs a ring-0 mtlv command buffer; `done` runs on the device queue with (seq, slot, err, msg, dispatches).
    func runMtlvCB(_ payload: Data, seq: UInt32, slot: UInt32,
                   done: @escaping (UInt32, UInt32, Int32, String?, UInt32) -> Void) {
        if let stopped { return done(seq, slot, -1, "executor stopped: \(stopped)", 0) }
        let id = nextID
        nextID += 1
        mtlvCBs[id] = (seq, slot, done)
        if !send(UInt32(EXEC_MSG_MTLV_CB), id, payload), mtlvCBs.removeValue(forKey: id) != nil {
            done(seq, slot, -1, "executor unreachable", 0)
        }
    }

    /// Runs a batch; `done` runs on the device queue with the executor's error and reply.
    func runBatch(_ body: Data, done: @escaping (Int32, Data) -> Void) {
        if let stopped { return done(-1, Data("executor stopped: \(stopped)".utf8) + Data([0])) }
        let id = nextID
        nextID += 1
        batches[id] = done
        // A refused send has already failed everything pending, this batch included, unless it is still here.
        if !send(UInt32(EXEC_MSG_BATCH), id, body), batches.removeValue(forKey: id) != nil {
            done(-1, Data("executor unreachable".utf8) + Data([0]))
        }
    }

    /// Waits for callback events; `done` runs on the device queue with their count and records.
    func waitEvents(capacity: UInt32, done: @escaping (UInt32, Data) -> Void) {
        if stopped != nil { return done(0, Data()) }
        let id = nextID
        nextID += 1
        eventWaits[id] = done
        var cap = capacity.littleEndian
        if !send(UInt32(EXEC_MSG_EVENTS_WAIT), id, Data(bytes: &cap, count: 4)), eventWaits.removeValue(forKey: id) != nil { done(0, Data()) }
    }

    /// Answers a blob request: its memory if the asking context created it, else a refusal.
    func answerBlob(request: UInt64, res: UInt32, fd: Int32?, size: Int, lease: BlobLease? = nil) {
        var leaseID: UInt64 = 0
        if fd != nil {
            blobsGiven.insert(res)
            if let lease {
                leaseID = nextLeaseID
                nextLeaseID += 1
                leaseLock.lock()
                leasedBlobs[leaseID] = lease
                leaseLock.unlock()
            }
        }
        var w = Writer()
        w.u32(res)
        w.u32(fd != nil ? 1 : 0)
        w.u64(UInt64(size))
        w.u64(leaseID)
        if !send(UInt32(EXEC_MSG_BLOB), request, w.data, fd: fd ?? -1), leaseID != 0 {
            leaseLock.lock()
            leasedBlobs.removeValue(forKey: leaseID)
            leaseLock.unlock()
        }
    }

    /// The guest freed a blob this executor holds.
    func blobGone(_ res: UInt32) {
        guard blobsGiven.remove(res) != nil else { return }
        var r = res.littleEndian
        _ = send(UInt32(EXEC_MSG_BLOB_GONE), 0, Data(bytes: &r, count: 4))
    }

    /// The context is gone: closing the socket ends the executor (it exits without tearing Metal
    /// objects down, so nothing it held open can trip an assertion on the way out).
    func shutdown() {
        Darwin.shutdown(sock, SHUT_RDWR)
    }

    /// Ends the executor for good: closes the socket, gives it `grace` seconds to exit, then SIGKILL, then
    /// collects it. A compromised executor that ignores the socket does not outlive its context. The
    /// waiting runs off the caller's queue.
    func terminate(grace: TimeInterval = 0.5) {
        shutdown()
        DispatchQueue.global(qos: .utility).async { [self] in
            let end = Date().addingTimeInterval(grace)
            while Date() < end {
                if collect(block: false) != nil { return cleanup() }
                usleep(10_000)
            }
            kill9()
            _ = collect(block: true)
            cleanup()
        }
    }

    /// waitpid under the lock: the exit status once collected (now or earlier), else nil. Blocking only
    /// polls (exec_reap never waits), so a slow exit never holds the lock.
    private func collect(block: Bool) -> Int32? {
        while true {
            reapLock.lock()
            if let s = exitStatus { reapLock.unlock(); return s }
            var status: Int32 = 0
            let r = exec_reap(pid, &status)
            if r == pid {
                exitStatus = status
            } else if r < 0 && errno == ECHILD {
                exitStatus = -1
            }
            let s = exitStatus
            reapLock.unlock()
            if s != nil || !block { return s }
            usleep(5_000)
        }
    }

    private func kill9() {
        reapLock.lock()
        defer { reapLock.unlock() }
        if exitStatus == nil { kill(pid, SIGKILL) }  // not collected yet: pid is still this process
    }

    /// Queues one message for the writer queue (device queue only). Before the sandbox check passes it is
    /// held instead. False if the executor is ended for it: its backlog would pass `maxBacklog`.
    private func send(_ type: UInt32, _ id: UInt64, _ payload: Data, fd: Int32 = -1) -> Bool {
        if held != nil && fd < 0 {
            held!.append((type, id, payload))
            return true
        }
        return write(type, id, payload, fd: fd)
    }

    private func write(_ type: UInt32, _ id: UInt64, _ payload: Data, fd: Int32 = -1) -> Bool {
        let n = payload.count + 24
        backlogLock.lock()
        let over = backlog + n > ExecutorProcess.maxBacklog
        if !over { backlog += n }
        backlogLock.unlock()
        if over {
            refuse("stopped reading (\(ExecutorProcess.maxBacklog >> 20) MiB waiting for it)")
            return false
        }
        let dfd = fd >= 0 ? dup(fd) : -1  // the blob's own descriptor may be closed before the write runs
        writeQueue.async { [weak self] in
            defer { if dfd >= 0 { close(dfd) } }
            guard let self else { return }
            let r = payload.withUnsafeBytes { raw in exec_send(self.sock, type, id, raw.baseAddress, raw.count, dfd) }
            self.backlogLock.lock()
            self.backlog -= n
            self.backlogLock.unlock()
            if r != 0 { self.deviceQueue.async { self.refuse("unreachable") } }
        }
        return true
    }

    /// The sandbox check passed: what was held goes out, in order.
    private func release() {
        guard let msgs = held else { return }
        held = nil
        for (type, id, payload) in msgs where !write(type, id, payload) { return }
    }

    private func readLoop() {
        while true {
            var type: UInt32 = 0
            var id: UInt64 = 0
            var p: UnsafeMutableRawPointer?
            var n = 0
            var fd: Int32 = -1
            let r = exec_recv(sock, &type, &id, &p, &n, &fd)
            if r != 0 {
                let reason = reap()  // here, not on the device queue: it can take a moment
                deviceQueue.async { self.died(reason) }
                return
            }
            if fd >= 0 { close(fd) }  // the executor sends none
            let data = p.map { Data(bytes: $0, count: n) } ?? Data()
            free(p)
            switch Int(type) {
            case Int(EXEC_MSG_REPLY):
                let err: Int32 = data.count >= 4 ? data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) } : -1
                let reply = data.count > 4 ? data.subdata(in: 4..<data.count) : Data()
                deviceQueue.async { self.batches.removeValue(forKey: id)?(err, reply) }
            case Int(EXEC_MSG_EVENTS):
                let count: UInt32 = data.count >= 4 ? data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } : 0
                let records = data.count > 4 ? data.subdata(in: 4..<data.count) : Data()
                deviceQueue.async { self.eventWaits.removeValue(forKey: id)?(count, records) }
            case Int(EXEC_MSG_NEED_BLOB):
                let res: UInt32 = data.count >= 4 ? data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } : 0
                deviceQueue.async { self.owner?.grantBlob(to: self, request: id, res: res) }
            case Int(EXEC_MSG_MTLV_CB_DONE):
                let seq: UInt32 = data.count >= 4 ? UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }) : 0
                let slot: UInt32 = data.count >= 8 ? UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }) : 0
                let err: Int32 = data.count >= 12 ? Int32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: Int32.self) }) : -1
                let dispatches: UInt32 = data.count >= 16 ? UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) }) : 0
                let msg: String? = (err != 0 && data.count > 16) ? String(decoding: data.subdata(in: 16..<data.count), as: UTF8.self) : nil
                deviceQueue.async {
                    if let entry = self.mtlvCBs.removeValue(forKey: id) {
                        entry.done(seq, slot, err, msg, dispatches)
                    }
                }
            case Int(EXEC_MSG_BLOB_FREED):
                leaseLock.lock()
                leasedBlobs.removeValue(forKey: id)
                leaseLock.unlock()
            case Int(EXEC_MSG_MEM_RESERVE):
                let size: UInt64 = data.count >= 8 ? UInt64(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }) : 0
                deviceQueue.async { self.owner?.grantMemory(to: self, request: id, size: size) }
            case Int(EXEC_MSG_MEM_RELEASE):
                leaseLock.lock()
                leasedMemory.removeValue(forKey: id)
                leaseLock.unlock()
            case Int(EXEC_MSG_HELLO):
                let text = String(decoding: data, as: UTF8.self)
                log("ctx \(ctxID) executor \(text)")
                // The sandbox is the executor's own doing; one that does not report every check denied (or
                // reports no sandbox at all) gets no guest work.
                let verdict = ExecutorProcess.sandboxVerdict(text)
                deviceQueue.async {
                    self.hello = text
                    if let verdict { self.refuse(verdict) } else { self.release() }
                }
            default:
                log("ctx \(ctxID) executor: unexpected message \(type)")
            }
        }
    }

    /// Collects the exited executor and says how it ended. It has closed its socket, so it is exiting or
    /// gone; one that keeps running without its connection is killed.
    private func reap() -> String {
        defer { cleanup() }
        for _ in 0..<100 {
            if let s = collect(block: false) { return describe(s) }
            usleep(10_000)
        }
        kill9()
        return "closed its connection; " + describe(collect(block: true) ?? -1)
    }

    private func describe(_ status: Int32) -> String {
        if status < 0 { return "collected elsewhere" }
        let sig = status & 0x7f
        return sig != 0 ? "killed by signal \(sig)" : "exited with status \((status >> 8) & 0xff)"
    }

    /// Stops using this executor: fails its pending work and ends the process.
    private func refuse(_ reason: String) {
        guard stopped == nil else { return }
        log("ctx \(ctxID) executor (pid \(pid)) refused: \(reason)")
        died(reason)
        terminate(grace: 0)
    }

    /// The executor ended (a Metal assertion, a crash, or the context closed): fail its pending
    /// work so the guest sees errors instead of hanging. Nothing else is affected.
    private func died(_ reason: String) {
        stopped = reason
        held = nil
        log("ctx \(ctxID) executor (pid \(pid)) \(reason)")
        let pending = batches
        batches.removeAll()
        for (_, done) in pending { done(-1, Data("executor stopped: \(reason)".utf8) + Data([0])) }
        let cbs = mtlvCBs
        mtlvCBs.removeAll()
        for (_, entry) in cbs { entry.done(entry.seq, entry.slot, -1, "executor stopped: \(reason)", 0) }
        let waits = eventWaits
        eventWaits.removeAll()
        for (_, done) in waits { done(0, Data()) }
    }
}
