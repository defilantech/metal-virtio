import Darwin
import Foundation
import Metal

/// What one VM's guest may use on this Mac. Each limit fails the request that would cross it (context
/// creation, blob creation, an executor's start, an oversize request) instead of letting a guest exhaust
/// the Mac's memory, file descriptors or processes.
struct Limits {
    /// Live contexts (render-node opens) at once.
    var maxContexts = 64
    /// Per-context executor processes at once (mtlv and metal-cpp).
    var maxExecutors = 32
    /// Live blobs; each holds a file descriptor in this process.
    var maxBlobs = 16_384
    /// Bytes of live blobs, mappable or not (and private executor GPU allocations).
    var maxBlobBytes: UInt64
    /// Optional per-context cap on live GPU memory bytes (blobs + private executor allocations).
    /// nil leaves each context bounded only by the VM-wide `maxBlobBytes`.
    var maxBytesPerContext: UInt64? = nil
    /// Optional per-context cap on live blobs. nil leaves each context bounded only by `maxBlobs`.
    var maxBlobsPerContext: Int? = nil
    /// Optional per-context cap on bytes mapped in the host-visible shared-memory aperture at once.
    /// nil leaves each context bounded only by the aperture's total size (`shmSize`).
    var maxApertureBytesPerContext: UInt64? = nil
    /// Optional 32-byte admin key for Kubernetes pod quota grants (MTLV_OP_QUOTA_GRANT / REVOKE).
    /// When set, contexts must attach to an active grant (MTLV_OP_QUOTA_ATTACH) before running GPU work.
    var quotaAdminKey: Data? = nil
    /// Bytes of one control request (Linux does not bound an EXECBUFFER's size).
    var maxRequestBytes = 64 << 20
    /// Command buffers a context may have outstanding.
    var maxInFlightPerContext = 32
    /// Optional per-context cap on command buffers dispatched concurrently to Metal/mvgpu-exec.
    /// Additional submitted command buffers (up to `maxInFlightPerContext`) wait in a host FIFO queue
    /// rather than failing, smoothing queue depth against co-located interactive contexts.
    var maxActiveCommandBuffersPerContext: Int? = nil
    /// Libraries, pipelines and events one context may hold (compiles in flight count too).
    var maxObjectsPerContext = 4096
    /// Best-effort `mlock` for non-mappable GPU-only weight blobs (bounded by `maxBlobBytes`) so
    /// macOS does not compress or swap model weights out of POSIX shared memory under host pressure.
    /// Set `MVGPU_PIN_WEIGHTS=0` to disable.
    var pinWeightBlobs: Bool = ProcessInfo.processInfo.environment["MVGPU_PIN_WEIGHTS"] != "0"

    /// The defaults: GPU memory is bounded by what Metal recommends this device keep resident.
    static func defaults(for device: MTLDevice) -> Limits {
        Limits(maxBlobBytes: device.recommendedMaxWorkingSetSize)
    }

    /// Effective GPU memory budget visible to a single context.
    var effectiveContextMemoryBytes: UInt64 {
        if let cap = maxBytesPerContext { return min(maxBlobBytes, cap) }
        return maxBlobBytes
    }

    /// Effective per-context active command-buffer cap (clamped into 1...maxInFlightPerContext).
    var effectiveMaxActiveCommandBuffersPerContext: Int {
        guard let cap = maxActiveCommandBuffersPerContext else { return maxInFlightPerContext }
        return min(maxInFlightPerContext, max(1, cap))
    }

    /// Short description of any configured per-context quotas, for startup/attach logs.
    var contextQuotaSummary: String? {
        var parts: [String] = []
        if let m = maxBytesPerContext { parts.append("mem=\(Limits.formatBytes(m))") }
        if let a = maxApertureBytesPerContext { parts.append("aperture=\(Limits.formatBytes(a))") }
        if let b = maxBlobsPerContext { parts.append("blobs=\(b)") }
        if let c = maxActiveCommandBuffersPerContext { parts.append("active-cbs=\(c)") }
        if quotaAdminKey != nil { parts.append("pod-grants=required") }
        return parts.isEmpty ? nil : parts.joined(separator: ",")
    }

