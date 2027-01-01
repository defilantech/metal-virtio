import ExecIPC
import Foundation
import Metal
import MsgExec
import MtlvExec

/// Host side of the Metal virtio-gpu context protocol v2 (poc/mtlv/mtlv_proto.h and
/// poc/mtlcpp/runtime/mtlcpp_wire.h). Owns guest contexts, blobs (shared memory), and limits;
/// Metal work for both mtlv and metal-cpp runs in per-context sandboxed `mvgpu-exec` processes
/// (unless MVGPU_EXEC=inprocess is set for debugging).
///
/// Whether [off, off + len) lies inside a buffer of `size` bytes, without an addition that could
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
        /// The context that created it: only that context's executor may have it.
        let owner: UInt32
        /// The owning context's generation: Linux reuses context and resource ids after a reset, so ownership
        /// is the id and the generation together.
        let ownerGen: UInt64
        /// Its shared memory, for handing to that executor.
        let fd: Int32
        /// Holds the BlobBudget reservation until this Resource and any executor mapping it are gone.
        let lease: BlobLease
        /// True when `mlock(ptr, size)` succeeded for this non-mappable GPU-only weight blob.
        let pinned: Bool
        /// Only created in MVGPU_EXEC=inprocess debug mode; its deallocator then owns munlock/munmap/close/lease.
        private var _buffer: MTLBuffer?
        /// Offset of the live guest mapping (exactly `size` bytes), if any. While this is set the
        /// pages must not be freed: the guest can still reach them.
        var mappedOffset: UInt64?
        /// Holds the per-context aperture quota reservation while this resource is mapped or mapping.
        var apertureLease: ApertureLease?
        var mapInFlight = false
        var unmapInFlight = false
        /// Run once the in-flight map or unmap completes.
        var transitionWaiters: [() -> Void] = []

        init(id: UInt32, ptr: UnsafeMutableRawPointer, size: Int, owner: UInt32, ownerGen: UInt64,
             fd: Int32, lease: BlobLease, pinned: Bool = false) {
            self.id = id
            self.ptr = ptr
            self.size = size
            self.owner = owner
            self.ownerGen = ownerGen
            self.fd = fd
            self.lease = lease
            self.pinned = pinned
        }

        /// Lazily wraps the pages as an MTLBuffer in this process (MVGPU_EXEC=inprocess only).
        func inProcessBuffer(device: MTLDevice) -> MTLBuffer? {
            if let b = _buffer { return b }
            let fd = self.fd
            let lease = self.lease
            let pinned = self.pinned
            guard let b = device.makeBuffer(
                bytesNoCopy: ptr, length: size, options: .storageModeShared,
                deallocator: { ptr, len in
                    if pinned { munlock(ptr, len) }
                    munmap(ptr, len)
                    close(fd)
                    _ = lease
                })
            else { return nil }
            _buffer = b
            return b
        }

        deinit {
            if _buffer == nil {
                if pinned { munlock(ptr, size) }
                munmap(ptr, size)
                close(fd)
            }
        }
    }

    final class Context {
        let id: UInt32
        let name: String
        var replyRes: UInt32 = 0
        var statusRes: UInt32 = 0
        /// In-process executors and serial queue (MVGPU_EXEC=inprocess debug mode only).
        var msg: UnsafeMutableRawPointer?
        var mtlv: UnsafeMutableRawPointer?
        lazy var msgQueue = DispatchQueue(label: "mvgpu.msg.\(id)", qos: .userInteractive)
        /// The context's sandboxed executor process (for both mtlv and metal-cpp, unless MVGPU_EXEC=inprocess).
        var exec: ExecutorProcess?
        /// What in-process blob lookups resolve against: this context's blobs only.
        var blobScope: BlobScope?
        /// The guest path this context uses, latched on its first path-specific op.
        var path: Path?
        /// A command buffer waiting in the host shaping queue until an active slot opens.
        struct QueuedCommandBuffer {
            let payload: Data
            let seq: UInt32
            let slot: UInt32
            let deviceQueue: DispatchQueue
            let done: () -> Void
        }

        /// Command buffers submitted to this context and not yet completed (active + queued, device queue only).
        var inFlight = 0
        /// Command buffers currently dispatched to the executor/Metal (device queue only).
        var activeCBs = 0
        /// High-water mark of `activeCBs` observed for this context (device queue only).
        var peakActiveCBs = 0
        /// FIFO shaping queue when `limits.maxActiveCommandBuffersPerContext` is reached (device queue only).
        var pendingCBs: [QueuedCommandBuffer] = []
        /// Unique for this device's lifetime: a context recreated with the same id gets a new one.
        let gen: UInt64
        /// Optional pod-level quota group this context attached to via MTLV_OP_QUOTA_ATTACH.
        var quotaGroup: QuotaGroup?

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
        var bytesPinned = 0
        var hostEncodeNS: UInt64 = 0
    }

    /// The two guest paths; each context latches to one on its first path-specific op and runs in its own
    /// sandboxed executor process.
    enum Path: CustomStringConvertible {
        case mtlv, metalCpp
        var description: String { self == .mtlv ? "mtlv" : "metal-cpp" }
    }

    let limits: Limits
    /// Blob bytes and count, against limits.maxBlobBytes and limits.maxBlobs (and per-context quotas
    /// when configured): held until each blob or private allocation is freed.
    let budget = BlobBudget()
    /// Live host-visible shared-memory aperture mappings, bounded per context when configured.
    let apertureBudget = ApertureBudget()
    var blobBytes: UInt64 { budget.bytes }

    /// Used only for read-only device capability queries (capsData, default limits) and MVGPU_EXEC=inprocess.
    let device: MTLDevice
    let pageSize = Int(getpagesize())
    private(set) var resources: [UInt32: Resource] = [:]
    private(set) var contexts: [UInt32: Context] = [:]
    private var lastGen: UInt64 = 0
    private var quotaGroups: [QuotaGroup] = []
    private var lastGroupID: UInt64 = 0
    static let maxQuotaGroups = 256
    var stats = Stats()

    init(limits: Limits? = nil) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw ProtocolError("no Metal device") }
        self.device = device
        self.limits = limits ?? Limits.defaults(for: device)
        if MetalExecutor.executorsInProcess {
            log("WARNING: MVGPU_EXEC=inprocess: guest contexts run in this process, not isolated from each other "
                + "or from the device; for debugging only, never with untrusted guests")
        }
    }

    // MARK: caps

    func capsData(shmSize: UInt64) -> Data {
        var w = Writer()
        w.u32(MV.magic)
        w.u32(MV.capsetVersion)
        let effectiveShm = limits.maxApertureBytesPerContext.map { min(shmSize, $0) } ?? shmSize
        w.u64(effectiveShm)
        w.u32(UInt32(pageSize))
        w.u32(MV.maxBuffers)
        var name = Data(device.name.utf8.prefix(127))
        name.append(Data(count: 128 - name.count))
        w.append(name)
        w.u64(UInt64(device.maxBufferLength))
        w.u64(min(device.recommendedMaxWorkingSetSize, limits.effectiveContextMemoryBytes))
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

    /// Quota bucket and active cap for `ctx`. When `limits.quotaAdminKey` is set and the context has
    /// not yet attached to a pod grant, it is limited to the tiny bootstrap cap (just reply + status).
    func quotaBucketAndCap(for ctx: Context) -> (QuotaBucket, QuotaCap) {
        if let g = ctx.quotaGroup {
            return (.group(g.id), g.cap(within: limits))
        }
        if limits.quotaAdminKey != nil {
            return (.context(ctx.gen), QuotaCap.unattachedBootstrap)
        }
        return (.context(ctx.gen), QuotaCap.forContext(limits))
    }

    /// Effective GPU memory budget reported to `ctx`'s executor.
    func effectiveMemoryBudget(for ctx: Context) -> UInt64 {
        let (_, cap) = quotaBucketAndCap(for: ctx)
        if let c = cap.maxBytes { return min(limits.maxBlobBytes, c) }
        return limits.effectiveContextMemoryBytes
    }

    /// Registers a new pod quota grant after verifying the 32-byte admin key in constant time.
    private func registerQuotaGrant(adminKey: Data, token: Data, maxBytes: UInt64, maxApertureBytes: UInt64,
                                    maxBlobs: UInt32, maxContexts: UInt32) throws {
        guard let expected = limits.quotaAdminKey else {
            throw ProtocolError("pod quota grants are not enabled on this device")
        }
        guard Limits.constantTimeEqual(adminKey, expected) else {
            throw ProtocolError("quota admin key refused")
        }
        guard token.count == 32, token.contains(where: { $0 != 0 }) else {
            throw ProtocolError("invalid pod quota token")
        }
        guard !quotaGroups.contains(where: { Limits.constantTimeEqual($0.token, token) }) else {
            throw ProtocolError("pod quota token already registered")
        }
        guard quotaGroups.count < MetalExecutor.maxQuotaGroups else {
            throw ProtocolError("active pod quota grant limit (\(MetalExecutor.maxQuotaGroups)) reached")
        }
        lastGroupID += 1
        let g = QuotaGroup(
            id: lastGroupID,
            token: token,
            maxBytes: maxBytes > 0 ? maxBytes : nil,
            maxApertureBytes: maxApertureBytes > 0 ? maxApertureBytes : nil,
            maxBlobs: maxBlobs > 0 ? Int(maxBlobs) : nil,
            maxContexts: maxContexts > 0 ? Int(maxContexts) : nil
        )
        quotaGroups.append(g)
        log("gpu: pod quota grant id=\(g.id) registered (mem=\(g.maxBytes.map(Limits.formatBytes) ?? "default") "
            + "aperture=\(g.maxApertureBytes.map(Limits.formatBytes) ?? "default") "
            + "blobs=\(g.maxBlobs.map(String.init) ?? "default") ctxs=\(g.maxContexts.map(String.init) ?? "default"))")
    }

    /// Revokes an active pod quota grant so no new contexts can attach with `token`.
    private func revokeQuotaGrant(adminKey: Data, token: Data) throws {
        guard let expected = limits.quotaAdminKey else {
            throw ProtocolError("pod quota grants are not enabled on this device")
        }
        guard Limits.constantTimeEqual(adminKey, expected) else {
            throw ProtocolError("quota admin key refused")
        }
        if let idx = quotaGroups.firstIndex(where: { Limits.constantTimeEqual($0.token, token) }) {
            let g = quotaGroups.remove(at: idx)
            g.revoked = true
            log("gpu: pod quota grant id=\(g.id) revoked")
        }
    }

    /// Attaches `ctx` to an active pod `QuotaGroup`, atomically moving any bootstrap blobs/mappings.
    private func attachQuotaGrant(_ ctx: Context, token: Data) throws -> QuotaGroup {
        guard ctx.quotaGroup == nil else { throw ProtocolError("context \(ctx.id) is already attached to a quota grant") }
        guard ctx.path == nil, ctx.exec == nil else {
            throw ProtocolError("context \(ctx.id) must attach to a quota grant before running GPU work")
        }
        guard token.count == 32 else { throw ProtocolError("invalid pod quota token") }
        var matched: QuotaGroup?
        for g in quotaGroups where !g.revoked {
            if Limits.constantTimeEqual(g.token, token) { matched = g }
        }
        guard let group = matched else { throw ProtocolError("unknown or revoked pod quota token") }
        let maxCtx = group.maxContexts ?? limits.maxContexts
        guard group.liveContexts < maxCtx else {
            throw ProtocolError("per-pod context limit (\(maxCtx)) reached")
        }
        let dest: QuotaBucket = .group(group.id)
        let cap = group.cap(within: limits)
        let owned = resources.values.filter { $0.owner == ctx.id && $0.ownerGen == ctx.gen }
        let blobLeases = owned.map(\.lease)
        let apLeases = owned.compactMap(\.apertureLease)
        if let refused = budget.transfer(blobLeases, to: dest, cap: cap) {
            throw ProtocolError(refused)
        }
        if let refused = apertureBudget.transfer(apLeases, to: dest, cap: cap) {
            // Roll back blob leases back to the context bucket on aperture transfer refusal.
            _ = budget.transfer(blobLeases, to: .context(ctx.gen), cap: QuotaCap(label: "rollback"))
            throw ProtocolError(refused)
        }
        ctx.quotaGroup = group
        group.liveContexts += 1
        log("gpu: ctx \(ctx.id) attached to pod quota grant id=\(group.id) (ctxs=\(group.liveContexts)/\(maxCtx))")
        return group
    }

    // MARK: resources

    func createResource(id: UInt32, size: Int, owner: UInt32, mappable: Bool = true) throws {
        guard resources[id] == nil else { throw ProtocolError("resource \(id) exists") }
        guard let ownerCtx = contexts[owner] else { throw ProtocolError("blob \(id) for context \(owner), which does not exist") }
        guard size > 0, size % pageSize == 0 else { throw ProtocolError("size \(size) not a multiple of \(pageSize)") }
        let (bucket, cap) = quotaBucketAndCap(for: ownerCtx)
        if let refused = budget.reserve(UInt64(size), bucket: bucket, cap: cap, within: limits) { throw ProtocolError(refused) }
        let lease = BlobLease(size: UInt64(size), budget: budget, bucket: bucket)
        // Shared memory rather than anonymous: the owning context's executor process maps the same
        // pages (handed over by descriptor) while this process maps them into the guest window.
        let fd = exec_shm_create(size)
        guard fd >= 0 else {
            throw ProtocolError("shared memory of \(size) bytes failed: errno \(errno)")
        }
        let p = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        guard let p, p != MAP_FAILED else {
            close(fd)
            throw ProtocolError("mmap \(size) failed: errno \(errno)")
        }
        // Best-effort wire of non-mappable GPU-only weight blobs (bounded by maxBlobBytes) so
        // macOS does not compress or swap model weights out of POSIX shared memory under pressure.
        var pinned = false
        if !mappable && limits.pinWeightBlobs {
            if mlock(p, size) == 0 {
                pinned = true
                stats.bytesPinned += size
            } else {
                log("gpu: mlock(\(size)) for non-mappable blob \(id) skipped: errno \(errno)")
            }
        }
        // The owner is live (checked above), so the blob takes its current generation: ids Linux reuses
        // after a guest reboot don't match.
        resources[id] = Resource(id: id, ptr: p, size: size, owner: owner, ownerGen: ownerCtx.gen,
                                 fd: fd, lease: lease, pinned: pinned)
        stats.resourcesCreated += 1
        stats.bytesAllocated += size
    }

    /// Reserves `res.size` bytes against the owning context or pod group's aperture quota before
    /// mapping it into the host-visible PCI BAR. Returns nil on success, or the refusal reason.
    func tryReserveAperture(for res: Resource) -> String? {
        let bucket: QuotaBucket
        let cap: QuotaCap
        if let ctx = contexts[res.owner], ctx.gen == res.ownerGen {
            (bucket, cap) = quotaBucketAndCap(for: ctx)
        } else {
            bucket = .context(res.ownerGen)
            cap = QuotaCap.forContext(limits)
        }
        if let refused = apertureBudget.reserve(UInt64(res.size), bucket: bucket, cap: cap) {
            return refused
        }
        res.apertureLease = ApertureLease(size: UInt64(res.size), bucket: bucket, budget: apertureBudget)
        return nil
    }

    func resource(_ id: UInt32) -> Resource? { resources[id] }

    /// Queue that owns `resources`, for lookups from an in-process executor's queue.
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

    /// An in-process batch or mtlv query waiting for its reply: where to write it and the fence to complete.
    private final class BatchJob {
        let exec: MetalExecutor
        let ctx: Context
        let seq: UInt32
        let replyRes: UInt32
        let label: String
        let deviceQueue: DispatchQueue
        let done: () -> Void
        init(exec: MetalExecutor, ctx: Context, seq: UInt32, replyRes: UInt32, label: String,
             deviceQueue: DispatchQueue, done: @escaping () -> Void) {
            self.exec = exec
            self.ctx = ctx
            self.seq = seq
            self.replyRes = replyRes
            self.label = label
            self.deviceQueue = deviceQueue
            self.done = done
        }
    }

    /// The in-process executor finished a batch or mtlv query: write the reply, complete the fence.
    private static let batchDone: msgexec_done_fn = { user, err, reply, len in
        guard let user else { return }
        let job = Unmanaged<BatchJob>.fromOpaque(user).takeRetainedValue()
        let data = reply.map { Data(bytes: $0, count: len) } ?? Data()
        if err != 0 { log("ctx \(job.ctx.id) \(job.label): \(String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self))") }
        job.deviceQueue.async {
            job.exec.writeReply(job.ctx, res: job.replyRes, seq: job.seq, err: err, data: data)
            job.done()
        }
    }

    /// An in-process mtlv command buffer waiting for completion.
    private final class MtlvCBJob {
        let exec: MetalExecutor
        let ctx: Context
        let deviceQueue: DispatchQueue
        let done: () -> Void
        init(exec: MetalExecutor, ctx: Context, deviceQueue: DispatchQueue, done: @escaping () -> Void) {
            self.exec = exec
            self.ctx = ctx
            self.deviceQueue = deviceQueue
            self.done = done
        }
    }

    private static let mtlvCBDone: mtlvexec_cb_done_fn = { user, seq, slot, err, errMsg, dispatches in
        guard let user else { return }
        let job = Unmanaged<MtlvCBJob>.fromOpaque(user).takeRetainedValue()
        let msg = err != 0 ? (errMsg.map { String(cString: $0) } ?? "error") : nil
        job.deviceQueue.async {
            job.ctx.activeCBs -= 1
            job.ctx.inFlight -= 1
            job.exec.stats.dispatches += Int(dispatches)
            if let msg { log("ctx \(job.ctx.id) cb \(seq) failed: \(msg)") }
            job.exec.writeStatus(job.ctx, seq: seq, slot: slot, failure: msg)
            job.done()
            job.exec.drainPendingCommandBuffers(job.ctx)
        }
    }

    /// A context's view of the blobs, for in-process executor lookups.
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

    /// The MTLBuffer over a guest blob (in-process debug mode only), unretained, if the asking context created it.
    private static let blobLookup: msgexec_blob_fn = { user, res in
        guard let user else { return nil }
        let scope = Unmanaged<BlobScope>.fromOpaque(user).takeUnretainedValue()
        let exec = scope.exec
        var buffer: MTLBuffer?
        exec.lookupQueue?.sync {
            if let r = exec.resources[res], r.owner == scope.ctxID, r.ownerGen == scope.ctxGen {
                buffer = r.inProcessBuffer(device: exec.device)
            }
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
    static let maxThreadgroupMemoryIndex = 31
    /// MTLFunctionConstantValues asserts on an index of 65,536 or more, in release builds too.
    static let maxFunctionConstantIndex: UInt32 = 65_536

    /// A preprocessor macro a guest may define (implemented in MtlvExec).
    static func macroIsSafe(_ name: String, _ value: String) -> Bool {
        name.withCString { np in
            value.withCString { vp in
                mtlvexec_macro_is_safe(np, name.utf8.count, vp, value.utf8.count) != 0
            }
        }
    }

    /// Compiler diagnostics as the guest may see them (implemented in MtlvExec).
    static func guestSafeDiagnostics(_ text: String) -> String {
        text.withCString { p in
            guard let out = mtlvexec_guest_safe_diagnostics(p) else { return "" }
            defer { free(out) }
            return String(cString: out)
        }
    }

    /// Where guest contexts run: in their own sandboxed process unless MVGPU_EXEC=inprocess.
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

    /// One pre-warmed sandboxed executor waiting for the next context (device queue only).
    /// Started on DRIVER_OK and replenished after each claim so a new guest process avoids the
    /// sandbox and Metal initialization latency on first use.
    private var standbyExecutor: ExecutorProcess?
    private var standbyEnabled = false

    /// Starts a pre-warmed standby executor (device queue only) if none is waiting and room
    /// remains within `limits.maxExecutors`.
    func prewarmStandby(deviceQueue: DispatchQueue) {
        standbyEnabled = true
        guard !MetalExecutor.executorsInProcess else { return }
        if let s = standbyExecutor, s.stopped == nil, s.binaryPath == MetalExecutor.executorPath { return }
        if let s = standbyExecutor {
            standbyExecutor = nil
            s.terminate()
        }
        let running = contexts.values.filter { $0.exec != nil }.count
        guard running + 1 <= limits.maxExecutors else { return }
        guard FileManager.default.isExecutableFile(atPath: MetalExecutor.executorPath) else { return }
        do {
            standbyExecutor = try ExecutorProcess(path: MetalExecutor.executorPath, ctxID: 0, deviceQueue: deviceQueue, owner: self)
        } catch {
            log("standby executor: \(error)")
        }
    }

    /// The context's executor process, claimed from the pre-warmed standby or started on first use.
    func executorProcess(_ ctx: Context, deviceQueue: DispatchQueue) -> ExecutorProcess? {
        if let ex = ctx.exec { return ex }
        let running = contexts.values.filter { $0.exec != nil }.count
        guard running < limits.maxExecutors else {
            log("ctx \(ctx.id): executor limit (\(limits.maxExecutors)) reached")
            return nil
        }
        if let warm = standbyExecutor {
            standbyExecutor = nil
            if warm.stopped == nil && warm.binaryPath == MetalExecutor.executorPath {
                warm.assign(ctxID: ctx.id)
                warm.configureMemoryBudget(effectiveMemoryBudget(for: ctx))
                ctx.exec = warm
                log("ctx \(ctx.id) claimed pre-warmed executor (pid \(warm.pid))")
                if standbyEnabled { prewarmStandby(deviceQueue: deviceQueue) }
                return warm
            }
            warm.terminate()
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            let ex = try ExecutorProcess(path: MetalExecutor.executorPath, ctxID: ctx.id, deviceQueue: deviceQueue, owner: self)
            ex.configureMemoryBudget(effectiveMemoryBudget(for: ctx))
            ctx.exec = ex
            log(String(format: "ctx %u executor started (pid %d) in %.1f ms", ctx.id, ex.pid,
                       Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6))
            return ex
        } catch {
            log("ctx \(ctx.id) executor: \(error)")
            return nil
        }
    }

    /// The context's executor process, configured with this VM's mtlv per-context limits.
    private func mtlvExecutor(_ ctx: Context, deviceQueue: DispatchQueue) -> ExecutorProcess? {
        guard let ex = executorProcess(ctx, deviceQueue: deviceQueue) else { return nil }
        ex.configureMtlv(maxObjects: UInt32(limits.maxObjectsPerContext), maxInFlight: UInt32(limits.maxInFlightPerContext))
        return ex
    }

    /// An executor asks for a blob: granted only if its own context created it.
    func grantBlob(to ex: ExecutorProcess, request: UInt64, res: UInt32) {
        if let ctx = contexts[ex.ctxID], ctx.exec === ex, let r = resources[res], r.owner == ctx.id, r.ownerGen == ctx.gen {
            ex.answerBlob(request: request, res: res, fd: r.fd, size: r.size, lease: r.lease)
        } else {
            log("ctx \(ex.ctxID) executor asked for blob \(res), which it does not own: refused")
            ex.answerBlob(request: request, res: res, fd: nil, size: 0, lease: nil)
        }
    }

    /// An executor asks to reserve private GPU memory (metal-cpp newBuffer/newTexture/newHeap/...).
    func grantMemory(to ex: ExecutorProcess, request: UInt64, size: UInt64) {
        guard let ctx = contexts[ex.ctxID], ctx.exec === ex else {
            ex.answerMemory(request: request, lease: nil)
            return
        }
        let (bucket, cap) = quotaBucketAndCap(for: ctx)
        if let refused = budget.reserveMemory(size, bucket: bucket, cap: cap, within: limits) {
            log("ctx \(ex.ctxID) private GPU allocation of \(Limits.formatBytes(size)) refused: \(refused)")
            ex.answerMemory(request: request, lease: nil)
            return
        }
        let lease = BlobLease(size: size, budget: budget, countsBlob: false, bucket: bucket)
        ex.answerMemory(request: request, lease: lease)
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
        contexts[id] = Context(id: id, name: name, gen: lastGen)
    }

    func context(_ id: UInt32) -> Context? { contexts[id] }

    /// Latches `ctx` to path `p` on its first path-specific op; refuses a context that already uses the other path,
    /// or one that has not attached to a pod quota grant when pod quota grants are required.
    func claim(_ ctx: Context, _ p: Path) throws {
        if limits.quotaAdminKey != nil && ctx.quotaGroup == nil {
            throw ProtocolError("context \(ctx.id) must attach to a quota grant before running GPU work")
        }
        if let have = ctx.path {
            guard have == p else { throw ProtocolError("context \(ctx.id) uses the \(have) path, not \(p)") }
            return
        }
        ctx.path = p
    }

    func destroyContext(_ id: UInt32) {
        guard let ctx = contexts.removeValue(forKey: id) else { return }
        if !ctx.pendingCBs.isEmpty {
            let queued = ctx.pendingCBs
            ctx.pendingCBs.removeAll()
            ctx.inFlight -= queued.count
            for item in queued { item.done() }
        }
        if let g = ctx.quotaGroup {
            g.liveContexts = max(0, g.liveContexts - 1)
            ctx.quotaGroup = nil
        }
        ctx.exec?.terminate()
        if let m = ctx.msg {
            // A guest event wait still registered will never be answered; the device drops its fence.
            if let user = msgexec_events_cancel(m) { Unmanaged<EventWait>.fromOpaque(user).release() }
            ctx.msg = nil
            ctx.msgQueue.async { msgexec_free(m) }
        }
        if let mv = ctx.mtlv {
            ctx.mtlv = nil
            ctx.msgQueue.async { mtlvexec_free(mv) }
        }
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
        standbyEnabled = false
        if let s = standbyExecutor {
            standbyExecutor = nil
            s.terminate()
        }
        for id in Array(contexts.keys) { destroyContext(id) }
        for g in quotaGroups { g.revoked = true }
        quotaGroups.removeAll()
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

    // MARK: in-process executors (MVGPU_EXEC=inprocess debug mode only)

    private func ensureBlobScope(_ ctx: Context, deviceQueue: DispatchQueue) -> BlobScope {
        lookupQueue = deviceQueue
        if let scope = ctx.blobScope { return scope }
        let scope = BlobScope(exec: self, ctxID: ctx.id, ctxGen: ctx.gen)
        ctx.blobScope = scope
        return scope
    }

    /// Process-global lease table for MVGPU_EXEC=inprocess private GPU allocations, so a Metal
    /// object's deallocator releasing a lease after a context closes can never touch freed memory.
    private static let inProcessLeaseLock = NSLock()
    private static var inProcessNextLease: UInt64 = 1
    private static var inProcessLeases: [UInt64: BlobLease] = [:]

    private static let inProcessMemReserve: msgexec_mem_reserve_fn = { user, size, outLease in
        guard let user else { return 0 }
        let scope = Unmanaged<BlobScope>.fromOpaque(user).takeUnretainedValue()
        let exec = scope.exec
        var bucket: QuotaBucket = .context(scope.ctxGen)
        var cap = QuotaCap.forContext(exec.limits)
        exec.lookupQueue?.sync {
            if let ctx = exec.contexts[scope.ctxID], ctx.gen == scope.ctxGen {
                (bucket, cap) = exec.quotaBucketAndCap(for: ctx)
            }
        }
        if let refused = exec.budget.reserveMemory(size, bucket: bucket, cap: cap, within: exec.limits) {
            log("ctx \(scope.ctxID) private GPU allocation of \(Limits.formatBytes(size)) refused: \(refused)")
            return 0
        }
        let lease = BlobLease(size: size, budget: exec.budget, countsBlob: false, bucket: bucket)
        inProcessLeaseLock.lock()
        let id = inProcessNextLease
        inProcessNextLease += 1
        inProcessLeases[id] = lease
        inProcessLeaseLock.unlock()
        outLease?.pointee = id
        return 1
    }

    private static let inProcessMemRelease: msgexec_mem_release_fn = { _, leaseID in
        inProcessLeaseLock.lock()
        inProcessLeases.removeValue(forKey: leaseID)
        inProcessLeaseLock.unlock()
    }

    private func messageExecutor(_ ctx: Context, deviceQueue: DispatchQueue) -> UnsafeMutableRawPointer {
        if let m = ctx.msg { return m }
        let scope = ensureBlobScope(ctx, deviceQueue: deviceQueue)
        let scopePtr = Unmanaged.passUnretained(scope).toOpaque()
        let m = msgexec_new(MetalExecutor.blobLookup, scopePtr, ctx.msgQueue)!
        msgexec_set_memory_budget(m, effectiveMemoryBudget(for: ctx), MetalExecutor.inProcessMemReserve, MetalExecutor.inProcessMemRelease, scopePtr)
        ctx.msg = m
        return m
    }

    private func inProcessMtlvExecutor(_ ctx: Context, deviceQueue: DispatchQueue) -> UnsafeMutableRawPointer {
        if let mv = ctx.mtlv { return mv }
        let scope = ensureBlobScope(ctx, deviceQueue: deviceQueue)
        let mv = mtlvexec_new(MetalExecutor.blobLookup, Unmanaged.passUnretained(scope).toOpaque(), ctx.msgQueue,
                              UInt32(limits.maxObjectsPerContext), UInt32(limits.maxInFlightPerContext))!
        mtlvexec_set_memory_budget(mv, effectiveMemoryBudget(for: ctx))
        ctx.mtlv = mv
        return mv
    }

    // MARK: ring 1 queries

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
                let job = BatchJob(exec: self, ctx: ctx, seq: seq, replyRes: res, label: "metal-cpp",
                                   deviceQueue: deviceQueue, done: done)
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

            case MV.opQuotaGrant:
                let adminKey = try r.bytes(32)
                let token = try r.bytes(32)
                let maxBytes = try r.u64()
                let maxAperture = try r.u64()
                let maxBlobs = try r.u32()
                let maxContexts = try r.u32()
                try registerQuotaGrant(
                    adminKey: adminKey,
                    token: token,
                    maxBytes: maxBytes,
                    maxApertureBytes: maxAperture,
                    maxBlobs: maxBlobs,
                    maxContexts: maxContexts
                )
                reply(0)

            case MV.opQuotaRevoke:
                let adminKey = try r.bytes(32)
                let token = try r.bytes(32)
                try revokeQuotaGrant(adminKey: adminKey, token: token)
                reply(0)

            case MV.opQuotaAttach:
                let token = try r.bytes(32)
                let group = try attachQuotaGrant(ctx, token: token)
                let cap = group.cap(within: limits)
                var w = Writer()
                w.u64(min(device.recommendedMaxWorkingSetSize, effectiveMemoryBudget(for: ctx)))
                w.u64(cap.maxApertureBytes ?? 0)
                reply(0, w.data)

            case MV.opLibraryNew, MV.opLibraryNewData, MV.opLibraryNames, MV.opPipelineNew, MV.opEventNew,
                 MV.opEventQuery, MV.opObjectFree, MV.opMemoryInfo:
                try claim(ctx, .mtlv)
                if !MetalExecutor.executorsInProcess {
                    guard let ex = mtlvExecutor(ctx, deviceQueue: deviceQueue) else { return fail("no executor process") }
                    ex.runMtlvQuery(payload) { err, data in
                        if err != 0 { log("ctx \(ctx.id) query failed: \(String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self))") }
                        self.writeReply(ctx, seq: seq, err: err, data: data)
                        done()
                    }
                    return
                }
                let mv = inProcessMtlvExecutor(ctx, deviceQueue: deviceQueue)
                let job = BatchJob(exec: self, ctx: ctx, seq: seq, replyRes: ctx.replyRes, label: "mtlv",
                                   deviceQueue: deviceQueue, done: done)
                ctx.msgQueue.async {
                    payload.withUnsafeBytes { raw in
                        mtlvexec_query(mv, raw.bindMemory(to: UInt8.self).baseAddress!, raw.count, MetalExecutor.batchDone,
                                       Unmanaged.passRetained(job).toOpaque())
                    }
                }

            default:
                fail("unknown query op \(op)")
            }
        } catch {
            fail("malformed query: \(error)")
        }
    }

    // MARK: ring 0 command buffers

    /// The sequence number and status slot a command buffer's CB_BEGIN names (0, 0 if it has none).
    static func header(of payload: Data) -> (UInt32, UInt32) {
        guard payload.count >= 16 else { return (0, 0) }
        return payload.withUnsafeBytes { raw in
            guard UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self)) == MV.opCBBegin else { return (0, 0) }
            return (UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
                    UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)))
        }
    }

    /// Replays one command buffer in the context's sandboxed executor. `done` runs on `deviceQueue`
    /// after GPU completion and the status slot is written (or immediately on a validation/limit failure).
    func submitCommandBuffer(_ ctx: Context, payload: Data, deviceQueue: DispatchQueue, done: @escaping () -> Void) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        stats.submits += 1
        stats.commandBytes += payload.count
        let (seq, slot) = MetalExecutor.header(of: payload)
        do {
            try claim(ctx, .mtlv)
        } catch {
            let msg = "\(error)"
            log("ctx \(ctx.id) cb \(seq) rejected: \(msg)")
            writeStatus(ctx, seq: seq, slot: slot, failure: msg)
            return done()
        }
        guard ctx.inFlight < limits.maxInFlightPerContext else {
            writeStatus(ctx, seq: seq, slot: slot, failure: "too many outstanding command buffers (\(limits.maxInFlightPerContext))")
            return done()
        }
        ctx.inFlight += 1
        if ctx.activeCBs >= limits.effectiveMaxActiveCommandBuffersPerContext {
            ctx.pendingCBs.append(Context.QueuedCommandBuffer(
                payload: payload, seq: seq, slot: slot, deviceQueue: deviceQueue, done: done
            ))
            stats.hostEncodeNS += DispatchTime.now().uptimeNanoseconds - t0
            return
        }
        dispatchCommandBuffer(ctx, payload: payload, seq: seq, slot: slot, deviceQueue: deviceQueue, done: done)
        stats.hostEncodeNS += DispatchTime.now().uptimeNanoseconds - t0
    }

    private func dispatchCommandBuffer(_ ctx: Context, payload: Data, seq: UInt32, slot: UInt32,
                                       deviceQueue: DispatchQueue, done: @escaping () -> Void) {
        if !MetalExecutor.executorsInProcess {
            guard let ex = mtlvExecutor(ctx, deviceQueue: deviceQueue) else {
                ctx.inFlight -= 1
                writeStatus(ctx, seq: seq, slot: slot, failure: "no executor process")
                done()
                drainPendingCommandBuffers(ctx)
                return
            }
            ctx.activeCBs += 1
            ctx.peakActiveCBs = max(ctx.peakActiveCBs, ctx.activeCBs)
            ex.runMtlvCB(payload, seq: seq, slot: slot) { [weak self] cbSeq, cbSlot, err, msg, dispatches in
                ctx.activeCBs -= 1
                ctx.inFlight -= 1
                self?.stats.dispatches += Int(dispatches)
                if err != 0, let msg { log("ctx \(ctx.id) cb \(cbSeq) failed: \(msg)") }
                self?.writeStatus(ctx, seq: cbSeq, slot: cbSlot, failure: err == 0 ? nil : (msg ?? "error"))
                done()
                self?.drainPendingCommandBuffers(ctx)
            }
            return
        }
        let mv = inProcessMtlvExecutor(ctx, deviceQueue: deviceQueue)
        ctx.activeCBs += 1
        ctx.peakActiveCBs = max(ctx.peakActiveCBs, ctx.activeCBs)
        let job = MtlvCBJob(exec: self, ctx: ctx, deviceQueue: deviceQueue, done: done)
        ctx.msgQueue.async {
            payload.withUnsafeBytes { raw in
                mtlvexec_submit_cb(mv, raw.bindMemory(to: UInt8.self).baseAddress!, raw.count, MetalExecutor.mtlvCBDone,
                                   Unmanaged.passRetained(job).toOpaque())
            }
        }
    }

    private func drainPendingCommandBuffers(_ ctx: Context) {
        guard contexts[ctx.id] === ctx else { return }
        let cap = limits.effectiveMaxActiveCommandBuffersPerContext
        while ctx.activeCBs < cap, !ctx.pendingCBs.isEmpty {
            let next = ctx.pendingCBs.removeFirst()
            dispatchCommandBuffer(ctx, payload: next.payload, seq: next.seq, slot: next.slot,
                                  deviceQueue: next.deviceQueue, done: next.done)
        }
    }
}
