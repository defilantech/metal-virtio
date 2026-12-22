import Foundation
import Metal
import MsgExec

/// Drives MsgExec (the metal-cpp executor) through its C API with hand-built MSG_BATCH bodies, the way a
/// guest that skips metal-cpp would (wire format: poc/mtlcpp/runtime/mtlcpp_wire.h). No VM, no executor
/// process: the same code mvgpu-exec runs, in the test process.
final class MsgExecHarness {
    struct Arg {
        let kind: UInt8
        let bytes: [UInt8]
        static func object(_ h: UInt64) -> Arg { Arg(kind: UInt8(ascii: "O"), bytes: le(h)) }
        static func outObj(_ h: UInt64) -> Arg { Arg(kind: UInt8(ascii: "P"), bytes: le(h)) }
        static func objects(_ hs: [UInt64]) -> Arg { Arg(kind: UInt8(ascii: "A"), bytes: hs.flatMap { le($0) }) }
        static func cstring(_ s: String) -> Arg { Arg(kind: UInt8(ascii: "Z"), bytes: Array(s.utf8) + [0]) }
        static func u32(_ v: UInt32) -> Arg { Arg(kind: UInt8(ascii: "V"), bytes: le(v)) }
        static func u64(_ v: UInt64) -> Arg { Arg(kind: UInt8(ascii: "V"), bytes: le(v)) }
        static func bool(_ v: Bool) -> Arg { Arg(kind: UInt8(ascii: "V"), bytes: [v ? 1 : 0]) }
        static func value(_ bytes: [UInt8]) -> Arg { Arg(kind: UInt8(ascii: "V"), bytes: bytes) }
        static let null = Arg(kind: UInt8(ascii: "N"), bytes: [])
    }

    struct Message {
        let flags: UInt32
        let receiver: UInt64
        let result: UInt64
        let selector: String
        let cls: String?
        let args: [Arg]
    }

