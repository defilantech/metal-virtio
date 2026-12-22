import Darwin
import ExecIPC
import Foundation
import XCTest

@testable import mvgpu_host

/// Tests for ExecIPC's single-syscall writev and 2-iov sendmsg paths (no GPU required).
final class ExecIPCTests: XCTestCase {
    func testWritevRoundTripSmallAndLargePayloads() throws {
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        defer { close(sv[0]); close(sv[1]) }
        var bufSize: Int32 = 256 << 10
        setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        let sizes = [0, 4, 64, 4096, 200_000]
        for (idx, sz) in sizes.enumerated() {
            let payload = Data((0..<sz).map { UInt8(($0 + idx * 17) & 0xff) })
            let sendDone = expectation(description: "send \(sz)")
            DispatchQueue.global().async {
                let rc = payload.withUnsafeBytes { raw in
                    exec_send(sv[0], UInt32(EXEC_MSG_BATCH), UInt64(idx + 1), raw.baseAddress, raw.count, -1)
                }
                XCTAssertEqual(rc, 0)
                sendDone.fulfill()
            }
            var type: UInt32 = 0, id: UInt64 = 0, len = 0
            var ptr: UnsafeMutableRawPointer?
            var fd: Int32 = -1
            let r = exec_recv(sv[1], &type, &id, &ptr, &len, &fd)
            wait(for: [sendDone], timeout: 5)
            XCTAssertEqual(r, 0)
            XCTAssertEqual(type, UInt32(EXEC_MSG_BATCH))
            XCTAssertEqual(id, UInt64(idx + 1))
            XCTAssertEqual(len, sz)
            XCTAssertEqual(fd, -1)
            let got = ptr.map { Data(bytes: $0, count: len) } ?? Data()
            free(ptr)
            XCTAssertEqual(got, payload)
        }
    }

    func testSendmsgPassesDescriptorWithPayload() throws {
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        defer { close(sv[0]); close(sv[1]) }

        let tmpPath = NSTemporaryDirectory() + "mvgpu-ipc-\(getpid())-\(UUID().uuidString)"
        let fd = open(tmpPath, O_RDWR | O_CREAT | O_EXCL, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        unlink(tmpPath)
        defer { if fd >= 0 { close(fd) } }
        let marker: [UInt8] = [0xDE, 0xAD, 0xBE, 0xEF]
        XCTAssertEqual(write(fd, marker, marker.count), marker.count)

        let payload = Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16])
        let rc = payload.withUnsafeBytes { raw in
            exec_send(sv[0], UInt32(EXEC_MSG_BLOB), 42, raw.baseAddress, raw.count, fd)
        }
        XCTAssertEqual(rc, 0)

        var type: UInt32 = 0, id: UInt64 = 0, len = 0
        var outPtr: UnsafeMutableRawPointer?
        var gotFD: Int32 = -1
        XCTAssertEqual(exec_recv(sv[1], &type, &id, &outPtr, &len, &gotFD), 0)
        defer { free(outPtr); if gotFD >= 0 { close(gotFD) } }
        XCTAssertEqual(type, UInt32(EXEC_MSG_BLOB))
        XCTAssertEqual(id, 42)
        XCTAssertEqual(len, payload.count)
        XCTAssertGreaterThanOrEqual(gotFD, 0)
        XCTAssertEqual(outPtr.map { Data(bytes: $0, count: len) }, payload)

        var readBack = [UInt8](repeating: 0, count: 4)
        XCTAssertEqual(pread(gotFD, &readBack, 4, 0), 4)
        XCTAssertEqual(readBack, marker)
    }

    func testSpawnRaisesSocketBuffers() throws {
        var sock: Int32 = -1
        var logFD: Int32 = -1
        var cenv: [UnsafeMutablePointer<CChar>?] = [nil]
        let pid = cenv.withUnsafeMutableBufferPointer { exec_spawn("/usr/bin/true", $0.baseAddress, &sock, &logFD) }
        XCTAssertGreaterThan(pid, 0)
        defer {
            if sock >= 0 { close(sock) }
            if logFD >= 0 { close(logFD) }
            var st: Int32 = 0
            while exec_reap(pid, &st) == 0 { usleep(1_000) }
        }
        var snd: Int32 = 0, rcv: Int32 = 0
        var slen = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(sock, SOL_SOCKET, SO_SNDBUF, &snd, &slen), 0)
        XCTAssertEqual(getsockopt(sock, SOL_SOCKET, SO_RCVBUF, &rcv, &slen), 0)
        XCTAssertGreaterThanOrEqual(snd, 256 << 10)
        XCTAssertGreaterThanOrEqual(rcv, 256 << 10)
    }
}

/// Tests for standby executor pre-warming and VIRTIO_GPU_F_BLOB_ALIGNMENT configuration (require Metal).
final class StandbyAndAlignmentTests: XCTestCase {
    private let q = DispatchQueue(label: "test.standby")

    private var realExecutor: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/mvgpu-exec").path
    }

    func testBlobAlignmentAdvertisedInConfiguration() throws {
        let gpu = try MetalVirtioGPU(shmSize: 2 << 30)
        defer { gpu.exec.reset() }
        let cfg = gpu.makeConfiguration()
        XCTAssertNotEqual(cfg.optionalFeatures.subset0 & VGPU.featBlobAlignment, 0)
        let data = try XCTUnwrap(cfg.deviceSpecificConfiguration?.configurationData)
        XCTAssertEqual(data.count, 20)
        var r = Reader(data)
        XCTAssertEqual(try r.u32(), 0)  // events_read
        XCTAssertEqual(try r.u32(), 0)  // events_clear
        XCTAssertEqual(try r.u32(), 0)  // num_scanouts
        XCTAssertEqual(try r.u32(), 1)  // num_capsets
        XCTAssertEqual(try r.u32(), UInt32(gpu.exec.pageSize))  // blob_alignment
    }

    func testPrewarmStandbyClaimedAndCleanedOnReset() throws {
        guard FileManager.default.isExecutableFile(atPath: realExecutor) else { throw XCTSkip("mvgpu-exec not built") }
        MetalExecutor.executorPathOverride = realExecutor
        defer { MetalExecutor.executorPathOverride = nil }

        let exec = try MetalExecutor()
        defer { exec.reset() }
        try exec.createContext(id: 1, capset: MV.capsetID, name: "a")

        q.sync { exec.prewarmStandby(deviceQueue: q) }
        usleep(150_000)

        let t0 = DispatchTime.now().uptimeNanoseconds
        let claimed = try XCTUnwrap(q.sync { exec.executorProcess(exec.context(1)!, deviceQueue: q) })
        let claimMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        XCTAssertEqual(claimed.ctxID, 1)
        XCTAssertLessThan(claimMs, 50.0, "claiming a pre-warmed standby should be near-instant")

        let dir = claimed.privateDir
        q.sync { exec.reset() }
        let end = Date().addingTimeInterval(3)
        while FileManager.default.fileExists(atPath: dir) && Date() < end { usleep(20_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir), "executor private directory leaked after reset")
    }
}
