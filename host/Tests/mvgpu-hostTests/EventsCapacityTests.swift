import XCTest

@testable import mvgpu_host

/// The events blob's capacity goes to the executor as a UInt32; a blob over 4 GiB must clamp, not trap.
final class EventsCapacityTests: XCTestCase {
    func testEventsCapacityClampsBlobsOver4GiB() {
        XCTAssertEqual(MetalExecutor.eventsCapacity(blobSize: 8192), 8176)
        XCTAssertEqual(MetalExecutor.eventsCapacity(blobSize: 5 << 30), UInt32.max)
    }
}