    /// Constant-time equality for 32-byte keys and tokens.
    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        return a.withUnsafeBytes { pa in
            b.withUnsafeBytes { pb in
                timingsafe_bcmp(pa.baseAddress, pb.baseAddress, a.count) == 0
            }
        }
    }

    /// Decodes a 64-hex-character string into 32 bytes, or throws if malformed or all zeros.
    static func decodeHexKey(_ raw: String, label: String = "key") throws -> Data {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count == 64 else {
            throw ProtocolError("invalid \(label): expected 64 hex characters (32 bytes)")
        }
        var out = Data(capacity: 32)
        var idx = s.startIndex
        for _ in 0..<32 {
            let next = s.index(idx, offsetBy: 2)
            guard let byte = UInt8(s[idx..<next], radix: 16) else {
                throw ProtocolError("invalid \(label): non-hex character")
            }
            out.append(byte)
            idx = next
        }
        guard out.contains(where: { $0 != 0 }) else {
            throw ProtocolError("invalid \(label): must not be all zeros")
        }
        return out
    }

    /// Loads a 32-byte quota admin key from a host file (either 64 hex chars or 32 raw bytes).
    static func loadAdminKey(fromPath path: String) throws -> Data {
        let raw: Data
        do {
            raw = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw ProtocolError("could not read quota admin key at '\(path)': \(error.localizedDescription)")
        }
        if raw.count == 32 {
            guard raw.contains(where: { $0 != 0 }) else {
                throw ProtocolError("invalid quota admin key at '\(path)': must not be all zeros")
            }
            return raw
        }
        if let text = String(data: raw, encoding: .utf8) {
            return try decodeHexKey(text, label: "quota admin key")
        }
        throw ProtocolError("invalid quota admin key at '\(path)': expected 32 raw bytes or 64 hex characters")
    }

    /// Formats a byte count cleanly for logs and error messages.
    static func formatBytes(_ bytes: UInt64) -> String {
        let gib: UInt64 = 1 << 30
        let mib: UInt64 = 1 << 20
        let kib: UInt64 = 1 << 10
        if bytes >= gib && bytes % gib == 0 { return "\(bytes / gib) GiB" }
        if bytes >= mib && bytes % mib == 0 { return "\(bytes / mib) MiB" }
        if bytes >= kib && bytes % kib == 0 { return "\(bytes / kib) KiB" }
        return "\(bytes) bytes"
    }

    /// Parses a positive memory size with a power-of-two suffix (for example 4g, 4GiB, 512m, 512MiB).
    static func parseByteSize(_ raw: String) throws -> UInt64 {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let suffixes: [(String, UInt64)] = [
            ("gib", 1 << 30), ("gb", 1 << 30), ("g", 1 << 30),
            ("mib", 1 << 20), ("mb", 1 << 20), ("m", 1 << 20),
            ("kib", 1 << 10), ("kb", 1 << 10), ("k", 1 << 10),
        ]
        var numPart = s
        var scale: UInt64 = 1
        for (suffix, mult) in suffixes where s.hasSuffix(suffix) {
            numPart = String(s.dropLast(suffix.count))
            scale = mult
            break
        }
        guard !numPart.isEmpty, let count = UInt64(numPart), count > 0 else {
            throw ProtocolError("invalid GPU memory budget '\(raw)' (use a positive size such as 4g or 512m)")
        }
        let (bytes, overflow) = count.multipliedReportingOverflow(by: scale)
        guard !overflow else {
            throw ProtocolError("GPU memory budget '\(raw)' overflows 64-bit byte count")
        }
        return bytes
    }
}

