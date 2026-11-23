import Foundation
import XCTest

@testable import mvgpu_host

/// mtlv runs every context's shaders in the device's own process, in one GPU address space, so a shader can
/// forge a pointer into another mtlv context's buffers. Until mtlv runs in per-context executors too, the
/// device takes one mtlv tenant at a time unless the operator opts in (--allow-shared-mtlv). metal-cpp
/// contexts run in their own executor processes and are not limited.
final class TenancyTests: XCTestCase {
    private let q = DispatchQueue(label: "test.device")

    private func make(allowShared: Bool = false) throws -> MetalExecutor {
        let e = try MetalExecutor(allowSharedMtlv: allowShared)
        for (ctx, status) in [(UInt32(1), UInt32(11)), (2, 21), (3, 31)] {
            try e.createContext(id: ctx, capset: MV.capsetID, name: "c\(ctx)")
            try e.createResource(id: status, size: e.pageSize, owner: ctx)
            e.context(ctx)!.statusRes = status
        }
        return e
    }

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    /// An empty mtlv command buffer (CB_BEGIN only) from `ctx`; returns its status (err, message).
    private func submit(_ e: MetalExecutor, _ ctx: UInt32) -> (Int32, String) {
        let payload = Data(le32(MV.opCBBegin) + le32(16) + le32(5) + le32(0))
        let done = expectation(description: "done \(ctx)")
        e.submitCommandBuffer(e.context(ctx)!, payload: payload, deviceQueue: q) { done.fulfill() }
        wait(for: [done], timeout: 10)
        let p = e.resource(ctx * 10 + 1)!.ptr
        let err = Int32(littleEndian: p.load(fromByteOffset: 4, as: Int32.self))
        return (err, String(cString: (p + 8).assumingMemoryBound(to: CChar.self)))
    }

    /// Marks `ctx` as a metal-cpp context the way its first MSG_BATCH would.
    private func useMetalCpp(_ e: MetalExecutor, _ ctx: UInt32) throws {
        try e.claim(e.context(ctx)!, .metalCpp)
    }

    func testSecondMtlvContextIsRefused() throws {
        let e = try make()
        XCTAssertEqual(submit(e, 1).0, 0)
        let (err, msg) = submit(e, 2)
        XCTAssertEqual(err, -1, "a second mtlv tenant ran")
        XCTAssertTrue(msg.contains("another context already uses the mtlv path"), msg)
        XCTAssertEqual(submit(e, 1).0, 0, "the first tenant keeps working")
    }

    func testMtlvFreesUpWhenTheFirstContextIsDestroyed() throws {
        let e = try make()
        XCTAssertEqual(submit(e, 1).0, 0)
        e.destroyContext(1)
        XCTAssertEqual(submit(e, 2).0, 0)
    }

    func testMetalCppContextsAreUnaffected() throws {
        let e = try make()
        XCTAssertEqual(submit(e, 1).0, 0)
        XCTAssertNoThrow(try useMetalCpp(e, 2))
        XCTAssertNoThrow(try useMetalCpp(e, 3))
    }

    func testContextCannotSwitchPaths() throws {
        let e = try make()
        try useMetalCpp(e, 2)
        let (err, msg) = submit(e, 2)
        XCTAssertEqual(err, -1, "a metal-cpp context ran an mtlv command buffer")
        XCTAssertTrue(msg.contains("path"), msg)
        XCTAssertThrowsError(try e.claim(e.context(2)!, .mtlv), "a metal-cpp context claimed mtlv")
    }

    func testOptInAllowsSharing() throws {
        let e = try make(allowShared: true)
        XCTAssertEqual(submit(e, 1).0, 0)
        XCTAssertEqual(submit(e, 2).0, 0)
        XCTAssertEqual(submit(e, 3).0, 0)
    }
}
