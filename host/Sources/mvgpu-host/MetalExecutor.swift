import ExecIPC
import Foundation
import Metal
import MsgExec

/// Host side of the POC Metal context protocol v2 (see poc/mtlv/mtlv_proto.h).
/// All state is touched on the device queue; shader compilation runs on each context's own `compileQueue` and hops
/// back. THROWAWAY POC.
/// Whether [off, off + len) lies inside a buffer of `size` bytes, without the addition that could
/// overflow (Swift traps on overflow, which would end the device's process).
@inline(__always) func fits(_ off: UInt64, _ len: UInt64, in size: Int) -> Bool {
    let s = UInt64(size)
    return off <= s && len <= s - off
}

final class MetalExecutor {
    final class Resource {
        let id: UInt32
        let ptr: UnsafeMutableRawPointer
        let size: Int
        let buffer: MTLBuffer
        /// The context that created it: only that context's executor may have it.
        let owner: UInt32
        /// The owning context's generation: Linux reuses context and resource ids after a reset, so ownership
        /// is the id and the generation together.
        let ownerGen: UInt64
        /// Its shared memory, for handing to that executor (closed when the buffer goes).
        let fd: Int32
        /// Offset of the live guest mapping (exactly `size` bytes), if any. While this is set the
        /// pages must not be freed: the guest can still reach them.
        var mappedOffset: UInt64?
        var mapInFlight = false
        var unmapInFlight = false
        /// Run once the in-flight map or unmap completes.
        var transitionWaiters: [() -> Void] = []

        init(id: UInt32, ptr: UnsafeMutableRawPointer, size: Int, buffer: MTLBuffer, owner: UInt32, ownerGen: UInt64, fd: Int32) {
            self.id = id
            self.ptr = ptr
            self.size = size
            self.buffer = buffer
            self.owner = owner
            self.ownerGen = ownerGen
            self.fd = fd
        }
    }

    final class Context {
        let id: UInt32
        let name: String
        var libraries: [UInt32: MTLLibrary] = [:]
        var pipelines: [UInt32: MTLComputePipelineState] = [:]
        var events: [UInt32: MTLSharedEvent] = [:]
        var replyRes: UInt32 = 0
        var statusRes: UInt32 = 0
        /// metal-cpp message executor and the serial queue its batches run on (a batch can block,
        /// e.g. waitUntilCompleted, so it stays off the device queue).
        var msg: UnsafeMutableRawPointer?
        lazy var msgQueue = DispatchQueue(label: "mvgpu.msg.\(id)", qos: .userInteractive)
        /// The context's executor process (metal-cpp contexts, unless MVGPU_EXEC=inprocess).
        var exec: ExecutorProcess?
        /// What the in-process executor's blob lookups resolve against: this context's blobs only.
        var blobScope: BlobScope?
        /// The guest path this context uses, latched on its first path-specific op.
        var path: Path?
        /// This context's own command queue: one context's waiting command buffers never hold up another's.
        var queue: MTLCommandQueue?
        /// Command buffers committed and not yet completed (device queue only).
        var inFlight = 0
        /// The events each in-flight command buffer waits on, by submission number (device queue only). They
        /// outlive an OBJECT_FREE of the event, so destroy can still release the wait.
        var waits: [UInt64: [MTLSharedEvent]] = [:]
        var submissions: UInt64 = 0
        /// This context's own compile queue: one context's slow (or deliberately huge) compile never
        /// holds up another's.
        lazy var compileQueue = DispatchQueue(label: "mvgpu.compile.\(id)", qos: .userInitiated)
        /// Compiles started and not yet answered (device queue only).
        var pendingCompiles = 0
        /// Libraries, pipelines and events held, plus compiles in flight: against the per-context cap.
        var objectCount: Int { libraries.count + pipelines.count + events.count + pendingCompiles }

        /// Unique for this device's lifetime: a context recreated with the same id gets a new one.
        let gen: UInt64

        init(id: UInt32, name: String, gen: UInt64) {
            self.id = id
            self.name = name
            self.gen = gen
        }
    }

    struct Stats {
        var submits = 0
        var dispatches = 0
        var queries = 0
        var commandBytes = 0
        var resourcesCreated = 0
        var bytesAllocated = 0
        var hostEncodeNS: UInt64 = 0
    }

    /// The two guest paths. mtlv replays command buffers and compiles guest MSL in this process, in one GPU
    /// address space; metal-cpp runs each context in its own executor process.
    enum Path: CustomStringConvertible {
        case mtlv, metalCpp
        var description: String { self == .mtlv ? "mtlv" : "metal-cpp" }
    }

    /// Whether more than one context may use the mtlv path at once (--allow-shared-mtlv). Off by default: a
    /// shader can forge a GPU pointer into any buffer of this process, so mtlv tenants are not isolated.
    let allowSharedMtlv: Bool
    let limits: Limits
    /// Blob bytes and count, against limits.maxBlobBytes and limits.maxBlobs: held until each blob's buffer
    /// is freed, not just until the guest unrefs it.
    let budget = BlobBudget()
    var blobBytes: UInt64 { budget.bytes }
    /// The context holding the mtlv path while sharing is off.
    private var mtlvOwner: UInt32?

    let device: MTLDevice
    let queue: MTLCommandQueue
    let pageSize = Int(getpagesize())
    private(set) var resources: [UInt32: Resource] = [:]
    private(set) var contexts: [UInt32: Context] = [:]
    private var lastGen: UInt64 = 0
    var stats = Stats()

