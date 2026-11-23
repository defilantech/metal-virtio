import Darwin
import Foundation

/// One directory the standalone VM shares with its guest (virtio-fs).
struct ShareSpec: Equatable {
    let tag: String
    let path: String
    let readOnly: Bool
}

/// The guest sees the repo read-only (tag "spike", mounted at /mnt/spike), so guest root cannot change a
/// script, a source file or a binary the host later runs; and, when --work is given, one read-write
/// directory (tag "work", /mnt/work) for what the guest builds and writes, which the host only reads.
func shareSpecs(_ o: RunOptions) -> [ShareSpec] {
    var s = [ShareSpec(tag: "spike", path: o.share, readOnly: true)]
    if let w = o.work { s.append(ShareSpec(tag: "work", path: w, readOnly: false)) }
    return s
}

/// Whether mvgpu-host may start `path` as a guest context's executor: it must resolve (symlinks too) to a
/// file outside every shared directory, owned by this user, and neither it nor its directory writable by
/// group or others. The executor sandboxes itself, so whoever can replace the binary runs unsandboxed.
func executorPathIsSafe(_ path: String, shares: [String]) -> Bool {
    func resolved(_ p: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(p, &buf) != nil ? String(cString: buf) : nil
    }
    guard let exe = resolved(path) else { return false }
    for share in shares {
        guard let s = resolved(share) else { continue }
        if exe == s || exe.hasPrefix(s.hasSuffix("/") ? s : s + "/") { return false }
    }
    for p in [exe, (exe as NSString).deletingLastPathComponent] {
        var st = stat()
        guard stat(p, &st) == 0, st.st_uid == getuid(), st.st_mode & (S_IWGRP | S_IWOTH) == 0 else { return false }
    }
    return true
}
