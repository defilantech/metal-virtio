import Foundation

/// virtio-gpu wire constants (Linux include/uapi/linux/virtio_gpu.h, v6.12).
enum VGPU {
    static let cmdGetDisplayInfo: UInt32 = 0x0100
    static let cmdResourceUnref: UInt32 = 0x0102
    static let cmdResourceAttachBacking: UInt32 = 0x0106
    static let cmdResourceDetachBacking: UInt32 = 0x0107
    static let cmdGetCapsetInfo: UInt32 = 0x0108
    static let cmdGetCapset: UInt32 = 0x0109
    static let cmdResourceCreateBlob: UInt32 = 0x010c
    static let cmdCtxCreate: UInt32 = 0x0200
    static let cmdCtxDestroy: UInt32 = 0x0201
    static let cmdCtxAttachResource: UInt32 = 0x0202
    static let cmdCtxDetachResource: UInt32 = 0x0203
    static let cmdSubmit3D: UInt32 = 0x0207
    static let cmdResourceMapBlob: UInt32 = 0x0208
    static let cmdResourceUnmapBlob: UInt32 = 0x0209

    static let respOkNodata: UInt32 = 0x1100
    static let respOkDisplayInfo: UInt32 = 0x1101
    static let respOkCapsetInfo: UInt32 = 0x1102
    static let respOkCapset: UInt32 = 0x1103
    static let respOkMapInfo: UInt32 = 0x1106
    static let respErrUnspec: UInt32 = 0x1200
    static let respErrOutOfMemory: UInt32 = 0x1201
    static let respErrInvalidResourceID: UInt32 = 0x1203
    static let respErrInvalidContextID: UInt32 = 0x1204
    static let respErrInvalidParameter: UInt32 = 0x1205

    static let flagFence: UInt32 = 1 << 0
    static let flagInfoRingIdx: UInt32 = 1 << 1

    static let featVirgl: UInt32 = 1 << 0  // required: gates CONTEXT_INIT, EXECBUFFER, HOST3D blobs
    static let featResourceBlob: UInt32 = 1 << 3
    static let featContextInit: UInt32 = 1 << 4
    static let featBlobAlignment: UInt32 = 1 << 5  // Linux 7.2+: struct virtio_gpu_config.blob_alignment

    static let blobMemHost3D: UInt32 = 2
    static let mapCacheCached: UInt32 = 1
    static let shmIDHostVisible: UInt8 = 1
    static let headerSize = 24
}

/// POC Metal context protocol v2 (mirrors poc/mtlv/mtlv_proto.h).
enum MV {
    static let capsetID: UInt32 = 24
    static let capsetVersion: UInt32 = 2
    static let magic: UInt32 = 0x4D54_4C56
    static let maxBuffers: UInt32 = 31
    static let capsSize = 320
    static let statusSlots: UInt32 = 4096
    static let statusSlotSize = 64

    // ring 1 queries
    static let opSetup: UInt32 = 1
    static let opLibraryNew: UInt32 = 2
    static let opLibraryNames: UInt32 = 3
    static let opPipelineNew: UInt32 = 4
    static let opEventNew: UInt32 = 5
    static let opEventQuery: UInt32 = 6
    static let opObjectFree: UInt32 = 7
    static let opMemoryInfo: UInt32 = 8
    static let opMsgBatch: UInt32 = 9  // metal-cpp messages, poc/mtlcpp/runtime/mtlcpp_wire.h
    static let opMsgEvents: UInt32 = 10  // metal-cpp callback events, sent on ring 0
    static let opQuotaGrant: UInt32 = 11  // admin: register a per-pod QuotaGroup grant
    static let opQuotaRevoke: UInt32 = 12  // admin: revoke a per-pod QuotaGroup grant
    static let opQuotaAttach: UInt32 = 13  // pod context: attach to a granted QuotaGroup
    static let opLibraryNewData: UInt32 = 14  // load precompiled AOT .metallib bytes

    // ring 0 command buffer
    static let opCBBegin: UInt32 = 16
    static let opEncCompute: UInt32 = 17
    static let opSetPipeline: UInt32 = 18
    static let opSetBuffer: UInt32 = 19
    static let opSetBytes: UInt32 = 20
    static let opSetTGMem: UInt32 = 21
    static let opDispatch: UInt32 = 22
    static let opBarrier: UInt32 = 23
    static let opEncBlit: UInt32 = 24
    static let opBlitCopy: UInt32 = 25
    static let opBlitFill: UInt32 = 26
    static let opEncEnd: UInt32 = 27
    static let opEventSignal: UInt32 = 28
    static let opEventWait: UInt32 = 29

