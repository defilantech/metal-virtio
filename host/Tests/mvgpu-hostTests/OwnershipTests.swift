import Foundation
import XCTest

@testable import mvgpu_host

/// A guest names blobs by number, and may only use its own: a command buffer from one context must not
/// read, write or bind a buffer another context created. Runs on the host's own Metal device, no VM.
final class OwnershipTests: DeviceTestCase {
    func testCopyBetweenOwnBuffersSucceeds() {
        let (seq, err, msg) = submitAsB([record(MV.opEncBlit), blitCopy(bSrc, bDst, 64), record(MV.opEncEnd)])
        XCTAssertEqual(seq, 7)
        XCTAssertEqual(err, 0, msg)
        XCTAssertEqual(bytes(bDst), [UInt8](repeating: 0xCD, count: 64))
    }

    func testBlitCopyFromAnotherContextsBufferIsRejected() {
        let (seq, err, msg) = submitAsB([record(MV.opEncBlit), blitCopy(aBuf, bDst, 64), record(MV.opEncEnd)])
        XCTAssertEqual(seq, 7)
        XCTAssertEqual(err, -1, "B read A's buffer")
        XCTAssertTrue(msg.contains("not this context's"), msg)
        XCTAssertEqual(bytes(bDst), [UInt8](repeating: 0x00, count: 64))
    }

    func testBlitCopyIntoAnotherContextsBufferIsRejected() {
        let (_, err, msg) = submitAsB([record(MV.opEncBlit), blitCopy(bSrc, aBuf, 64), record(MV.opEncEnd)])
        XCTAssertEqual(err, -1, "B wrote A's buffer")
        XCTAssertTrue(msg.contains("not this context's"), msg)
        XCTAssertEqual(bytes(aBuf), [UInt8](repeating: 0xAB, count: 64))
    }

    func testBlitFillOnAnotherContextsBufferIsRejected() {
        let fillA = record(MV.opBlitFill, le32(aBuf) + le32(0x11) + le64(0) + le64(64))
        let (_, err, msg) = submitAsB([record(MV.opEncBlit), fillA, record(MV.opEncEnd)])
        XCTAssertEqual(err, -1, "B filled A's buffer")
        XCTAssertTrue(msg.contains("not this context's"), msg)
        XCTAssertEqual(bytes(aBuf), [UInt8](repeating: 0xAB, count: 64))
    }

    func testSetBufferWithAnotherContextsBufferIsRejected() {
        let bindA = record(MV.opSetBuffer, le32(0) + le32(aBuf) + le64(0))
        let (_, err, msg) = submitAsB([record(MV.opEncCompute, le32(0)), bindA, record(MV.opEncEnd)])
        XCTAssertEqual(err, -1, "B bound A's buffer")
        XCTAssertTrue(msg.contains("not this context's"), msg)
    }
}