    init(limits: Limits? = nil, allowSharedMtlv: Bool = false) throws {
        self.allowSharedMtlv = allowSharedMtlv
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(maxCommandBufferCount: 256)
        else { throw ProtocolError("no Metal device") }
        self.device = device
        self.queue = queue
        self.limits = limits ?? Limits.defaults(for: device)
        if MetalExecutor.executorsInProcess {
            log("WARNING: MVGPU_EXEC=inprocess: metal-cpp contexts run in this process, not isolated from each other "
                + "or from the device; for debugging only, never with untrusted guests")
        }
    }

    // MARK: caps

    func capsData(shmSize: UInt64) -> Data {
        var w = Writer()
        w.u32(MV.magic)
        w.u32(MV.capsetVersion)
        w.u64(shmSize)
        w.u32(UInt32(pageSize))
        w.u32(MV.maxBuffers)
        var name = Data(device.name.utf8.prefix(127))
        name.append(Data(count: 128 - name.count))
        w.append(name)
        w.u64(UInt64(device.maxBufferLength))
        w.u64(device.recommendedMaxWorkingSetSize)
        w.u64(UInt64(device.maxThreadgroupMemoryLength))
        w.u32(device.hasUnifiedMemory ? 1 : 0)
        w.u32(UInt32(device.location.rawValue))
        // Probe past the families this was written against (an M6 is Apple11; llama.cpp tunes
        // kernels per family). supportsFamily answers false for values the device doesn't have.
        let candidates = Array(1001...1020) + [2001, 2002, 3001, 3002, 3003] + Array(5001...5010)
        let families = candidates.filter { raw in
            guard let f = MTLGPUFamily(rawValue: raw) else { return false }
            return device.supportsFamily(f)
        }
        w.u32(UInt32(families.count))
        for i in 0..<32 { w.u32(i < families.count ? UInt32(bitPattern: Int32(families[i])) : 0) }
        w.u32(0) // pad to sizeof(mtlv_caps) == 320
        return w.data
    }

    // MARK: resources

    func createResource(id: UInt32, size: Int, owner: UInt32) throws {
        guard resources[id] == nil else { throw ProtocolError("resource \(id) exists") }
        guard contexts[owner] != nil else { throw ProtocolError("blob \(id) for context \(owner), which does not exist") }
        guard size > 0, size % pageSize == 0 else { throw ProtocolError("size \(size) not a multiple of \(pageSize)") }
        if let refused = budget.reserve(UInt64(size), within: limits) { throw ProtocolError(refused) }
        let budget = self.budget
        // Shared memory rather than anonymous: the owning context's executor process maps the same
        // pages (handed over by descriptor) while this process maps them into the guest window.
        let fd = exec_shm_create(size)
        guard fd >= 0 else {
            budget.release(UInt64(size))
            throw ProtocolError("shared memory of \(size) bytes failed: errno \(errno)")
        }
        let p = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        guard let p, p != MAP_FAILED else {
            close(fd)
            budget.release(UInt64(size))
            throw ProtocolError("mmap \(size) failed: errno \(errno)")
        }
        guard let buffer = device.makeBuffer(
            bytesNoCopy: p, length: size, options: .storageModeShared,
            deallocator: { ptr, len in
                munmap(ptr, len)
                close(fd)
                budget.release(UInt64(len))
            })
        else {
            munmap(p, size)
            close(fd)
            budget.release(UInt64(size))
            throw ProtocolError("makeBuffer(bytesNoCopy:) failed for \(size) bytes")
        }
        // The owner is live (checked above), so the blob takes its current generation: ids Linux reuses
        // after a guest reboot don't match.
        resources[id] = Resource(id: id, ptr: p, size: size, buffer: buffer, owner: owner, ownerGen: contexts[owner]?.gen ?? 0, fd: fd)
        stats.resourcesCreated += 1
        stats.bytesAllocated += size
    }

    func resource(_ id: UInt32) -> Resource? { resources[id] }

    /// Queue that owns `resources`, for lookups from the metal-cpp executor's queue.
    private var lookupQueue: DispatchQueue?

    /// One guest wait for metal-cpp callback events (ring 0): where to write them, and the fence.
    private final class EventWait {
        let ctx: Context
        let msg: UnsafeMutableRawPointer
        let blob: Resource
        let seq: UInt32
        let deviceQueue: DispatchQueue
        let done: () -> Void
        init(ctx: Context, msg: UnsafeMutableRawPointer, blob: Resource, seq: UInt32, deviceQueue: DispatchQueue, done: @escaping () -> Void) {
            self.ctx = ctx
            self.msg = msg
            self.blob = blob
            self.seq = seq
            self.deviceQueue = deviceQueue
            self.done = done
        }
    }

    /// Called (from any thread) once events are pending: take them on the context's queue, where
    /// the handle table lives, then complete the guest's fence.
    private static let eventsReady: msgexec_ready_fn = { user in
        guard let user else { return }
        let w = Unmanaged<EventWait>.fromOpaque(user).takeRetainedValue()
        w.ctx.msgQueue.async {
            var len = 0
            let header = 16
            let n = msgexec_events_take(w.msg, (w.blob.ptr + header).assumingMemoryBound(to: UInt8.self), w.blob.size - header, &len)
            w.blob.ptr.storeBytes(of: UInt32(0), toByteOffset: 0, as: UInt32.self)
            w.blob.ptr.storeBytes(of: n.littleEndian, toByteOffset: 4, as: UInt32.self)
            w.blob.ptr.storeBytes(of: UInt32(len).littleEndian, toByteOffset: 8, as: UInt32.self)
            w.blob.ptr.storeBytes(of: w.seq.littleEndian, toByteOffset: 0, as: UInt32.self)  // last: marks it complete
            w.deviceQueue.async { w.done() }
        }
    }

