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
    /// Bytes of one control request (Linux does not bound an EXECBUFFER's size).
    var maxRequestBytes = 64 << 20
    /// Command buffers a context may have outstanding.
    var maxInFlightPerContext = 32
    /// Libraries, pipelines and events one context may hold (compiles in flight count too).
    var maxObjectsPerContext = 4096

    /// The defaults: GPU memory is bounded by what Metal recommends this device keep resident.
    static func defaults(for device: MTLDevice) -> Limits {
        Limits(maxBlobBytes: device.recommendedMaxWorkingSetSize)
    }

    /// Effective GPU memory budget visible to a single context.
    var effectiveContextMemoryBytes: UInt64 {
        if let cap = maxBytesPerContext { return min(maxBlobBytes, cap) }
        return maxBlobBytes
    }

    /// Short description of any configured per-context quotas, for startup/attach logs.
    var contextQuotaSummary: String? {
        var parts: [String] = []
        if let m = maxBytesPerContext { parts.append("mem=\(Limits.formatBytes(m))") }
        if let a = maxApertureBytesPerContext { parts.append("aperture=\(Limits.formatBytes(a))") }
        if let b = maxBlobsPerContext { parts.append("blobs=\(b)") }
        return parts.isEmpty ? nil : parts.joined(separator: ",")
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

/// GPU memory and blob count, held from creation until the backing MTLBuffer or private Metal
/// allocation is actually freed. A guest's UNREF only takes a blob out of the table; a command
/// buffer still running (or waiting on an event) keeps the buffer, its pages and its descriptor,
/// so it has to keep counting until then. Private allocations created inside mvgpu-exec (buffers,
/// textures, heaps, acceleration structures, tensors) count against `maxBlobBytes` too, without
/// consuming a blob slot. Releases run in deallocators on arbitrary threads, hence the lock.
final class BlobBudget {
    private struct ContextUsage {
        var bytes: UInt64 = 0
        var privateBytes: UInt64 = 0
        var blobs = 0
    }

    private let lock = NSLock()
    private var heldBytes: UInt64 = 0
    private var heldPrivateBytes: UInt64 = 0
    private var heldCount = 0
    private var byContext: [UInt64: ContextUsage] = [:]

    var bytes: UInt64 { lock.lock(); defer { lock.unlock() }; return heldBytes }
    var privateBytes: UInt64 { lock.lock(); defer { lock.unlock() }; return heldPrivateBytes }
    var count: Int { lock.lock(); defer { lock.unlock() }; return heldCount }

    func bytes(forGen gen: UInt64) -> UInt64 { lock.lock(); defer { lock.unlock() }; return byContext[gen]?.bytes ?? 0 }
    func privateBytes(forGen gen: UInt64) -> UInt64 { lock.lock(); defer { lock.unlock() }; return byContext[gen]?.privateBytes ?? 0 }
    func count(forGen gen: UInt64) -> Int { lock.lock(); defer { lock.unlock() }; return byContext[gen]?.blobs ?? 0 }

    /// Takes `size` bytes and one blob slot, or says which limit refused it.
    func reserve(_ size: UInt64, ownerGen: UInt64 = 0, within limits: Limits) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard heldCount < limits.maxBlobs else { return "blob limit (\(limits.maxBlobs)) reached" }
        var ctx = byContext[ownerGen] ?? ContextUsage()
        if ownerGen != 0, let cap = limits.maxBlobsPerContext, ctx.blobs >= cap {
            return "per-context blob limit (\(cap)) reached"
        }
        guard heldBytes <= limits.maxBlobBytes, size <= limits.maxBlobBytes - heldBytes else {
            return "GPU memory budget (\(Limits.formatBytes(limits.maxBlobBytes))) reached"
        }
        if ownerGen != 0, let cap = limits.maxBytesPerContext {
            guard ctx.bytes <= cap, size <= cap - ctx.bytes else {
                return "per-context GPU memory quota (\(Limits.formatBytes(cap))) reached"
            }
        }
        heldBytes += size
        heldCount += 1
        if ownerGen != 0 {
            ctx.bytes += size
            ctx.blobs += 1
            byContext[ownerGen] = ctx
        }
        return nil
    }

    func release(_ size: UInt64, ownerGen: UInt64 = 0) {
        lock.lock(); defer { lock.unlock() }
        heldBytes -= size
        heldCount -= 1
        if ownerGen != 0, var ctx = byContext[ownerGen] {
            ctx.bytes -= size
            ctx.blobs -= 1
            if ctx.bytes == 0 && ctx.blobs == 0 {
                byContext.removeValue(forKey: ownerGen)
            } else {
                byContext[ownerGen] = ctx
            }
        }
    }

    /// Takes `size` bytes for a private Metal allocation inside an executor, or says why it was refused.
    func reserveMemory(_ size: UInt64, ownerGen: UInt64 = 0, within limits: Limits) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard heldBytes <= limits.maxBlobBytes, size <= limits.maxBlobBytes - heldBytes else {
            return "GPU memory budget (\(Limits.formatBytes(limits.maxBlobBytes))) reached"
        }
        var ctx = byContext[ownerGen] ?? ContextUsage()
        if ownerGen != 0, let cap = limits.maxBytesPerContext {
            guard ctx.bytes <= cap, size <= cap - ctx.bytes else {
                return "per-context GPU memory quota (\(Limits.formatBytes(cap))) reached"
            }
        }
        heldBytes += size
        heldPrivateBytes += size
        if ownerGen != 0 {
            ctx.bytes += size
            ctx.privateBytes += size
            byContext[ownerGen] = ctx
        }
        return nil
    }

    func releaseMemory(_ size: UInt64, ownerGen: UInt64 = 0) {
        lock.lock(); defer { lock.unlock() }
        heldBytes -= size
        heldPrivateBytes -= size
        if ownerGen != 0, var ctx = byContext[ownerGen] {
            ctx.bytes -= size
            ctx.privateBytes -= size
            if ctx.bytes == 0 && ctx.blobs == 0 {
                byContext.removeValue(forKey: ownerGen)
            } else {
                byContext[ownerGen] = ctx
            }
        }
    }
}

