import XCTest
@testable import mvgpu_host

/// Verifies best-effort mlock pinning of non-mappable GPU-only weight blobs (#6).
final class WeightBlobPinningTests: XCTestCase {
    func testNonMappableBlobIsPinnedWhenEnabled() throws {
        var lim = Limits(maxBlobBytes: 64 << 20)
        lim.pinWeightBlobs = true
        let exec = try MetalExecutor(limits: lim)
        try exec.createContext(id: 1, capset: MV.capsetID, name: "pin-test")

        let sz = exec.pageSize * 4
        do {
            try exec.createResource(id: 10, size: sz, owner: 1, mappable: false)
            let weight = try XCTUnwrap(exec.resource(10))
            XCTAssertTrue(weight.pinned, "non-mappable weight blob should be mlock'd when pinWeightBlobs is enabled")
            XCTAssertEqual(exec.stats.bytesPinned, sz)

            // Guest-mappable shared blobs stay unpinned.
            try exec.createResource(id: 11, size: sz, owner: 1, mappable: true)
            let shared = try XCTUnwrap(exec.resource(11))
            XCTAssertFalse(shared.pinned, "guest-mappable shared blob should not be mlock'd")
            XCTAssertEqual(exec.stats.bytesPinned, sz)

            // Removing resources drops table entries; deinit releases leases and munlocks cleanly.
            _ = exec.removeResource(10)
            _ = exec.removeResource(11)
        }
        XCTAssertEqual(exec.blobBytes, 0)
    }

    func testNonMappableBlobIsNotPinnedWhenDisabled() throws {
        var lim = Limits(maxBlobBytes: 64 << 20)
        lim.pinWeightBlobs = false
        let exec = try MetalExecutor(limits: lim)
        try exec.createContext(id: 1, capset: MV.capsetID, name: "nopin-test")

        let sz = exec.pageSize * 4
        try exec.createResource(id: 20, size: sz, owner: 1, mappable: false)
        let weight = try XCTUnwrap(exec.resource(20))
        XCTAssertFalse(weight.pinned, "pinWeightBlobs=false must not mlock non-mappable blobs")
        XCTAssertEqual(exec.stats.bytesPinned, 0)
    }
}