    /// A metal-cpp batch waiting for its reply: where to write it and the fence to complete.
    private final class BatchJob {
        let exec: MetalExecutor
        let ctx: Context
        let seq: UInt32
        let replyRes: UInt32
        let deviceQueue: DispatchQueue
        let done: () -> Void
        init(exec: MetalExecutor, ctx: Context, seq: UInt32, replyRes: UInt32, deviceQueue: DispatchQueue, done: @escaping () -> Void) {
            self.exec = exec
            self.ctx = ctx
            self.seq = seq
            self.replyRes = replyRes
            self.deviceQueue = deviceQueue
            self.done = done
        }
    }

    /// The executor finished a batch (possibly after a blocking wait): write the reply, complete the fence.
    private static let batchDone: msgexec_done_fn = { user, err, reply, len in
        guard let user else { return }
        let job = Unmanaged<BatchJob>.fromOpaque(user).takeRetainedValue()
        let data = reply.map { Data(bytes: $0, count: len) } ?? Data()
        if err != 0 { log("ctx \(job.ctx.id) metal-cpp: \(String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self))") }
        job.deviceQueue.async {
            job.exec.writeReply(job.ctx, res: job.replyRes, seq: job.seq, err: err, data: data)
            job.done()
        }
    }

    /// A context's view of the blobs, for the in-process executor's lookups.
    final class BlobScope {
        unowned let exec: MetalExecutor
        let ctxID: UInt32
        let ctxGen: UInt64
        init(exec: MetalExecutor, ctxID: UInt32, ctxGen: UInt64) {
            self.exec = exec
            self.ctxID = ctxID
            self.ctxGen = ctxGen
        }
    }

    /// The MTLBuffer over a guest blob, unretained (the executor retains it when it binds a handle),
    /// if the asking context created it: a guest names blobs by number, and may only use its own.
    private static let blobLookup: msgexec_blob_fn = { user, res in
        guard let user else { return nil }
        let scope = Unmanaged<BlobScope>.fromOpaque(user).takeUnretainedValue()
        let exec = scope.exec
        var buffer: MTLBuffer?
        exec.lookupQueue?.sync {
            if let r = exec.resources[res], r.owner == scope.ctxID, r.ownerGen == scope.ctxGen { buffer = r.buffer }
        }
        guard let buffer else { return nil }
        return Unmanaged.passUnretained(buffer as AnyObject).toOpaque()
    }

    /// Removes the resource from the lookup table so no new command can reference it. The caller
    /// owns the returned object and decides when its memory may be released.
    func removeResource(_ id: UInt32) -> Resource? {
        guard let res = resources.removeValue(forKey: id) else { return nil }
        contexts[res.owner]?.exec?.blobGone(id)
        return res
    }

    /// A blob owned by `ctx`, or nil: a guest names blobs by number, and may only use its own.
    func ownedResource(_ id: UInt32, by ctx: Context) -> Resource? {
        guard let res = resources[id], res.owner == ctx.id, res.ownerGen == ctx.gen else { return nil }
        return res
    }

    /// The events blob's capacity as the executor takes it (a UInt32): the blob minus its 16-byte header,
    /// clamped so a blob over 4 GiB cannot trap the device's process.
    static func eventsCapacity(blobSize: Int) -> UInt32 { UInt32(clamping: max(0, blobSize - 16)) }

    /// Threadgroup memory indices a compute encoder accepts (Metal's feature-set tables: 31 entries).
    /// Release Metal writes at an index-scaled offset without checking it, so the device checks.
    static let maxThreadgroupMemoryIndex = 31
    /// MTLFunctionConstantValues asserts on an index of 65,536 or more, in release builds too.
    static let maxFunctionConstantIndex: UInt32 = 65_536