/// Raises this process's open-file limit far enough for the blob and executor caps (launchd's default is
/// 256, and every blob and executor holds a descriptor), within what macOS allows a process; throws if the
/// caps cannot be covered, so the device refuses to start rather than failing blobs at random later.
func raiseFileLimit(for limits: Limits) throws {
    var perProc: Int32 = 0
    var len = MemoryLayout<Int32>.size
    sysctlbyname("kern.maxfilesperproc", &perProc, &len, nil, 0)
    var rl = rlimit()
    getrlimit(RLIMIT_NOFILE, &rl)
    let ceiling = min(rl.rlim_max, rlim_t(max(perProc, 0)), 65_536)
    if rl.rlim_cur < ceiling {
        rl.rlim_cur = ceiling
        setrlimit(RLIMIT_NOFILE, &rl)
        getrlimit(RLIMIT_NOFILE, &rl)
    }
    let need = UInt64(limits.maxBlobs) + UInt64(limits.maxExecutors) + 256
    guard UInt64(rl.rlim_cur) >= need else {
        throw ProtocolError("open-file limit \(rl.rlim_cur) cannot cover \(limits.maxBlobs) blobs and \(limits.maxExecutors) executors")
    }
}

/// Accounting bucket for per-context or per-pod quotas. Contexts attached to a Kubernetes pod's
/// `QuotaGroup` share one `.group(id)` bucket across all render-node FDs opened by that pod.
enum QuotaBucket: Hashable {
    case none
    case context(UInt64)
    case group(UInt64)
}

/// Cap enforced on one `QuotaBucket` (either a single DRM context or a multi-context pod group).
struct QuotaCap {
    var maxBytes: UInt64?
    var maxBlobs: Int?
    var maxApertureBytes: UInt64?
    var label: String

    static func forContext(_ limits: Limits) -> QuotaCap {
        QuotaCap(
            maxBytes: limits.maxBytesPerContext,
            maxBlobs: limits.maxBlobsPerContext,
            maxApertureBytes: limits.maxApertureBytesPerContext,
            label: "per-context"
        )
    }

    /// Strict bootstrap cap for an unattached context when pod quota grants are required: enough for
    /// the reply and status blobs needed to call SETUP + QUOTA_ATTACH, nothing more.
    static let unattachedBootstrap = QuotaCap(
        maxBytes: 8 << 20,
        maxBlobs: 2,
        maxApertureBytes: 8 << 20,
        label: "unattached bootstrap"
    )
}

/// A Kubernetes pod's host-enforced quota grant, registered by the node device plugin / DRA driver
/// using the host's admin key. All contexts a pod attaches with `token` share one budget.
final class QuotaGroup {
    let id: UInt64
    let token: Data
    let maxBytes: UInt64?
    let maxApertureBytes: UInt64?
    let maxBlobs: Int?
    let maxContexts: Int?
    var liveContexts = 0
    var revoked = false

    init(id: UInt64, token: Data, maxBytes: UInt64?, maxApertureBytes: UInt64?, maxBlobs: Int?, maxContexts: Int?) {
        self.id = id
        self.token = token
        self.maxBytes = maxBytes
        self.maxApertureBytes = maxApertureBytes
        self.maxBlobs = maxBlobs
        self.maxContexts = maxContexts
    }

    func cap(within limits: Limits) -> QuotaCap {
        func tighter(_ a: UInt64?, _ b: UInt64?) -> UInt64? {
            switch (a, b) {
            case let (x?, y?): return min(x, y)
            case let (x?, nil): return x
            case let (nil, y?): return y
            case (nil, nil): return nil
            }
        }
        func tighterInt(_ a: Int?, _ b: Int?) -> Int? {
            switch (a, b) {
            case let (x?, y?): return min(x, y)
            case let (x?, nil): return x
            case let (nil, y?): return y
            case (nil, nil): return nil
            }
        }
        return QuotaCap(
            maxBytes: tighter(maxBytes, limits.maxBytesPerContext),
            maxBlobs: tighterInt(maxBlobs, limits.maxBlobsPerContext),
            maxApertureBytes: tighter(maxApertureBytes, limits.maxApertureBytesPerContext),
            label: "per-pod"
        )
    }
}

