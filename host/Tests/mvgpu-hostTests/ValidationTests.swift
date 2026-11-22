import Foundation
import XCTest

@testable import mvgpu_host

/// Release Metal does not range-check its arguments, and Swift traps on arithmetic overflow, so every
/// guest-chosen value must be checked before it reaches Metal or an addition. A bad value fails the
/// command buffer; it must never crash or corrupt the device's process.
final class ValidationTests: DeviceTestCase {
    // MARK: threadgroup memory (setThreadgroupMemoryLength writes at an index-scaled offset unchecked)

    func testThreadgroupMemoryAtAValidIndexIsAccepted() {
        let (_, err, msg) = submitAsB([record(MV.opEncCompute, le32(0)), record(MV.opSetTGMem, le32(0) + le32(16)),
                                       record(MV.opEncEnd)])
        XCTAssertEqual(err, 0, msg)
    }

    func testThreadgroupMemoryIndexPastTheLimitIsRejected() {
        let (_, err, _) = submitAsB([record(MV.opEncCompute, le32(0)), record(MV.opSetTGMem, le32(31) + le32(16)),
                                     record(MV.opEncEnd)])
        XCTAssertEqual(err, -1, "index 31 reached Metal")
    }

    func testThreadgroupMemoryLengthNotAMultipleOf16IsRejected() {
        let (_, err, _) = submitAsB([record(MV.opEncCompute, le32(0)), record(MV.opSetTGMem, le32(0) + le32(8)),
                                     record(MV.opEncEnd)])
        XCTAssertEqual(err, -1, "length 8 reached Metal")
    }

    // MARK: offsets and sizes that overflow UInt64

    func testBlitCopySourceOffsetOverflowIsRejected() {
        let (_, err, _) = submitAsB([record(MV.opEncBlit), blitCopy(bSrc, bDst, srcOff: .max, 1), record(MV.opEncEnd)])
        XCTAssertEqual(err, -1)
        XCTAssertEqual(bytes(bDst), [UInt8](repeating: 0x00, count: 64))
    }

    func testBlitCopyDestinationOffsetOverflowIsRejected() {
        let (_, err, _) = submitAsB([record(MV.opEncBlit), blitCopy(bSrc, bDst, dstOff: .max - 10, 64), record(MV.opEncEnd)])
        XCTAssertEqual(err, -1)
    }

    func testBlitCopySizeOverflowIsRejected() {
        let (_, err, _) = submitAsB([record(MV.opEncBlit), blitCopy(bSrc, bDst, srcOff: 16, .max), record(MV.opEncEnd)])
        XCTAssertEqual(err, -1)
    }

    func testBlitFillOffsetOverflowIsRejected() {
        let fill = record(MV.opBlitFill, le32(bDst) + le32(0x11) + le64(.max) + le64(1))
        let (_, err, _) = submitAsB([record(MV.opEncBlit), fill, record(MV.opEncEnd)])
        XCTAssertEqual(err, -1)
    }

    func testBlitFillWithinTheBufferStillWorks() {
        let fill = record(MV.opBlitFill, le32(bDst) + le32(0x11) + le64(0) + le64(64))
        let (_, err, msg) = submitAsB([record(MV.opEncBlit), fill, record(MV.opEncEnd)])
        XCTAssertEqual(err, 0, msg)
        XCTAssertEqual(bytes(bDst), [UInt8](repeating: 0x11, count: 64))
    }

    // MARK: threads per threadgroup (the product of three guest values)

    func testDispatchThreadsOverflowIsRejected() throws {
        try addPipelineForB()
        let tg = le32(1) + le32(1) + le32(1)
        let tp = le32(0xFFFF_FFFF) + le32(0xFFFF_FFFF) + le32(1)
        let (_, err, _) = submitAsB([record(MV.opEncCompute, le32(0)), record(MV.opSetPipeline, le32(1)),
                                     record(MV.opDispatch, tg + tp), record(MV.opEncEnd)])
        XCTAssertEqual(err, -1)
    }

    func testDispatchWithinLimitsStillWorks() throws {
        try addPipelineForB()
        let bind = record(MV.opSetBuffer, le32(0) + le32(bDst) + le64(0))
        let tg = le32(1) + le32(1) + le32(1)
        let tp = le32(16) + le32(1) + le32(1)
        let (_, err, msg) = submitAsB([record(MV.opEncCompute, le32(0)), record(MV.opSetPipeline, le32(1)), bind,
                                       record(MV.opDispatch, tg + tp), record(MV.opEncEnd)])
        XCTAssertEqual(err, 0, msg)
        XCTAssertEqual(bytes(bDst, 8), [0, 0, 0, 0, 1, 0, 0, 0])
    }
}