    struct Reply {
        let err: Int32
        let bytes: [UInt8]
        /// The error text when err is nonzero.
        var error: String { err == 0 ? "" : String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
        /// A value reply's first 8 bytes as an integer ('V' kind, u32 len, bytes).
        var u64: UInt64? {
            guard err == 0, bytes.count >= 16, bytes[0] == UInt8(ascii: "V") else { return nil }
            return bytes[8..<16].enumerated().reduce(0) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        }
        /// An object reply's "present" flag ('O' kind, u32 len, u32 present).
        var present: Bool? {
            guard err == 0, bytes.count >= 12, bytes[0] == UInt8(ascii: "O") else { return nil }
            return bytes[8] != 0
        }
        /// A C-string reply ('Z' kind, u32 len, NUL-terminated bytes).
        var cString: String? {
            guard err == 0, bytes.count >= 8, bytes[0] == UInt8(ascii: "Z") else { return nil }
            let len = Int(bytes[4..<8].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) })
            guard bytes.count >= 8 + len else { return nil }
            return String(decoding: bytes[8..<(8 + len)].prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private let ctx: UnsafeMutableRawPointer
    private let queue = DispatchQueue(label: "test.msgexec")
    private var names: [String: UInt32] = [:]
    private var nextName: UInt32 = 1
    private var defs: [(UInt32, String)] = []
    private var nextHandle: UInt64 = 0x100
    private final class BlobTable { var blobs: [UInt32: MTLBuffer] = [:] }
    private let blobTable = BlobTable()

    init() {
        let user = Unmanaged.passUnretained(blobTable).toOpaque()
        ctx = msgexec_new({ user, res in
            guard let user else { return nil }
            let table = Unmanaged<BlobTable>.fromOpaque(user).takeUnretainedValue()
            guard let buf = table.blobs[res] else { return nil }
            return Unmanaged.passUnretained(buf).toOpaque()
        }, user, queue)
    }

    deinit { msgexec_free(ctx) }

    func registerBlob(_ res: UInt32, _ buffer: MTLBuffer) {
        blobTable.blobs[res] = buffer
    }

    /// A fresh guest-side handle for a result.
    func handle() -> UInt64 {
        nextHandle += 1
        return nextHandle
    }

    func classMsg(_ cls: String, _ sel: String, result: UInt64 = 0, _ args: [Arg] = []) -> Message {
        Message(flags: 1, receiver: 0, result: result, selector: sel, cls: cls, args: args)
    }

    func msg(_ receiver: UInt64, _ sel: String, result: UInt64 = 0, _ args: [Arg] = []) -> Message {
        Message(flags: 0, receiver: receiver, result: result, selector: sel, cls: nil, args: args)
    }

    func function(_ name: String, receiver: UInt64 = 0, result: UInt64 = 0, _ args: [Arg] = []) -> Message {
        Message(flags: 2, receiver: receiver, result: result, selector: name, cls: nil, args: args)
    }

    /// The MSG_BATCH body for these messages (and the name definitions they need for the first time).
    func body(_ msgs: [Message]) -> [UInt8] {
        var body: [UInt8] = []
        var encoded: [UInt8] = []
        for m in msgs {
            encoded += le(m.flags) + le(m.receiver) + le(m.result) + le(id(m.selector)) + le(m.cls.map(id) ?? 0)
            encoded += le(UInt32(m.args.count))
            for a in m.args { encoded += le(UInt32(a.kind)) + le(UInt32(a.bytes.count)) + pad(a.bytes) }
        }
        body += le(UInt32(0)) + le(UInt32(defs.count))
        for (i, n) in defs { body += le(i) + le(UInt32(n.utf8.count)) + pad(Array(n.utf8)) }
        defs.removeAll()
        body += le(UInt32(msgs.count)) + encoded
        return body
    }

    /// Runs the messages as one batch and returns the reply for the last one (or the batch's error).
    @discardableResult
    func run(_ msgs: [Message]) -> Reply {
        runPreEncoded(body(msgs))
    }

    /// Runs a pre-encoded MSG_BATCH body directly without encoding overhead.
    @discardableResult
    func runPreEncoded(_ body: [UInt8]) -> Reply {
        final class Box { var reply: Reply?; let done = DispatchSemaphore(value: 0) }
        let box = Box()
        let user = Unmanaged.passRetained(box).toOpaque()
        queue.sync {
            body.withUnsafeBufferPointer { b in
                msgexec_run(ctx, b.baseAddress, b.count, { user, err, reply, len in
                    let box = Unmanaged<Box>.fromOpaque(user!).takeRetainedValue()
                    box.reply = Reply(err: err, bytes: reply.map { Array(UnsafeBufferPointer(start: $0, count: len)) } ?? [])
                    box.done.signal()
                }, user)
            }
        }
        box.done.wait()
        return box.reply!
    }

    func run(_ m: Message) -> Reply { run([m]) }

    // MARK: encoding

    private func id(_ name: String) -> UInt32 {
        if let i = names[name] { return i }
        let i = nextName
        nextName += 1
        names[name] = i
        defs.append((i, name))
        return i
    }

    private func pad(_ b: [UInt8]) -> [UInt8] { b + [UInt8](repeating: 0, count: (4 - b.count % 4) % 4) }
}

private func le<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

extension MsgExecHarness {
    /// `+[NSString stringWithCString:encoding:]` (UTF-8), bound to a new handle.
    func string(_ s: String) -> UInt64 {
        let h = handle()
        let r = run(classMsg("NSString", "stringWithCString:encoding:", result: h, [.cstring(s), .u64(4)]))
        precondition(r.err == 0, "stringWithCString failed: \(r.error)")
        return h
    }

    /// The system default device, bound to a new handle.
    func device() -> UInt64 {
        let h = handle()
        let r = run(function("MTLCreateSystemDefaultDevice", result: h))
        precondition(r.err == 0, "MTLCreateSystemDefaultDevice failed: \(r.error)")
        return h
    }

    /// The length of the NSString behind `h`.
    func length(_ h: UInt64) -> UInt64? { run(msg(h, "length")).u64 }
}