/// GPU memory and blob count, held from creation until the backing MTLBuffer or private Metal
/// allocation is actually freed. A guest's UNREF only takes a blob out of the table; a command
/// buffer still running (or waiting on an event) keeps the buffer, its pages and its descriptor,
/// so it has to keep counting until then. Private allocations created inside mvgpu-exec (buffers,
/// textures, heaps, acceleration structures, tensors) count against `maxBlobBytes` too, without
/// consuming a blob slot. Releases run in deallocators on arbitrary threads, hence the lock.
final class BlobBudget {
    private struct BucketUsage {
        var bytes: UInt64 = 0
        var privateBytes: UInt64 = 0
        var blobs = 0
    }

    private let lock = NSLock()
    private var heldBytes: UInt64 = 0
    private var heldPrivateBytes: UInt64 = 0
    private var heldCount = 0
    private var byBucket: [QuotaBucket: BucketUsage] = [:]

    var bytes: UInt64 { lock.lock(); defer { lock.unlock() }; return heldBytes }
    var privateBytes: UInt64 { lock.lock(); defer { lock.unlock() }; return heldPrivateBytes }
    var count: Int { lock.lock(); defer { lock.unlock() }; return heldCount }

    func bytes(for bucket: QuotaBucket) -> UInt64 { lock.lock(); defer { lock.unlock() }; return byBucket[bucket]?.bytes ?? 0 }
    func privateBytes(for bucket: QuotaBucket) -> UInt64 { lock.lock(); defer { lock.unlock() }; return byBucket[bucket]?.privateBytes ?? 0 }
    func count(for bucket: QuotaBucket) -> Int { lock.lock(); defer { lock.unlock() }; return byBucket[bucket]?.blobs ?? 0 }

    func bytes(forGen gen: UInt64) -> UInt64 { bytes(for: .context(gen)) }
    func privateBytes(forGen gen: UInt64) -> UInt64 { privateBytes(for: .context(gen)) }
    func count(forGen gen: UInt64) -> Int { count(for: .context(gen)) }