    /// A preprocessor macro a guest may define: Metal passes each one to the compiler front end, which splits
    /// a value on whitespace into further arguments (`-include <file>`), so names are identifiers and values
    /// are short, printable and free of spaces, quotes and backslashes.
    static func macroIsSafe(_ name: String, _ value: String) -> Bool {
        let n = Array(name.utf8), v = Array(value.utf8)
        guard (1...256).contains(n.count), v.count <= 256 else { return false }
        func ident(_ c: UInt8, first: Bool) -> Bool {
            (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || (!first && c >= 0x30 && c <= 0x39)
        }
        guard n.enumerated().allSatisfy({ ident($0.element, first: $0.offset == 0) }) else { return false }
        return v.allSatisfy { $0 > 0x20 && $0 < 0x7F && $0 != 0x22 && $0 != 0x27 && $0 != 0x5C }
    }

    /// Where metal-cpp contexts run: in their own sandboxed process unless MVGPU_EXEC=inprocess.
    static let executorsInProcess = ProcessInfo.processInfo.environment["MVGPU_EXEC"] == "inprocess"
    private static let defaultExecutorPath: String = {
        let dir = Bundle.main.executableURL?.deletingLastPathComponent() ?? URL(fileURLWithPath: ".")
        return dir.appendingPathComponent("mvgpu-exec").path
    }()
    /// Tests point this at the mvgpu-exec they built (their own executable is xctest).
    static var executorPathOverride: String?
    private static var executorPath: String { executorPathOverride ?? defaultExecutorPath }
    /// The executor binary mvgpu-host would start (checked against the shares at start-up).
    static var resolvedExecutorPath: String { executorPath }

    /// The context's executor process, started on first use.
    func executorProcess(_ ctx: Context, deviceQueue: DispatchQueue) -> ExecutorProcess? {
        if let ex = ctx.exec { return ex }
        let running = contexts.values.filter { $0.exec != nil }.count
        guard running < limits.maxExecutors else {
            log("ctx \(ctx.id): executor limit (\(limits.maxExecutors)) reached")
            return nil
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            let ex = try ExecutorProcess(path: MetalExecutor.executorPath, ctxID: ctx.id, deviceQueue: deviceQueue, owner: self)
            ctx.exec = ex
            log(String(format: "ctx %u executor started (pid %d) in %.1f ms", ctx.id, ex.pid,
                       Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6))
            return ex
        } catch {
            log("ctx \(ctx.id) executor: \(error)")
            return nil
        }
    }

    /// An executor asks for a blob: granted only if its own context created it.
    func grantBlob(to ex: ExecutorProcess, request: UInt64, res: UInt32) {
        if let ctx = contexts[ex.ctxID], ctx.exec === ex, let r = resources[res], r.owner == ctx.id, r.ownerGen == ctx.gen {
            ex.answerBlob(request: request, res: res, fd: r.fd, size: r.size)
        } else {
            log("ctx \(ex.ctxID) executor asked for blob \(res), which it does not own: refused")
            ex.answerBlob(request: request, res: res, fd: nil, size: 0)
        }
    }

    /// Removes every resource (device reset); same ownership rule as removeResource.
    func takeAllResources() -> [Resource] {
        let all = Array(resources.values)
        resources.removeAll()
        return all
    }

    // MARK: contexts

    func createContext(id: UInt32, capset: UInt32, name: String) throws {
        guard capset == MV.capsetID else { throw ProtocolError("unsupported capset \(capset)") }
        if contexts[id] != nil {
            destroyContext(id)  // a reused live id: end the old context first
        } else if contexts.count >= limits.maxContexts {
            throw ProtocolError("context limit (\(limits.maxContexts)) reached")
        }
        lastGen += 1
        let ctx = Context(id: id, name: name, gen: lastGen)
        // Room for the cap plus a few: makeCommandBuffer blocks when the queue is full, which would stall
        // the device queue; the cap is checked first, so it never fills.
        ctx.queue = device.makeCommandQueue(maxCommandBufferCount: limits.maxInFlightPerContext + 8)
        contexts[id] = ctx
    }

    func context(_ id: UInt32) -> Context? { contexts[id] }

    /// Latches `ctx` to path `p` on its first path-specific op; refuses a context that already uses the other
    /// path, and a second mtlv context while another holds it (unless sharing is allowed).
    func claim(_ ctx: Context, _ p: Path) throws {
        if let have = ctx.path {
            guard have == p else { throw ProtocolError("context \(ctx.id) uses the \(have) path, not \(p)") }
            return
        }
        if p == .mtlv && !allowSharedMtlv {
            if let owner = mtlvOwner, owner != ctx.id, contexts[owner] != nil {
                throw ProtocolError("another context already uses the mtlv path (one mtlv tenant per device; --allow-shared-mtlv shares it)")
            }
            mtlvOwner = ctx.id
        }
        ctx.path = p
    }

    func destroyContext(_ id: UInt32) {
        if mtlvOwner == id { mtlvOwner = nil }
        guard let ctx = contexts.removeValue(forKey: id) else { return }
        ctx.exec?.terminate()
        // Release whatever its command buffers wait on, so they drain instead of staying on the GPU: the
        // events it holds, and any its in-flight command buffers wait on that the guest already freed.
        for ev in ctx.events.values { ev.signaledValue = .max }
        for evs in ctx.waits.values { for ev in evs { ev.signaledValue = .max } }
        guard let m = ctx.msg else { return }
        // A guest event wait still registered will never be answered; the device drops its fence.
        if let user = msgexec_events_cancel(m) { Unmanaged<EventWait>.fromOpaque(user).release() }
        ctx.msg = nil
        ctx.msgQueue.async { msgexec_free(m) }  // after anything still queued for it
    }

    /// The device is stopping (VM stop, process exit): every context ends, and every executor is killed now
    /// rather than after a grace period, since the process may exit next.
    func deviceStopped() {
        reset()
        ExecutorProcess.killAll()
    }

    /// Drops contexts. Resources are taken separately (takeAllResources) so the device can keep
    /// any still-mapped memory alive until it is unmapped.
    func reset() {
        mtlvOwner = nil
        for id in Array(contexts.keys) { destroyContext(id) }  // executors, event waits and MsgExec contexts end too
    }

    // MARK: replies and status

    private func writeReply(_ ctx: Context, res resID: UInt32? = nil, seq: UInt32, err: Int32, data: Data) {
        guard contexts[ctx.id] === ctx else { return }  // the context ended; its work's answers go nowhere
        guard let res = ownedResource(resID ?? ctx.replyRes, by: ctx), res.size >= 16 else { return }
        let n = min(data.count, res.size - 16)
        let p = res.ptr
        p.storeBytes(of: err.littleEndian, toByteOffset: 4, as: Int32.self)
        p.storeBytes(of: UInt32(n).littleEndian, toByteOffset: 8, as: UInt32.self)
        if n > 0 { data.withUnsafeBytes { (p + 16).copyMemory(from: $0.baseAddress!, byteCount: n) } }
        p.storeBytes(of: seq.littleEndian, toByteOffset: 0, as: UInt32.self)
    }

    private func writeStatus(_ ctx: Context, seq: UInt32, slot: UInt32, failure: String?) {
        guard contexts[ctx.id] === ctx else { return }
        guard let res = ownedResource(ctx.statusRes, by: ctx) else { return }
        let off = Int(slot % MV.statusSlots) * MV.statusSlotSize
        guard off + MV.statusSlotSize <= res.size else { return }
        let p = res.ptr + off
        p.storeBytes(of: Int32(failure == nil ? 0 : -1).littleEndian, toByteOffset: 4, as: Int32.self)
        let msg = Array((failure ?? "").utf8.prefix(55)) + [0]
        msg.withUnsafeBytes { (p + 8).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        p.storeBytes(of: seq.littleEndian, toByteOffset: 0, as: UInt32.self)
    }

    // MARK: ring 1 queries

    /// The context's metal-cpp executor, made on first use (a batch or an event wait).
    private func messageExecutor(_ ctx: Context, deviceQueue: DispatchQueue) -> UnsafeMutableRawPointer {
        if let m = ctx.msg { return m }
        lookupQueue = deviceQueue
        let scope = BlobScope(exec: self, ctxID: ctx.id, ctxGen: ctx.gen)
        ctx.blobScope = scope  // kept as long as the context, which frees its MsgExec first
        let m = msgexec_new(MetalExecutor.blobLookup, Unmanaged.passUnretained(scope).toOpaque(), ctx.msgQueue)!
        ctx.msg = m
        return m
    }

    /// Handles one query record. `done` runs on `deviceQueue` after the reply is written.
    func query(_ ctx: Context, payload: Data, deviceQueue: DispatchQueue, done: @escaping () -> Void) {
        stats.queries += 1
        var r = Reader(payload)
        var seq: UInt32 = 0
        func reply(_ err: Int32, _ data: Data = Data()) {
            writeReply(ctx, seq: seq, err: err, data: data)
            done()
        }
        func fail(_ msg: String) {
            log("ctx \(ctx.id) query failed: \(msg)")
            reply(-1, Data(msg.utf8) + Data([0]))
        }
        do {
            let op = try r.u32()
            _ = try r.u32()
            seq = try r.u32()
            switch op {
            case MV.opMsgBatch:
                try claim(ctx, .metalCpp)
                // Each guest thread names its own reply blob, so threads waiting at once do not
                // overwrite each other's replies (0: the context's default).
                let replyRes = try r.u32()
                let body = Data(payload.suffix(from: payload.startIndex + r.offset))
                guard !body.isEmpty else { return fail("empty batch") }
                let res = replyRes == 0 ? ctx.replyRes : replyRes
                guard ownedResource(res, by: ctx) != nil else { return fail("reply blob \(res) is not this context's") }
                if !MetalExecutor.executorsInProcess {
                    guard let ex = executorProcess(ctx, deviceQueue: deviceQueue) else { return fail("no executor process") }
                    ex.runBatch(body) { err, data in
                        if err != 0 { log("ctx \(ctx.id) metal-cpp: \(String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self))") }
                        self.writeReply(ctx, res: res, seq: seq, err: err, data: data)
                        done()
                    }
                    return
                }
                let m = messageExecutor(ctx, deviceQueue: deviceQueue)
                let job = BatchJob(exec: self, ctx: ctx, seq: seq, replyRes: res, deviceQueue: deviceQueue, done: done)
                ctx.msgQueue.async {
                    body.withUnsafeBytes { raw in
                        msgexec_run(m, raw.bindMemory(to: UInt8.self).baseAddress!, raw.count, MetalExecutor.batchDone,
                                    Unmanaged.passRetained(job).toOpaque())
                    }
                }

            case MV.opMsgEvents:
                try claim(ctx, .metalCpp)
                // Ring 0: completes only through `done`, never through the ring-1 reply blob. On a
                // bad request the fence completes with the blob untouched, which the guest sees.
                let res = try r.u32()
                guard let blob = ownedResource(res, by: ctx), blob.size > 4096 else {
                    log("ctx \(ctx.id) metal-cpp events: bad blob \(res)")
                    return done()
                }
                if !MetalExecutor.executorsInProcess {
                    guard let ex = executorProcess(ctx, deviceQueue: deviceQueue) else { return done() }
                    ex.waitEvents(capacity: MetalExecutor.eventsCapacity(blobSize: blob.size)) { count, records in
                        let n = min(records.count, blob.size - 16)
                        if n > 0 { records.withUnsafeBytes { (blob.ptr + 16).copyMemory(from: $0.baseAddress!, byteCount: n) } }
                        blob.ptr.storeBytes(of: count.littleEndian, toByteOffset: 4, as: UInt32.self)
                        blob.ptr.storeBytes(of: UInt32(n).littleEndian, toByteOffset: 8, as: UInt32.self)
                        blob.ptr.storeBytes(of: seq.littleEndian, toByteOffset: 0, as: UInt32.self)
                        done()
                    }
                    return
                }
                let m = messageExecutor(ctx, deviceQueue: deviceQueue)
                let w = EventWait(ctx: ctx, msg: m, blob: blob, seq: seq, deviceQueue: deviceQueue, done: done)
                let user = Unmanaged.passRetained(w).toOpaque()
                if msgexec_events_wait(m, MetalExecutor.eventsReady, user) != 0 {
                    Unmanaged<EventWait>.fromOpaque(user).release()
                    log("ctx \(ctx.id) metal-cpp events: a wait is already pending")
                    return done()
                }

            case MV.opSetup:
                let replyRes = try r.u32()
                let statusRes = try r.u32()
                // The host writes into these blobs: they must be the context's own.
                guard ownedResource(replyRes, by: ctx) != nil, ownedResource(statusRes, by: ctx) != nil else {
                    log("ctx \(ctx.id) setup: reply blob \(replyRes) or status blob \(statusRes) is not this context's")
                    return done()
                }
                ctx.replyRes = replyRes
                ctx.statusRes = statusRes
                reply(0)

            case MV.opLibraryNew:
                try claim(ctx, .mtlv)
                let libID = try r.u32()
                let lang = try r.u32()
                let nMacros = try r.u32()
                var macros: [String: NSObject] = [:]
                for _ in 0..<nMacros {
                    let k = try r.str()
                    let v = try r.str()
                    guard MetalExecutor.macroIsSafe(k, v) else { return fail("preprocessor macro refused (identifier names; values without spaces, quotes or control characters)") }
                    macros[k] = v as NSString
                }
                let src = try r.str()
                guard ctx.objectCount < limits.maxObjectsPerContext else { return fail("object limit (\(limits.maxObjectsPerContext)) reached") }
                let device = self.device
                ctx.pendingCompiles += 1
                ctx.compileQueue.async {
                    let opts = MTLCompileOptions()
                    opts.preprocessorMacros = macros
                    if lang != 0, let lv = MTLLanguageVersion(rawValue: UInt(lang)) { opts.languageVersion = lv }
                    let result: Result<MTLLibrary, Error> = Result { try device.makeLibrary(source: src, options: opts) }
                    deviceQueue.async {
                        ctx.pendingCompiles -= 1
                        switch result {
                        case .success(let lib):
                            ctx.libraries[libID] = lib
                            reply(0)
                        case .failure(let e):
                            fail("library \(libID): \(MetalExecutor.guestSafeDiagnostics("\(e)"))")
                        }
                    }
                }

            case MV.opLibraryNames:
                try claim(ctx, .mtlv)
                let libID = try r.u32()
                guard let lib = ctx.libraries[libID] else { return fail("no library \(libID)") }
                var d = Data()
                for n in lib.functionNames {
                    d.append(Data(n.utf8))
                    d.append(0)
                }
                reply(0, d)

            case MV.opPipelineNew:
                try claim(ctx, .mtlv)
                let pipeID = try r.u32()
                let libID = try r.u32()
                let nConsts = try r.u32()
                let name = try r.str()
                var consts: [(UInt32, UInt32, UInt32)] = []
                for _ in 0..<nConsts { consts.append((try r.u32(), try r.u32(), try r.u32())) }
                guard let lib = ctx.libraries[libID] else { return fail("no library \(libID)") }
                guard ctx.objectCount < limits.maxObjectsPerContext else { return fail("object limit (\(limits.maxObjectsPerContext)) reached") }
                let device = self.device
                ctx.pendingCompiles += 1
                ctx.compileQueue.async {
                    let result: Result<MTLComputePipelineState, Error> = Result {
                        let fn: MTLFunction
                        if consts.isEmpty {
                            guard let f = lib.makeFunction(name: name) else { throw ProtocolError("no function \(name)") }
                            fn = f
                        } else {
                            let cv = MTLFunctionConstantValues()
                            for (idx, type, value) in consts {
                                // Metal asserts (in release builds too, ending this process) at 65,536.
                                guard idx < MetalExecutor.maxFunctionConstantIndex else {
                                    throw ProtocolError("function constant index \(idx) out of range")
                                }
                                switch type {
                                case MV.constShort:
                                    var v = Int16(truncatingIfNeeded: Int32(bitPattern: value))
                                    cv.setConstantValue(&v, type: .short, index: Int(idx))
                                case MV.constInt:
                                    var v = Int32(bitPattern: value)
                                    cv.setConstantValue(&v, type: .int, index: Int(idx))
                                case MV.constBool:
                                    var v: Bool = value != 0
                                    cv.setConstantValue(&v, type: .bool, index: Int(idx))
                                default:
                                    throw ProtocolError("function constant type \(type) unknown")
                                }
                            }
                            fn = try lib.makeFunction(name: name, constantValues: cv)
                        }
                        return try device.makeComputePipelineState(function: fn)
                    }
                    deviceQueue.async {
                        ctx.pendingCompiles -= 1
                        switch result {
                        case .success(let ps):
                            ctx.pipelines[pipeID] = ps
                            var w = Writer()
                            w.u32(UInt32(ps.maxTotalThreadsPerThreadgroup))
                            w.u32(UInt32(ps.threadExecutionWidth))
                            w.u32(UInt32(ps.staticThreadgroupMemoryLength))
                            w.u32(0)
                            reply(0, w.data)
                        case .failure(let e):
                            fail("pipeline \(name): \(MetalExecutor.guestSafeDiagnostics("\(e)"))")
                        }
                    }
                }

            case MV.opEventNew:
                try claim(ctx, .mtlv)
                let evID = try r.u32()
                guard ctx.objectCount < limits.maxObjectsPerContext else { return fail("object limit (\(limits.maxObjectsPerContext)) reached") }
                guard let ev = device.makeSharedEvent() else { return fail("makeSharedEvent failed") }
                ctx.events[evID] = ev
                reply(0)

            case MV.opEventQuery:
                try claim(ctx, .mtlv)
                let evID = try r.u32()
                guard let ev = ctx.events[evID] else { return fail("no event \(evID)") }
                var w = Writer()
                w.u64(ev.signaledValue)
                reply(0, w.data)

            case MV.opObjectFree:
                try claim(ctx, .mtlv)
                let type = try r.u32()
                let id = try r.u32()
                switch type {
                case 1: ctx.libraries.removeValue(forKey: id)
                case 2: ctx.pipelines.removeValue(forKey: id)
                case 3: ctx.events.removeValue(forKey: id)
                default: break
                }
                reply(0)

            case MV.opMemoryInfo:
                var w = Writer()
                w.u64(UInt64(device.currentAllocatedSize))
                w.u64(device.recommendedMaxWorkingSetSize)
                reply(0, w.data)

            default:
                fail("unknown query op \(op)")
            }
        } catch {
            fail("malformed query: \(error)")
        }
    }

    // MARK: ring 0 command buffers

    /// Replays one command buffer. `done` runs on `deviceQueue` after GPU completion and the
    /// status slot is written (or immediately on a validation failure).
    /// Compiler diagnostics as the guest may see them: only blocks about the guest's own source
    /// (program_source). Metal quotes every file a source #includes, so the rest (and the "In file included
    /// from" lines) could show the guest host files the compiler service can read.
    static func guestSafeDiagnostics(_ text: String) -> String {
        let header = try! NSRegularExpression(pattern: #"^(.+?):\d+:\d+: (fatal error|error|warning|note|remark):"#)
        var keep = true
        var out: [String] = []
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("In file included from") { continue }
            let ns = line as NSString
            if let m = header.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                keep = ns.substring(with: m.range(at: 1)) == "program_source"
            }
            if keep { out.append(line) }
        }
        return out.joined(separator: "\n")
    }

    /// The sequence number and status slot a command buffer's CB_BEGIN names (0, 0 if it has none).
    static func header(of payload: Data) -> (UInt32, UInt32) {
        guard payload.count >= 16 else { return (0, 0) }
        return payload.withUnsafeBytes { raw in
            guard UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self)) == MV.opCBBegin else { return (0, 0) }
            return (UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
                    UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)))
        }
    }

    func submitCommandBuffer(_ ctx: Context, payload: Data, deviceQueue: DispatchQueue, done: @escaping () -> Void) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        stats.submits += 1
        stats.commandBytes += payload.count
        guard ctx.inFlight < limits.maxInFlightPerContext else {
            let (s, sl) = MetalExecutor.header(of: payload)
            writeStatus(ctx, seq: s, slot: sl, failure: "too many outstanding command buffers (\(limits.maxInFlightPerContext))")
            return done()
        }
        guard let cb = (ctx.queue ?? queue).makeCommandBuffer() else {
            log("ctx \(ctx.id): makeCommandBuffer failed")
            return done()
        }
        var seq: UInt32 = 0
        var slot: UInt32 = 0
        var compute: MTLComputeCommandEncoder?
        var blit: MTLBlitCommandEncoder?
        var pipe: MTLComputePipelineState?
        var dispatches = 0

        func endEncoders() {
            compute?.endEncoding()
            blit?.endEncoding()
            compute = nil
            blit = nil
        }

        var waited: [MTLSharedEvent] = []
        let failure: String? = payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> String? in
            let n = raw.count
            var off = 0
            @inline(__always) func u32(_ at: Int) -> UInt32 { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
            @inline(__always) func u64(_ at: Int) -> UInt64 { UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt64.self)) }
            func buffer(_ res: UInt32, _ offset: UInt64) throws -> MTLBuffer {
                guard let r = ownedResource(res, by: ctx) else { throw ProtocolError("resource \(res) is not this context's") }
                guard offset <= UInt64(r.size) else { throw ProtocolError("offset \(offset) > \(r.size)") }
                return r.buffer
            }
            do {
                var claimed = false
                while off + 8 <= n {
                    let op = u32(off)
                    if !claimed && op != MV.opCBBegin {
                        try claim(ctx, .mtlv)
                        claimed = true
                    }
                    let len = Int(u32(off + 4))
                    guard len >= 8, len % 4 == 0, off + len <= n else { throw ProtocolError("bad record len \(len) op \(op)") }
                    let b = off + 8
                    let body = len - 8
                    func need(_ k: Int) throws { if body < k { throw ProtocolError("short op \(op)") } }
                    switch op {
                    case MV.opCBBegin:
                        try need(8)
                        seq = u32(b)
                        slot = u32(b + 4)
                        if !claimed {  // after the header, so a refusal reaches the guest's own status slot
                            try claim(ctx, .mtlv)
                            claimed = true
                        }
                    case MV.opEncCompute:
                        try need(4)
                        endEncoders()
                        compute = cb.makeComputeCommandEncoder(dispatchType: u32(b) != 0 ? .concurrent : .serial)
                    case MV.opSetPipeline:
                        try need(4)
                        guard let c = compute else { throw ProtocolError("no compute encoder") }
                        guard let p = ctx.pipelines[u32(b)] else { throw ProtocolError("no pipeline \(u32(b))") }
                        c.setComputePipelineState(p)
                        pipe = p
                    case MV.opSetBuffer:
                        try need(16)
                        guard let c = compute else { throw ProtocolError("no compute encoder") }
                        let index = Int(u32(b))
                        guard index < Int(MV.maxBuffers) else { throw ProtocolError("buffer index \(index)") }
                        let res = u32(b + 4)
                        let o = u64(b + 8)
                        if res == 0 {
                            c.setBuffer(nil, offset: 0, index: index)
                        } else {
                            c.setBuffer(try buffer(res, o), offset: Int(o), index: index)
                        }
                    case MV.opSetBytes:
                        try need(8)
                        guard let c = compute else { throw ProtocolError("no compute encoder") }
                        let index = Int(u32(b))
                        let l = Int(u32(b + 4))
                        guard index < Int(MV.maxBuffers), l <= 4096, 8 + l <= body else { throw ProtocolError("setBytes \(l)") }
                        c.setBytes(raw.baseAddress! + b + 8, length: l, index: index)
                    case MV.opSetTGMem:
                        try need(8)
                        guard let c = compute else { throw ProtocolError("no compute encoder") }
                        let index = Int(u32(b)), l = Int(u32(b + 4))
                        guard index < MetalExecutor.maxThreadgroupMemoryIndex, l % 16 == 0, l <= device.maxThreadgroupMemoryLength else {
                            throw ProtocolError("tg mem index \(index) length \(l)")
                        }
                        c.setThreadgroupMemoryLength(l, index: index)
                    case MV.opDispatch:
                        try need(24)
                        guard let c = compute, let p = pipe else { throw ProtocolError("dispatch without pipeline") }
                        let tg = MTLSize(width: Int(u32(b)), height: Int(u32(b + 4)), depth: Int(u32(b + 8)))
                        let tp = MTLSize(width: Int(u32(b + 12)), height: Int(u32(b + 16)), depth: Int(u32(b + 20)))
                        let maxT = p.maxTotalThreadsPerThreadgroup
                        guard (1...maxT).contains(tp.width), (1...maxT).contains(tp.height), (1...maxT).contains(tp.depth),
                              tp.width * tp.height * tp.depth <= maxT
                        else { throw ProtocolError("threadgroup \(tp.width)x\(tp.height)x\(tp.depth) > \(maxT)") }
                        if tg.width > 0 && tg.height > 0 && tg.depth > 0 {
                            c.dispatchThreadgroups(tg, threadsPerThreadgroup: tp)
                        }
                        dispatches += 1
                    case MV.opBarrier:
                        compute?.memoryBarrier(scope: .buffers)
                    case MV.opEncBlit:
                        endEncoders()
                        blit = cb.makeBlitCommandEncoder()
                    case MV.opBlitCopy:
                        try need(32)
                        guard let bl = blit else { throw ProtocolError("no blit encoder") }
                        let src = u32(b), dst = u32(b + 4)
                        let so = u64(b + 8), dO = u64(b + 16), sz = u64(b + 24)
                        guard let rs = ownedResource(src, by: ctx), let rd = ownedResource(dst, by: ctx) else {
                            throw ProtocolError("blit copy: resource \(src) or \(dst) is not this context's")
                        }
                        guard fits(so, sz, in: rs.size), fits(dO, sz, in: rd.size) else { throw ProtocolError("blit copy out of range") }
                        if sz > 0 {
                            bl.copy(from: rs.buffer, sourceOffset: Int(so), to: rd.buffer, destinationOffset: Int(dO), size: Int(sz))
                        }
                    case MV.opBlitFill:
                        try need(24)
                        guard let bl = blit else { throw ProtocolError("no blit encoder") }
                        let res = u32(b), value = UInt8(truncatingIfNeeded: u32(b + 4))
                        let o = u64(b + 8), l = u64(b + 16)
                        guard let rr = ownedResource(res, by: ctx) else { throw ProtocolError("blit fill: resource \(res) is not this context's") }
                        guard fits(o, l, in: rr.size) else { throw ProtocolError("fill out of range") }
                        if l > 0 { bl.fill(buffer: rr.buffer, range: Int(o)..<Int(o + l), value: value) }
                    case MV.opEncEnd:
                        endEncoders()
                    case MV.opEventSignal, MV.opEventWait:
                        try need(16)
                        guard let ev = ctx.events[u32(b)] else { throw ProtocolError("no event \(u32(b))") }
                        endEncoders()
                        if op == MV.opEventSignal {
                            cb.encodeSignalEvent(ev, value: u64(b + 8))
                        } else {
                            cb.encodeWaitForEvent(ev, value: u64(b + 8))
                            waited.append(ev)
                        }
                    default:
                        throw ProtocolError("unknown op \(op)")
                    }
                    off += len
                }
                return nil
            } catch {
                return "\(error)"
            }
        }
        endEncoders()
        stats.dispatches += dispatches
        stats.hostEncodeNS += DispatchTime.now().uptimeNanoseconds - t0

        if let failure {
            log("ctx \(ctx.id) cb \(seq) rejected: \(failure)")
            writeStatus(ctx, seq: seq, slot: slot, failure: failure)
            return done()
        }
        ctx.inFlight += 1
        ctx.submissions += 1
        let n = ctx.submissions
        if !waited.isEmpty { ctx.waits[n] = waited }
        cb.addCompletedHandler { [weak self] cb in
            let err = cb.error.map { "\($0.localizedDescription)" }
            deviceQueue.async {
                ctx.inFlight -= 1
                ctx.waits[n] = nil
                if let err { log("ctx \(ctx.id) cb \(seq) GPU error: \(err)") }
                self?.writeStatus(ctx, seq: seq, slot: slot, failure: err)
                done()
            }
        }
        cb.commit()
    }
}
