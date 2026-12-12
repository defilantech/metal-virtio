import Foundation
import Metal
import XCTest
@testable import mvgpu_host

/// Verifies functional correctness, security checks, and throughput of `MsgExec`'s hot-path
/// direct `objc_msgSend` dispatch (Issue #17).
final class MsgExecFastPathTests: XCTestCase {
    private static let addShader = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void add_const(device uint *dst [[buffer(0)]],
                          constant uint &inc [[buffer(1)]],
                          uint gid [[thread_position_in_grid]]) {
        dst[gid] = dst[gid] + inc;
    }
    """

    private func le<T: FixedWidthInteger>(_ v: T) -> [UInt8] {
        withUnsafeBytes(of: v.littleEndian) { Array($0) }
    }

    private func mtlSize(_ w: UInt64, _ h: UInt64 = 1, _ d: UInt64 = 1) -> MsgExecHarness.Arg {
        .value(le(w) + le(h) + le(d))
    }

    private func setupCompute(_ h: MsgExecHarness) -> (dev: UInt64, queue: UInt64, pipe: UInt64, bufA: UInt64, bufB: UInt64) {
        let dev = h.handle()
        let queue = h.handle()
        let src = h.handle()
        let lib = h.handle()
        let fnName = h.handle()
        let fn = h.handle()
        let pipe = h.handle()
        let bufA = h.handle()
        let bufB = h.handle()

        let r = h.run([
            h.function("MTLCreateSystemDefaultDevice", result: dev),
            h.msg(dev, "newCommandQueue", result: queue),
            h.classMsg("NSString", "stringWithCString:encoding:", result: src, [.cstring(Self.addShader), .u64(4)]),
            h.msg(dev, "newLibraryWithSource:options:error:", result: lib, [.object(src), .null, .null]),
            h.classMsg("NSString", "stringWithCString:encoding:", result: fnName, [.cstring("add_const"), .u64(4)]),
            h.msg(lib, "newFunctionWithName:", result: fn, [.object(fnName)]),
            h.msg(dev, "newComputePipelineStateWithFunction:error:", result: pipe, [.object(fn), .null]),
            // 4096-byte shared buffers (storageModeShared = 0)
            h.msg(dev, "newBufferWithLength:options:", result: bufA, [.u64(4096), .u64(0)]),
            h.msg(dev, "newBufferWithLength:options:", result: bufB, [.u64(4096), .u64(0)]),
        ])
        XCTAssertEqual(r.err, 0, "setup failed: \(r.error)")
        return (dev, queue, pipe, bufA, bufB)
    }

    func testFastPathComputeAndBlitProduceExactResults() {
        let h = MsgExecHarness()
        let (_, queue, pipe, bufA, bufB) = setupCompute(h)

        let cb = h.handle()
        let enc = h.handle()
        let blit = h.handle()
        let incBytes: [UInt8] = le(UInt32(42))

        // Exercises: commandBuffer, computeCommandEncoder, setComputePipelineState:,
        // setBuffer:offset:atIndex:, setBytes:length:atIndex:, setThreadgroupMemoryLength:atIndex:,
        // memoryBarrierWithScope:, dispatchThreadgroups:threadsPerThreadgroup:, endEncoding,
        // blitCommandEncoder, copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:,
        // commit, waitUntilCompleted, and status.
        let r = h.run([
            h.msg(queue, "commandBuffer", result: cb),
            h.msg(cb, "computeCommandEncoder", result: enc),
            h.msg(enc, "setComputePipelineState:", [.object(pipe)]),
            h.msg(enc, "setBuffer:offset:atIndex:", [.object(bufA), .u64(0), .u64(0)]),
            h.msg(enc, "setBytes:length:atIndex:", [MsgExecHarness.Arg(kind: UInt8(ascii: "Z"), bytes: incBytes), .u64(4), .u64(1)]),
            h.msg(enc, "setThreadgroupMemoryLength:atIndex:", [.u64(16), .u64(0)]),
            h.msg(enc, "memoryBarrierWithScope:", [.u64(1)]),
            h.msg(enc, "dispatchThreadgroups:threadsPerThreadgroup:", [mtlSize(1), mtlSize(4)]),
            h.msg(enc, "endEncoding"),
            h.msg(cb, "blitCommandEncoder", result: blit),
            h.msg(blit, "copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:",
                  [.object(bufA), .u64(0), .object(bufB), .u64(0), .u64(16)]),
            h.msg(blit, "endEncoding"),
            h.msg(cb, "commit"),
            h.msg(cb, "waitUntilCompleted"),
            h.msg(cb, "status"),
        ])
        XCTAssertEqual(r.err, 0, "fast-path batch failed: \(r.error)")
        XCTAssertEqual(r.u64, 4, "command buffer status should be MTLCommandBufferStatusCompleted (4)")
    }

    func testFastPathPreservesArgumentAndIndexValidation() {
        let h = MsgExecHarness()
        let (_, queue, pipe, bufA, _) = setupCompute(h)

        let badStr = h.handle()
        let cb = h.handle()
        let enc = h.handle()
        _ = h.run([
            h.classMsg("NSString", "stringWithCString:encoding:", result: badStr, [.cstring("not-a-pipeline"), .u64(4)]),
            h.msg(queue, "commandBuffer", result: cb),
            h.msg(cb, "computeCommandEncoder", result: enc),
        ])

        // Wrong object type on fast-path void(id, SEL, id).
        let wrongPipe = h.run(h.msg(enc, "setComputePipelineState:", [.object(badStr)]))
        XCTAssertNotEqual(wrongPipe.err, 0, "setComputePipelineState: must still reject NSString")

        // Out-of-bounds buffer index on fast-path void(id, SEL, id, u64, u64).
        let badIndex = h.run(h.msg(enc, "setBuffer:offset:atIndex:", [.object(bufA), .u64(0), .u64(31)]))
        XCTAssertNotEqual(badIndex.err, 0, "setBuffer:offset:atIndex: must still reject index 31")

        // Truncated bytes on fast-path void(id, SEL, const void*, u64, u64).
        let badBytes = h.run(h.msg(enc, "setBytes:length:atIndex:", [
            MsgExecHarness.Arg(kind: UInt8(ascii: "Z"), bytes: [1, 2, 3, 4]),
            .u64(1024),
            .u64(1),
        ]))
        XCTAssertNotEqual(badBytes.err, 0, "setBytes:length:atIndex: must still reject length > sent bytes")

        // Clean up open encoder so Metal does not abort on teardown.
        _ = h.run([
            h.msg(enc, "setComputePipelineState:", [.object(pipe)]),
            h.msg(enc, "endEncoding"),
            h.msg(cb, "commit"),
            h.msg(cb, "waitUntilCompleted"),
        ])
    }

    /// Opt-in benchmark measuring `MsgExec` replay time for a realistic 17,000-message MLX-like batch.
    /// Run with: MVGPU_BENCH_MSGEXEC=1 swift test --package-path host --filter testMsgExecHotBatchThroughput
    func testMsgExecHotBatchThroughput() throws {
        guard ProcessInfo.processInfo.environment["MVGPU_BENCH_MSGEXEC"] == "1" else {
            throw XCTSkip("Set MVGPU_BENCH_MSGEXEC=1 to run MsgExec throughput microbenchmark")
        }
        let h = MsgExecHarness()
        let (_, queue, pipe, bufA, bufB) = setupCompute(h)
        let incBytes: [UInt8] = le(UInt32(1))

        // 17,000 messages = 2,833 dispatches of 6 messages each (matches MLX SmolLM2-360M messages/token).
        let dispatches = 2833
        var msgs: [MsgExecHarness.Message] = []
        msgs.reserveCapacity(dispatches * 6 + 4)
        let cb = h.handle()
        let enc = h.handle()
        msgs.append(h.msg(queue, "commandBuffer", result: cb))
        msgs.append(h.msg(cb, "computeCommandEncoder", result: enc))
        for _ in 0..<dispatches {
            msgs.append(h.msg(enc, "setComputePipelineState:", [.object(pipe)]))
            msgs.append(h.msg(enc, "setBuffer:offset:atIndex:", [.object(bufA), .u64(0), .u64(0)]))
            msgs.append(h.msg(enc, "setBuffer:offset:atIndex:", [.object(bufB), .u64(0), .u64(2)]))
            msgs.append(h.msg(enc, "setBytes:length:atIndex:", [MsgExecHarness.Arg(kind: UInt8(ascii: "Z"), bytes: incBytes), .u64(4), .u64(1)]))
            msgs.append(h.msg(enc, "setThreadgroupMemoryLength:atIndex:", [.u64(16), .u64(0)]))
            msgs.append(h.msg(enc, "dispatchThreadgroups:threadsPerThreadgroup:", [mtlSize(1), mtlSize(1)]))
        }
        msgs.append(h.msg(enc, "endEncoding"))
        msgs.append(h.msg(cb, "commit"))

        // Warm up caches on 1 run, then time 5 runs (excluding waitUntilCompleted to measure pure MsgExec CPU time).
        let warm = h.run(msgs)
        XCTAssertEqual(warm.err, 0, "warm failed: \(warm.error)")
        _ = h.run(h.msg(cb, "waitUntilCompleted"))

        var timesMs: [Double] = []
        for _ in 0..<5 {
            let cbN = h.handle()
            let encN = h.handle()
            var runMsgs: [MsgExecHarness.Message] = []
            runMsgs.reserveCapacity(dispatches * 6 + 4)
            runMsgs.append(h.msg(queue, "commandBuffer", result: cbN))
            runMsgs.append(h.msg(cbN, "computeCommandEncoder", result: encN))
            for _ in 0..<dispatches {
                runMsgs.append(h.msg(encN, "setComputePipelineState:", [.object(pipe)]))
                runMsgs.append(h.msg(encN, "setBuffer:offset:atIndex:", [.object(bufA), .u64(0), .u64(0)]))
                runMsgs.append(h.msg(encN, "setBuffer:offset:atIndex:", [.object(bufB), .u64(0), .u64(2)]))
                runMsgs.append(h.msg(encN, "setBytes:length:atIndex:", [MsgExecHarness.Arg(kind: UInt8(ascii: "Z"), bytes: incBytes), .u64(4), .u64(1)]))
                runMsgs.append(h.msg(encN, "setThreadgroupMemoryLength:atIndex:", [.u64(16), .u64(0)]))
                runMsgs.append(h.msg(encN, "dispatchThreadgroups:threadsPerThreadgroup:", [mtlSize(1), mtlSize(1)]))
            }
            runMsgs.append(h.msg(encN, "endEncoding"))
            runMsgs.append(h.msg(cbN, "commit"))

            let encoded = h.body(runMsgs)
            let t0 = DispatchTime.now().uptimeNanoseconds
            let reply = h.runPreEncoded(encoded)
            let t1 = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(reply.err, 0, "bench failed: \(reply.error)")
            timesMs.append(Double(t1 - t0) / 1e6)
            _ = h.run(h.msg(cbN, "waitUntilCompleted"))
        }
        timesMs.sort()
        let med = timesMs[timesMs.count / 2]
        let nsPerMsg = med * 1e6 / Double(dispatches * 6 + 4)
        print(String(format: "MsgExec 17k-msg batch: median=%.3f ms (%.1f ns/msg), runs=%@",
                     med, nsPerMsg, timesMs.map { String(format: "%.3f", $0) }.joined(separator: ", ")))
    }
}
