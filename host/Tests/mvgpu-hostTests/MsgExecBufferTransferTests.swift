import Metal
import XCTest

/// Verifies __mtlcpp_bufferWrite and __mtlcpp_bufferRead (used by Tier-2 host-backed buffers in
/// poc/mtlcpp to stream CPU data past the virtio-gpu shared-memory PCI BAR ceiling) and ensures
/// out-of-bounds, private-buffer, non-buffer, and invalid-blob requests are rejected.
final class MsgExecBufferTransferTests: XCTestCase {
    func testChunkedWriteComputeAndReadRoundTrip() throws {
        guard let devObj = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("no Metal device")
        }
        let h = MsgExecHarness()
        let dev = h.device()

        // 16 KiB staging blob streaming into a 64 KiB host-backed MTLBuffer in 4 chunks.
        let stageLen = 16 * 1024
        let totalLen = 64 * 1024
        guard let staging = devObj.makeBuffer(length: stageLen, options: .storageModeShared) else {
            XCTFail("failed to create staging buffer")
            return
        }
        h.registerBlob(1, staging)

        let hostBuf = h.handle()
        let alloc = h.run(h.msg(dev, "newBufferWithLength:options:", result: hostBuf, [
            .u64(UInt64(totalLen)),
            .u64(0),  // MTLResourceStorageModeShared
        ]))
        XCTAssertEqual(alloc.err, 0, alloc.error)
        XCTAssertEqual(alloc.present, true)

        // Write 4 distinct 16 KiB chunks via __mtlcpp_bufferWrite.
        let stagePtr = staging.contents().bindMemory(to: UInt32.self, capacity: stageLen / 4)
        for chunk in 0..<4 {
            let base = chunk * (stageLen / 4)
            for i in 0..<(stageLen / 4) {
                stagePtr[i] = UInt32(base + i) ^ 0xA5A5_1234
            }
            let r = h.run(h.function("__mtlcpp_bufferWrite", receiver: hostBuf, [
                .u32(1),
                .u64(UInt64(chunk * stageLen)),
                .u64(UInt64(stageLen)),
            ]))
            XCTAssertEqual(r.err, 0, "chunk \(chunk) write failed: \(r.error)")
        }

        // Clear staging buffer and read back in 4 chunks via __mtlcpp_bufferRead.
        for chunk in 0..<4 {
            memset(staging.contents(), 0, stageLen)
            let r = h.run(h.function("__mtlcpp_bufferRead", receiver: hostBuf, [
                .u32(1),
                .u64(UInt64(chunk * stageLen)),
                .u64(UInt64(stageLen)),
            ]))
            XCTAssertEqual(r.err, 0, "chunk \(chunk) read failed: \(r.error)")
            let base = chunk * (stageLen / 4)
            for i in 0..<(stageLen / 4) {
                let want = UInt32(base + i) ^ 0xA5A5_1234
                if stagePtr[i] != want {
                    XCTFail("mismatch at chunk \(chunk) index \(i): got \(stagePtr[i]), want \(want)")
                    return
                }
            }
        }
    }

    func testValidationRejectsOutOfBoundsPrivateAndWrongTypes() throws {
        guard let devObj = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("no Metal device")
        }
        let h = MsgExecHarness()
        let dev = h.device()

        let stageLen = 4096
        guard let staging = devObj.makeBuffer(length: stageLen, options: .storageModeShared) else {
            XCTFail("failed to create staging buffer")
            return
        }
        h.registerBlob(7, staging)

        let sharedBuf = h.handle()
        XCTAssertEqual(h.run(h.msg(dev, "newBufferWithLength:options:", result: sharedBuf, [
            .u64(8192), .u64(0),
        ])).err, 0)

        let privateBuf = h.handle()
        XCTAssertEqual(h.run(h.msg(dev, "newBufferWithLength:options:", result: privateBuf, [
            .u64(8192), .u64(2 << 4),  // MTLResourceStorageModePrivate
        ])).err, 0)

        let str = h.string("not-a-buffer")

        // 1. Out-of-bounds offset + length
        XCTAssertNotEqual(h.run(h.function("__mtlcpp_bufferWrite", receiver: sharedBuf, [
            .u32(7), .u64(6000), .u64(4096),
        ])).err, 0)

        // 2. Integer overflow in offset + length
        XCTAssertNotEqual(h.run(h.function("__mtlcpp_bufferRead", receiver: sharedBuf, [
            .u32(7), .u64(UInt64.max - 16), .u64(64),
        ])).err, 0)

        // 3. Length larger than staging blob
        XCTAssertNotEqual(h.run(h.function("__mtlcpp_bufferWrite", receiver: sharedBuf, [
            .u32(7), .u64(0), .u64(8192),
        ])).err, 0)

        // 4. Private MTLBuffer rejected (not CPU-accessible)
        XCTAssertNotEqual(h.run(h.function("__mtlcpp_bufferWrite", receiver: privateBuf, [
            .u32(7), .u64(0), .u64(64),
        ])).err, 0)
        XCTAssertNotEqual(h.run(h.function("__mtlcpp_bufferRead", receiver: privateBuf, [
            .u32(7), .u64(0), .u64(64),
        ])).err, 0)

        // 5. Non-buffer receiver rejected
        XCTAssertNotEqual(h.run(h.function("__mtlcpp_bufferWrite", receiver: str, [
            .u32(7), .u64(0), .u64(64),
        ])).err, 0)

        // 6. Unknown blob resource rejected
        XCTAssertNotEqual(h.run(h.function("__mtlcpp_bufferRead", receiver: sharedBuf, [
            .u32(999), .u64(0), .u64(64),
        ])).err, 0)

        // 7. Zero-length transfer within bounds succeeds
        XCTAssertEqual(h.run(h.function("__mtlcpp_bufferWrite", receiver: sharedBuf, [
            .u32(7), .u64(8192), .u64(0),
        ])).err, 0)
    }
}