    /// Takes `size` bytes and one blob slot, or says which limit refused it.
    func reserve(_ size: UInt64, bucket: QuotaBucket = .none, cap: QuotaCap? = nil, within limits: Limits) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard heldCount < limits.maxBlobs else { return "blob limit (\(limits.maxBlobs)) reached" }
        let activeCap = cap ?? QuotaCap.forContext(limits)
        var usage = byBucket[bucket] ?? BucketUsage()
        if bucket != .none, let blobCap = activeCap.maxBlobs, usage.blobs >= blobCap {
            return "\(activeCap.label) blob limit (\(blobCap)) reached"
        }
        guard heldBytes <= limits.maxBlobBytes, size <= limits.maxBlobBytes - heldBytes else {
            return "GPU memory budget (\(Limits.formatBytes(limits.maxBlobBytes))) reached"
        }
        if bucket != .none, let memCap = activeCap.maxBytes {
            guard usage.bytes <= memCap, size <= memCap - usage.bytes else {
                return "\(activeCap.label) GPU memory quota (\(Limits.formatBytes(memCap))) reached"
            }
        }
        heldBytes += size
        heldCount += 1
        if bucket != .none {
            usage.bytes += size
            usage.blobs += 1
            byBucket[bucket] = usage
        }
        return nil
    }

    func release(_ size: UInt64, bucket: QuotaBucket = .none) {
        lock.lock(); defer { lock.unlock() }
        heldBytes -= size
        heldCount -= 1
        if bucket != .none, var usage = byBucket[bucket] {
            usage.bytes -= size
            usage.blobs -= 1
            if usage.bytes == 0 && usage.blobs == 0 {
                byBucket.removeValue(forKey: bucket)
            } else {
                byBucket[bucket] = usage
            }
        }
    }

    /// Takes `size` bytes for a private Metal allocation inside an executor, or says why it was refused.
    func reserveMemory(_ size: UInt64, bucket: QuotaBucket = .none, cap: QuotaCap? = nil, within limits: Limits) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard heldBytes <= limits.maxBlobBytes, size <= limits.maxBlobBytes - heldBytes else {
            return "GPU memory budget (\(Limits.formatBytes(limits.maxBlobBytes))) reached"
        }
        let activeCap = cap ?? QuotaCap.forContext(limits)
        var usage = byBucket[bucket] ?? BucketUsage()
        if bucket != .none, let memCap = activeCap.maxBytes {
            guard usage.bytes <= memCap, size <= memCap - usage.bytes else {
                return "\(activeCap.label) GPU memory quota (\(Limits.formatBytes(memCap))) reached"
            }
        }
        heldBytes += size
        heldPrivateBytes += size
        if bucket != .none {
            usage.bytes += size
            usage.privateBytes += size
            byBucket[bucket] = usage
        }
        return nil
    }

    func releaseMemory(_ size: UInt64, bucket: QuotaBucket = .none) {
        lock.lock(); defer { lock.unlock() }
        heldBytes -= size
        heldPrivateBytes -= size
        if bucket != .none, var usage = byBucket[bucket] {
            usage.bytes -= size
            usage.privateBytes -= size
            if usage.bytes == 0 && usage.blobs == 0 {
                byBucket.removeValue(forKey: bucket)
            } else {
                byBucket[bucket] = usage
            }
        }
    }

    /// Atomically moves bootstrap blob leases from a context bucket to a pod group bucket on QUOTA_ATTACH.
    func transfer(_ leases: [BlobLease], to dest: QuotaBucket, cap: QuotaCap) -> String? {
        lock.lock(); defer { lock.unlock() }
        var addBytes: UInt64 = 0
        var addBlobs = 0
        for l in leases where l.bucket != dest {
            addBytes += l.size
            if l.countsBlob { addBlobs += 1 }
        }
        var dstUsage = byBucket[dest] ?? BucketUsage()
        if let blobCap = cap.maxBlobs, dstUsage.blobs + addBlobs > blobCap {
            return "\(cap.label) blob limit (\(blobCap)) reached"
        }
        if let memCap = cap.maxBytes, dstUsage.bytes > memCap || addBytes > memCap - dstUsage.bytes {
            return "\(cap.label) GPU memory quota (\(Limits.formatBytes(memCap))) reached"
        }
        for l in leases {
            let src = l.bucket
            if src == dest { continue }
            if src != .none, var srcUsage = byBucket[src] {
                srcUsage.bytes -= l.size
                if l.countsBlob { srcUsage.blobs -= 1 } else { srcUsage.privateBytes -= l.size }
                if srcUsage.bytes == 0 && srcUsage.blobs == 0 {
                    byBucket.removeValue(forKey: src)
                } else {
                    byBucket[src] = srcUsage
                }
            }
            dstUsage.bytes += l.size
            if l.countsBlob { dstUsage.blobs += 1 } else { dstUsage.privateBytes += l.size }
            l.bucket = dest
        }
        if dstUsage.bytes > 0 || dstUsage.blobs > 0 {
            byBucket[dest] = dstUsage
        }
        return nil
    }

    fileprivate func releaseLease(_ lease: BlobLease) {
        lock.lock(); defer { lock.unlock() }
        let bucket = lease.bucket
        heldBytes -= lease.size
        if lease.countsBlob {
            heldCount -= 1
        } else {
            heldPrivateBytes -= lease.size
        }
        if bucket != .none, var usage = byBucket[bucket] {
            usage.bytes -= lease.size
            if lease.countsBlob { usage.blobs -= 1 } else { usage.privateBytes -= lease.size }
            if usage.bytes == 0 && usage.blobs == 0 {
                byBucket.removeValue(forKey: bucket)
            } else {
                byBucket[bucket] = usage
            }
        }
    }
}

