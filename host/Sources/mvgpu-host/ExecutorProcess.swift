import Darwin
import ExecIPC
import Foundation

/// One guest context's Metal executor, running as its own sandboxed process (mvgpu-exec, design.md
/// 7.2). Batches and event waits go to it over a socket; replies, events and blob requests come
/// back on a reader thread and are handled on the device queue, which owns everything here except
/// `sock` (writes are serialized by `sendLock`).
final class ExecutorProcess {
    let ctxID: UInt32
    let pid: pid_t
    private let sock: Int32
    private let sendLock = NSLock()
    private let deviceQueue: DispatchQueue
    private weak var owner: MetalExecutor?

    // Device queue only.
    private var nextID: UInt64 = 1
    private var batches: [UInt64: (Int32, Data) -> Void] = [:]
    private var eventWaits: [UInt64: (UInt32, Data) -> Void] = [:]
    private(set) var blobsGiven = Set<UInt32>()
    private(set) var stopped: String?

    init(path: String, ctxID: UInt32, deviceQueue: DispatchQueue, owner: MetalExecutor) throws {
        var s: Int32 = -1
        let pid = exec_spawn(path, &s)
        guard pid > 0 else { throw ProtocolError("starting \(path) failed: errno \(-pid)") }
        self.ctxID = ctxID
        self.pid = pid
        self.sock = s
        self.deviceQueue = deviceQueue
        self.owner = owner
        let reader = Thread { [weak self] in self?.readLoop() }
        reader.name = "mvgpu-exec reader \(ctxID)"
        reader.start()
    }

    deinit { close(sock) }

    /// Runs a batch; `done` runs on the device queue with the executor's error and reply.
    func runBatch(_ body: Data, done: @escaping (Int32, Data) -> Void) {
        if let stopped { return done(-1, Data("executor stopped: \(stopped)".utf8) + Data([0])) }
        let id = nextID
        nextID += 1
        batches[id] = done
        if !send(UInt32(EXEC_MSG_BATCH), id, body) { batches[id] = nil; done(-1, Data("executor unreachable".utf8) + Data([0])) }
    }

    /// Waits for callback events; `done` runs on the device queue with their count and records.
    func waitEvents(capacity: UInt32, done: @escaping (UInt32, Data) -> Void) {
        if stopped != nil { return done(0, Data()) }
        let id = nextID
        nextID += 1
        eventWaits[id] = done
        var cap = capacity.littleEndian
        if !send(UInt32(EXEC_MSG_EVENTS_WAIT), id, Data(bytes: &cap, count: 4)) { eventWaits[id] = nil; done(0, Data()) }
    }

    /// Answers a blob request: its memory if the asking context created it, else a refusal.
    func answerBlob(request: UInt64, res: UInt32, fd: Int32?, size: Int) {
        var w = Writer()
        w.u32(res)
        w.u32(fd != nil ? 1 : 0)
        w.u64(UInt64(size))
        if fd != nil { blobsGiven.insert(res) }
        _ = send(UInt32(EXEC_MSG_BLOB), request, w.data, fd: fd ?? -1)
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

    private func send(_ type: UInt32, _ id: UInt64, _ payload: Data, fd: Int32 = -1) -> Bool {
        sendLock.lock()
        defer { sendLock.unlock() }
        return payload.withUnsafeBytes { raw in exec_send(sock, type, id, raw.baseAddress, raw.count, fd) } == 0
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
            case Int(EXEC_MSG_HELLO):
                log("ctx \(ctxID) executor \(String(decoding: data, as: UTF8.self))")
            default:
                log("ctx \(ctxID) executor: unexpected message \(type)")
            }
        }
    }

    /// Collects the exited executor and says how it ended.
    private func reap() -> String {
        var status: Int32 = 0
        for _ in 0..<100 {  // it has closed its socket; it is exiting or gone
            if waitpid(pid, &status, WNOHANG) == pid {
                let sig = status & 0x7f
                return sig != 0 ? "killed by signal \(sig)" : "exited with status \((status >> 8) & 0xff)"
            }
            usleep(10_000)
        }
        return "closed its connection"
    }

    /// The executor ended (a Metal assertion, a crash, or the context closed): fail its pending
    /// work so the guest sees errors instead of hanging. Nothing else is affected.
    private func died(_ reason: String) {
        stopped = reason
        log("ctx \(ctxID) executor (pid \(pid)) \(reason)")
        let pending = batches
        batches.removeAll()
        for (_, done) in pending { done(-1, Data("executor stopped: \(reason)".utf8) + Data([0])) }
        let waits = eventWaits
        eventWaits.removeAll()
        for (_, done) in waits { done(0, Data()) }
    }
}
