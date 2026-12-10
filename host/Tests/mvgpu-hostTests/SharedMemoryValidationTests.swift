import Foundation
import XCTest

@testable import mvgpu_host

/// The shared-memory region becomes a PCI BAR in the guest's 64-bit MMIO window (16 GiB starting at
/// guest RAM + 2 GiB). Regions that can't map either stop the VM right after start (EFI boot, > 8 GiB)
/// or leave virtio-gpu without host-visible memory with no error (direct boot), so they must be refused
/// before boot with a message naming the sizes that work.
final class SharedMemoryValidationTests: XCTestCase {
    private let gib: UInt64 = 1 << 30

    private func assertThrowsContaining(_ expectedSubstrings: [String], _ body: () throws -> Void) {
        do {
            try body()
            XCTFail("expected validation error")
        } catch {
            let msg = "\(error)"
            for sub in expectedSubstrings {
                XCTAssertTrue(msg.contains(sub), "error '\(msg)' did not contain '\(sub)'")
            }
        }
    }

    func testEFIBootAcceptsWorkingSizes() throws {
        for shm in [0, 1, 2, 4, 8] as [UInt64] {
            for mem in [2, 8, 12, 14, 16, 30] as [UInt64] {
                try MetalVirtioGPU.validateSharedMemory(shmBytes: shm * gib, memoryBytes: mem * gib, efiBoot: true)
            }
        }
    }

    func testEFIBootRejectsOverEightGiBAndNonPowerOfTwo() {
        for (shmBytes, memGiB) in [
            (3 * gib, UInt64(12)),
            (9 * gib, UInt64(14)),
            (16 * gib, UInt64(14)),
            (16 * gib, UInt64(30)),
            (32 * gib, UInt64(30)),
            (512 << 20, UInt64(12)),
        ] {
            assertThrowsContaining(["1, 2, 4 or 8 GiB"]) {
                try MetalVirtioGPU.validateSharedMemory(shmBytes: shmBytes, memoryBytes: memGiB * gib, efiBoot: true)
            }
        }
    }

    func testDirectBootAcceptsOneThroughEightGiBWithAnyMemory() throws {
        for shm in [0, 1, 2, 4, 8] as [UInt64] {
            for mem in [2, 8, 12, 14, 15, 16, 30, 48] as [UInt64] {
                try MetalVirtioGPU.validateSharedMemory(shmBytes: shm * gib, memoryBytes: mem * gib, efiBoot: false)
            }
        }
    }

    func testDirectBootAcceptsSixteenGiBWithAlignedWindow() throws {
        for mem in [14, 30, 46, 62] as [UInt64] {
            try MetalVirtioGPU.validateSharedMemory(shmBytes: 16 * gib, memoryBytes: mem * gib, efiBoot: false)
        }
    }

    func testDirectBootRejectsSixteenGiBWithUnalignedWindow() {
        for memBytes in [
            2 * gib,
            8 * gib,
            12 * gib,
            15 * gib,
            16 * gib,
            32 * gib,
            48 * gib,
            14 * gib + (512 << 20),
        ] {
            assertThrowsContaining(["14G, 30G, 46G", "1, 2, 4 or 8 GiB"]) {
                try MetalVirtioGPU.validateSharedMemory(shmBytes: 16 * gib, memoryBytes: memBytes, efiBoot: false)
            }
        }
    }

    func testDirectBootRejectsInvalidSizes() {
        for shmBytes in [3 * gib, 9 * gib, 32 * gib, 512 << 20] {
            assertThrowsContaining(["1, 2, 4, 8 or 16 GiB"]) {
                try MetalVirtioGPU.validateSharedMemory(shmBytes: shmBytes, memoryBytes: 30 * gib, efiBoot: false)
            }
        }
    }

    func testAllowDisabledFalseRejectsZero() {
        assertThrowsContaining(["1, 2, 4 or 8 GiB"]) {
            try MetalVirtioGPU.validateSharedMemory(shmBytes: 0, memoryBytes: 12 * gib, efiBoot: true, allowDisabled: false)
        }
        assertThrowsContaining(["1, 2, 4, 8 or 16 GiB"]) {
            try MetalVirtioGPU.validateSharedMemory(shmBytes: 0, memoryBytes: 12 * gib, efiBoot: false, allowDisabled: false)
        }
    }

    func testRunOptionsDefaultShmFitsEFIBoot() throws {
        let opts = RunOptions()
        XCTAssertEqual(opts.shmGB, 8)
        try MetalVirtioGPU.validateSharedMemory(shmBytes: opts.shmGB * gib, memoryBytes: opts.memGB * gib, efiBoot: true)
    }
}