    static let constShort: UInt32 = 1
    static let constInt: UInt32 = 2
    static let constBool: UInt32 = 3
}

struct ProtocolError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

/// Bounds-checked little-endian reader over a private copy of guest bytes.
struct Reader {
    private let data: Data
    private(set) var offset = 0

    init(_ data: Data) { self.data = data }

    var remaining: Int { data.count - offset }

    private mutating func take<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let n = MemoryLayout<T>.size
        guard remaining >= n else { throw ProtocolError("short read: need \(n), have \(remaining)") }
        let v = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        offset += n
        return T(littleEndian: v)
    }

    mutating func u8() throws -> UInt8 { try take(UInt8.self) }
    mutating func u32() throws -> UInt32 { try take(UInt32.self) }
    mutating func u64() throws -> UInt64 { try take(UInt64.self) }

    mutating func bytes(_ n: Int) throws -> Data {
        guard n >= 0, remaining >= n else { throw ProtocolError("short read: need \(n), have \(remaining)") }
        let start = data.startIndex + offset
        offset += n
        return data.subdata(in: start..<(start + n))
    }

    mutating func skip(_ n: Int) throws { _ = try bytes(n) }

    /// u32 length, bytes, padding to 4.
    mutating func str() throws -> String {
        let n = Int(try u32())
        let d = try bytes(n)
        try skip((4 - n % 4) % 4)
        return String(decoding: d, as: UTF8.self)
    }
}

struct Writer {
    private(set) var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func append(_ d: Data) { data.append(d) }
    mutating func zeros(_ n: Int) { data.append(Data(count: n)) }
}

struct CtrlHeader {
    var type: UInt32
    var flags: UInt32
    var fenceID: UInt64
    var ctxID: UInt32
    var ringIdx: UInt8

    init(_ r: inout Reader) throws {
        type = try r.u32()
        flags = try r.u32()
        fenceID = try r.u64()
        ctxID = try r.u32()
        ringIdx = try r.u8()
        try r.skip(3)
    }
}

/// A log line as it may be written: control characters (terminal escapes, newlines) escaped, and cut at
/// 1,000 characters. Guest-controlled text reaches the log (context names, compiler output that echoes
/// guest source, executor messages).
func safeLogText(_ s: String) -> String {
    var out = ""
    var n = 0
    for u in s.unicodeScalars {
        if n == 1000 {
            return out + "... (\(s.unicodeScalars.count - n) more)"
        }
        switch u {
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            if u.value < 0x20 || (0x7f...0x9f).contains(u.value) {
                out += "\\u{" + String(u.value, radix: 16) + "}"
            } else {
                out.unicodeScalars.append(u)
            }
        }
        n += 1
    }
    return out
}

/// At most `perSecond` lines a second; a line in a new second reports how many the last one dropped.
final class LogLimiter {
    let perSecond: Int
    private let lock = NSLock()
    private var second: Int = .min
    private var count = 0
    private var dropped = 0

    init(perSecond: Int) { self.perSecond = perSecond }

    func admit(at now: TimeInterval) -> (admit: Bool, suppressedBefore: Int) {
        lock.lock()
        defer { lock.unlock() }
        let s = Int(now.rounded(.down))
        var before = 0
        if s != second {
            second = s
            count = 0
            before = dropped
            dropped = 0
        }
        guard count < perSecond else {
            dropped += 1
            return (false, 0)
        }
        count += 1
        return (true, before)
    }
}

let logLimiter = LogLimiter(perSecond: 200)

/// The line to write for `s`, or nil if the log is over its rate.
func admitLogLine(_ s: String) -> String? {
    let (ok, dropped) = logLimiter.admit(at: Date().timeIntervalSince1970)
    guard ok else { return nil }
    let ts = String(format: "%.3f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000))
    let note = dropped > 0 ? " [\(dropped) earlier lines dropped: over 200 a second]" : ""
    return "[\(ts)] \(safeLogText(s))\(note)"
}

/// Where log lines go instead of standard error (tests).
nonisolated(unsafe) var logSink: ((String) -> Void)?

func log(_ s: String) {
    guard let line = admitLogLine(s) else { return }
    if let sink = logSink { return sink(line) }
    FileHandle.standardError.write(Data((line + "\n").utf8))
}