/// Holds one reservation in `BlobBudget` until every owner (the device's Resource and any executor
/// process holding its pages, or a private Metal allocation inside an executor) has released it.
final class BlobLease {
    let size: UInt64
    let countsBlob: Bool
    fileprivate var bucket: QuotaBucket
    private let budget: BlobBudget

    init(size: UInt64, budget: BlobBudget, countsBlob: Bool = true, bucket: QuotaBucket = .none) {
        self.size = size
        self.countsBlob = countsBlob
        self.bucket = bucket
        self.budget = budget
    }

    deinit {
        budget.releaseLease(self)
    }
}

/// Tracks live host-visible shared-memory aperture mappings per context or pod group so one tenant
/// on a shared node VM cannot fill the 8-16 GiB PCI BAR and starve co-located tenants (design.md 7.1).
final class ApertureBudget {
    private let lock = NSLock()
    private var totalBytes: UInt64 = 0
    private var byBucket: [QuotaBucket: UInt64] = [:]

    var bytes: UInt64 { lock.lock(); defer { lock.unlock() }; return totalBytes }
    func bytes(for bucket: QuotaBucket) -> UInt64 { lock.lock(); defer { lock.unlock() }; return byBucket[bucket] ?? 0 }
    func bytes(forGen gen: UInt64) -> UInt64 { bytes(for: .context(gen)) }

    func reserve(_ size: UInt64, bucket: QuotaBucket, cap: QuotaCap) -> String? {
        lock.lock(); defer { lock.unlock() }
        if bucket != .none, let apCap = cap.maxApertureBytes {
            let held = byBucket[bucket] ?? 0
            guard held <= apCap, size <= apCap - held else {
                return "\(cap.label) aperture quota (\(Limits.formatBytes(apCap))) reached"
            }
        }
        totalBytes += size
        if bucket != .none {
            byBucket[bucket, default: 0] += size
        }
        return nil
    }

    func transfer(_ leases: [ApertureLease], to dest: QuotaBucket, cap: QuotaCap) -> String? {
        lock.lock(); defer { lock.unlock() }
        var addBytes: UInt64 = 0
        for l in leases where l.bucket != dest { addBytes += l.size }
        var dstBytes = byBucket[dest] ?? 0
        if let apCap = cap.maxApertureBytes, dstBytes > apCap || addBytes > apCap - dstBytes {
            return "\(cap.label) aperture quota (\(Limits.formatBytes(apCap))) reached"
        }
        for l in leases {
            let src = l.bucket
            if src == dest { continue }
            if src != .none, let cur = byBucket[src] {
                if cur <= l.size { byBucket.removeValue(forKey: src) }
                else { byBucket[src] = cur - l.size }
            }
            dstBytes += l.size
            l.bucket = dest
        }
        if dstBytes > 0 { byBucket[dest] = dstBytes }
        return nil
    }

    fileprivate func releaseLease(_ lease: ApertureLease) {
        lock.lock(); defer { lock.unlock() }
        let bucket = lease.bucket
        totalBytes -= lease.size
        if bucket != .none, let cur = byBucket[bucket] {
            if cur <= lease.size {
                byBucket.removeValue(forKey: bucket)
            } else {
                byBucket[bucket] = cur - lease.size
            }
        }
    }
}

/// Holds one aperture mapping reservation until the mapping fails or is unmapped.
final class ApertureLease {
    let size: UInt64
    fileprivate var bucket: QuotaBucket
    private let budget: ApertureBudget

    init(size: UInt64, bucket: QuotaBucket, budget: ApertureBudget) {
        self.size = size
        self.bucket = bucket
        self.budget = budget
    }

    deinit {
        budget.releaseLease(self)
    }
}
