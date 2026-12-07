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
    /// Bytes of live blobs, mappable or not.
    var maxBlobBytes: UInt64
    /// Bytes of one control request (Linux does not bound an EXECBUFFER's size).
    var maxRequestBytes = 64 << 20
    /// Command buffers a context may have outstanding.
    var maxInFlightPerContext = 32
    /// Libraries, pipelines and events one context may hold (compiles in flight count too).
    var maxObjectsPerContext = 4096

    /// The defaults: blob memory is bounded by what Metal recommends this device keep resident.
    static func defaults(for device: MTLDevice) -> Limits {
        Limits(maxBlobBytes: device.recommendedMaxWorkingSetSize)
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

/// Blob memory and blob count, held from creation until the blob's MTLBuffer is actually freed. A guest's
/// UNREF only takes a blob out of the table; a command buffer still running (or waiting on an event) keeps
/// the buffer, its pages and its descriptor, so the blob has to keep counting until then. The release runs
/// in the buffer's deallocator, on whatever thread frees it, hence the lock.
final class BlobBudget {
    private let lock = NSLock()
    private var heldBytes: UInt64 = 0
    private var heldCount = 0

    var bytes: UInt64 { lock.lock(); defer { lock.unlock() }; return heldBytes }
    var count: Int { lock.lock(); defer { lock.unlock() }; return heldCount }

    /// Takes `size` bytes and one blob, or says which limit refused it.
    func reserve(_ size: UInt64, within limits: Limits) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard heldCount < limits.maxBlobs else { return "blob limit (\(limits.maxBlobs)) reached" }
        guard size <= limits.maxBlobBytes - heldBytes else { return "blob memory limit (\(limits.maxBlobBytes >> 20) MiB) reached" }
        heldBytes += size
        heldCount += 1
        return nil
    }

    func release(_ size: UInt64) {
        lock.lock(); defer { lock.unlock() }
        heldBytes -= size
        heldCount -= 1
    }
}

/// Holds one blob's reservation in `BlobBudget` until every owner (the device's Resource and any
/// executor process that mapped its pages) has released it.
final class BlobLease {
    let size: UInt64
    private let budget: BlobBudget

    init(size: UInt64, budget: BlobBudget) {
        self.size = size
        self.budget = budget
    }

    deinit { budget.release(size) }
}