/// Holds one reservation in `BlobBudget` until every owner (the device's Resource and any executor
/// process holding its pages, or a private Metal allocation inside an executor) has released it.
final class BlobLease {
    let size: UInt64
    let countsBlob: Bool
    let ownerGen: UInt64
    private let budget: BlobBudget

    init(size: UInt64, budget: BlobBudget, countsBlob: Bool = true, ownerGen: UInt64 = 0) {
        self.size = size
        self.countsBlob = countsBlob
        self.ownerGen = ownerGen
        self.budget = budget
    }

    deinit {
        if countsBlob {
            budget.release(size, ownerGen: ownerGen)
        } else {
            budget.releaseMemory(size, ownerGen: ownerGen)
        }
    }
}

/// Tracks live host-visible shared-memory aperture mappings per context generation so one context on
/// a shared node VM cannot fill the 8-16 GiB PCI BAR and starve co-located contexts (design.md 7.1).
final class ApertureBudget {
    private let lock = NSLock()
    private var totalBytes: UInt64 = 0
    private var byContext: [UInt64: UInt64] = [:]

    var bytes: UInt64 { lock.lock(); defer { lock.unlock() }; return totalBytes }
    func bytes(forGen gen: UInt64) -> UInt64 { lock.lock(); defer { lock.unlock() }; return byContext[gen] ?? 0 }

    func reserve(_ size: UInt64, ownerGen: UInt64, within limits: Limits) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let cap = limits.maxApertureBytesPerContext {
            let held = byContext[ownerGen] ?? 0
            guard held <= cap, size <= cap - held else {
                return "per-context aperture quota (\(Limits.formatBytes(cap))) reached"
            }
        }
        totalBytes += size
        byContext[ownerGen, default: 0] += size
        return nil
    }

    func release(_ size: UInt64, ownerGen: UInt64) {
        lock.lock(); defer { lock.unlock() }
        totalBytes -= size
        if let cur = byContext[ownerGen] {
            if cur <= size {
                byContext.removeValue(forKey: ownerGen)
            } else {
                byContext[ownerGen] = cur - size
            }
        }
    }
}

/// Holds one aperture mapping reservation until the mapping fails or is unmapped.
final class ApertureLease {
    let size: UInt64
    let ownerGen: UInt64
    private let budget: ApertureBudget

    init(size: UInt64, ownerGen: UInt64, budget: ApertureBudget) {
        self.size = size
        self.ownerGen = ownerGen
        self.budget = budget
    }

    deinit {
        budget.release(size, ownerGen: ownerGen)
    }
}
