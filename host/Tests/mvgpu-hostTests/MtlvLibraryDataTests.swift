import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// Tests for `MTLV_OP_LIBRARY_NEW_DATA` (AOT `.metallib` loading on the mtlv path) running against
/// real sandboxed `mvgpu-exec` processes.
final class MtlvLibraryDataTests: XCTestCase {
    private let q = DispatchQueue(label: "test.mtlv.libdata")
    private var page: Int { Int(getpagesize()) }
    private var execs: [MetalExecutor] = []

    override func setUpWithError() throws {
        MetalExecutor.executorPathOverride = try builtExecutorPath()
    }

    override func tearDown() {
        q.sync { for e in execs { e.reset() } }
        execs.removeAll()
        MetalExecutor.executorPathOverride = nil
    }

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    private func pad4(_ bytes: [UInt8]) -> [UInt8] {
        let rem = bytes.count % 4
        return rem == 0 ? bytes : bytes + [UInt8](repeating: 0, count: 4 - rem)
    }

    private func str(_ s: String) -> [UInt8] {
        let b = Array(s.utf8)
        return le32(UInt32(b.count)) + pad4(b)
    }

    private func make(_ tune: ((inout Limits) -> Void)? = nil) throws -> MetalExecutor {
        guard let dev = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        var l = Limits.defaults(for: dev)
        tune?(&l)
        let e = try MetalExecutor(limits: l)
        execs.append(e)
        try e.createContext(id: 1, capset: MV.capsetID, name: "libdata")
        try e.createResource(id: 100, size: page, owner: 1)
        try e.createResource(id: 101, size: 65536, owner: 1)
        e.context(1)!.statusRes = 100
        e.context(1)!.replyRes = 101
        return e
    }

    private func query(_ e: MetalExecutor, op: UInt32, seq: UInt32, _ body: [UInt8], timeout: Double = 20) -> (Int32, Data) {
        let payload = Data(le32(op) + le32(UInt32(12 + body.count)) + le32(seq) + body)
        let done = expectation(description: "query \(op)")
        q.async { e.query(e.context(1)!, payload: payload, deviceQueue: self.q) { done.fulfill() } }
        wait(for: [done], timeout: timeout)
        let ptr = e.resource(101)!.ptr
        let err = Int32(littleEndian: ptr.load(fromByteOffset: 4, as: Int32.self))
        let len = Int(UInt32(littleEndian: ptr.load(fromByteOffset: 8, as: UInt32.self)))
        let data = len > 0 ? Data(bytes: ptr + 16, count: min(len, 65536 - 16)) : Data()
        return (err, data)
    }

    func testMalformedAndEmptyLibraryDataAreRefused() throws {
        let e = try make()
        // Empty payload (data_len == 0)
        let (errEmpty, _) = query(e, op: MV.opLibraryNewData, seq: 1, le32(1) + le32(0))
        XCTAssertEqual(errEmpty, -1)

        // Declared data_len exceeds payload size
        let (errShort, _) = query(e, op: MV.opLibraryNewData, seq: 2, le32(1) + le32(64) + [1, 2, 3, 4])
        XCTAssertEqual(errShort, -1)

        // Invalid garbage bytes (not a metallib) must fail cleanly without crashing executor
        let garbage = Array("not-a-valid-metallib-binary".utf8)
        let (errGarbage, _) = query(e, op: MV.opLibraryNewData, seq: 3, le32(1) + le32(UInt32(garbage.count)) + pad4(garbage))
        XCTAssertEqual(errGarbage, -1)

        // Executor remains alive and serves subsequent queries
        let (errMem, memData) = query(e, op: MV.opMemoryInfo, seq: 4, [])
        XCTAssertEqual(errMem, 0)
        XCTAssertGreaterThanOrEqual(memData.count, 16)
    }

    func testDynamicLibraryDataIsRefused() throws {
        guard let dev = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let opts = MTLCompileOptions()
        opts.libraryType = .dynamic
        opts.installName = "@executable_path/test_dyn.metallib"
        let src = "kernel void dyn_k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i; }"
        let compiled = try dev.makeLibrary(source: src, options: opts)
        let dynLib = try dev.makeDynamicLibrary(library: compiled)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mvgpu-dyn-\(getpid())-\(UUID().uuidString).metallib")
        try dynLib.serialize(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let raw = Array(try Data(contentsOf: tmp))

        let e = try make()
        let (err, msgData) = query(e, op: MV.opLibraryNewData, seq: 1, le32(1) + le32(UInt32(raw.count)) + pad4(raw))
        XCTAssertEqual(err, -1, "dynamic library must be refused by MTLV_OP_LIBRARY_NEW_DATA")
        let msg = String(decoding: msgData.prefix { $0 != 0 }, as: UTF8.self)
        XCTAssertTrue(msg.contains("executable metallib"), "unexpected error message: \(msg)")
    }

    func testValidExecutableMetallibLoadsAndListsFunctions() throws {
        let metallibPath = "/System/Library/Frameworks/Metal.framework/Versions/A/Resources/default.metallib"
        guard FileManager.default.fileExists(atPath: metallibPath) else {
            throw XCTSkip("system default.metallib unavailable")
        }
        let raw = Array(try Data(contentsOf: URL(fileURLWithPath: metallibPath)))
        let e = try make()

        let (errLoad, loadData) = query(e, op: MV.opLibraryNewData, seq: 1, le32(1) + le32(UInt32(raw.count)) + pad4(raw))
        XCTAssertEqual(errLoad, 0, "valid metallib failed to load: \(String(decoding: loadData, as: UTF8.self))")

        let (errNames, namesData) = query(e, op: MV.opLibraryNames, seq: 2, le32(1))
        XCTAssertEqual(errNames, 0)
        let names = namesData.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.filter { !$0.isEmpty }
        XCTAssertFalse(names.isEmpty, "expected at least one function name in loaded metallib")

        // Creating a compute pipeline for a non-existent function must still report a clean error.
        let (errMissing, _) = query(e, op: MV.opPipelineNew, seq: 3, le32(1) + le32(1) + le32(0) + str("__mvgpu_no_such_fn__"))
        XCTAssertEqual(errMissing, -1)

        // Free the loaded library cleanly.
        let (errFree, _) = query(e, op: MV.opObjectFree, seq: 4, le32(1) + le32(1))
        XCTAssertEqual(errFree, 0)
    }

    func testLibraryNewDataEnforcesObjectLimit() throws {
        let metallibPath = "/System/Library/Frameworks/Metal.framework/Versions/A/Resources/default.metallib"
        guard FileManager.default.fileExists(atPath: metallibPath) else {
            throw XCTSkip("system default.metallib unavailable")
        }
        let raw = Array(try Data(contentsOf: URL(fileURLWithPath: metallibPath)))
        let e = try make { $0.maxObjectsPerContext = 1 }

        let (err1, _) = query(e, op: MV.opLibraryNewData, seq: 1, le32(1) + le32(UInt32(raw.count)) + pad4(raw))
        XCTAssertEqual(err1, 0)
        let (err2, msgData) = query(e, op: MV.opLibraryNewData, seq: 2, le32(2) + le32(UInt32(raw.count)) + pad4(raw))
        XCTAssertEqual(err2, -1)
        let msg = String(decoding: msgData.prefix { $0 != 0 }, as: UTF8.self)
        XCTAssertTrue(msg.contains("object limit"), "expected object limit error, got: \(msg)")
    }
}
