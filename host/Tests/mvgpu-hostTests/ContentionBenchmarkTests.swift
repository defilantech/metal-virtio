import Foundation
import Metal
import XCTest
@testable import mvgpu_host

/// Opt-in hardware contention benchmark comparing two isolated sandboxed `mvgpu-exec` contexts
/// (interactive Context A vs. noisy-neighbor Context B) under unshaped (`nil`) and shaped
/// (`maxActiveCommandBuffersPerContext = 1` / `2`) host scheduling.
///
/// Run with:
///   MVGPU_BENCH_CONTENTION=1 swift test --package-path host --filter ContentionBenchmarkTests
/// Optional env vars:
///   MVGPU_BENCH_SAMPLES=120
///   MVGPU_BENCH_A_ITERS=<uint32>   (reuse exact calibrated iteration count from native baseline)
///   MVGPU_BENCH_B5_ITERS=<uint32>
///   MVGPU_BENCH_B25_ITERS=<uint32>
///   MVGPU_BENCH_OUT=/path/to/executor-results.json
final class ContentionBenchmarkTests: XCTestCase {
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void fma_work(device float *buf [[buffer(0)]],
                         constant uint &iters [[buffer(1)]],
                         uint gid [[thread_position_in_grid]]) {
        float a = buf[gid] + 1.0001f;
        float b = 1.00001f;
        for (uint i = 0; i < iters; i++) {
            a = fma(a, b, 0.00001f);
            a = fma(a, 0.99999f, 0.00001f);
        }
        buf[gid] = a;
    }
    """

    struct Summary: Codable {
        let label: String
        let samples: Int
        let p50Ms: Double
        let p95Ms: Double
        let p99Ms: Double
        let maxMs: Double
        let meanMs: Double
        let noisyPeakActiveCBs: Int
        let noisyCompletedCBs: Int
    }

    struct Report: Codable {
        let device: String
        let samples: Int
        let interactiveIters: UInt32
        let noisy5msIters: UInt32
        let noisy25msIters: UInt32
        let results: [Summary]
    }

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["MVGPU_BENCH_CONTENTION"] == "1" else {
            throw XCTSkip("Set MVGPU_BENCH_CONTENTION=1 to run hardware contention benchmarks")
        }
        MetalExecutor.executorPathOverride = try builtExecutorPath()
    }

    override func tearDown() {
        MetalExecutor.executorPathOverride = nil
    }

    private func record(_ op: UInt32, _ body: (inout Writer) -> Void) -> Data {
        var b = Writer()
        body(&b)
        var out = Writer()
        out.u32(op)
        out.u32(UInt32(8 + b.data.count))
        out.append(b.data)
        return out.data
    }

    private func putString(_ w: inout Writer, _ s: String) {
        let bytes = Data(s.utf8)
        w.u32(UInt32(bytes.count))
        w.append(bytes)
        let rem = bytes.count % 4
        if rem != 0 { w.append(Data(count: 4 - rem)) }
    }

    private func makeCB(seq: UInt32, dataRes: UInt32, iters: UInt32, threadgroups: UInt32, tptg: UInt32) -> Data {
        var cb = Data()
        cb.append(record(MV.opCBBegin) { w in w.u32(seq); w.u32(seq % MV.statusSlots) })
        cb.append(record(MV.opEncCompute) { w in w.u32(0) })
        cb.append(record(MV.opSetPipeline) { w in w.u32(1) })
        cb.append(record(MV.opSetBuffer) { w in w.u32(0); w.u32(dataRes); w.u64(0) })
        cb.append(record(MV.opSetBytes) { w in
            w.u32(1)
            w.u32(4)
            w.u32(iters)
        })
        cb.append(record(MV.opDispatch) { w in
            w.u32(threadgroups); w.u32(1); w.u32(1)
            w.u32(tptg); w.u32(1); w.u32(1)
        })
        cb.append(record(MV.opEncEnd) { _ in })
        return cb
    }

    private func setupContext(_ exec: MetalExecutor, id: UInt32, baseRes: UInt32, bufBytes: Int, q: DispatchQueue) throws -> (MetalExecutor.Context, UInt32) {
        try exec.createContext(id: id, capset: MV.capsetID, name: "bench-\(id)")
        let ctx = exec.context(id)!
        let replyRes = baseRes
        let statusRes = baseRes + 1
        let dataRes = baseRes + 2
        try exec.createResource(id: replyRes, size: 65536, owner: id)
        try exec.createResource(id: statusRes, size: 262144, owner: id)
        try exec.createResource(id: dataRes, size: bufBytes, owner: id)

        func runQuery(_ payload: Data) {
            let sem = DispatchSemaphore(value: 0)
            q.async { exec.query(ctx, payload: payload, deviceQueue: q) { sem.signal() } }
            sem.wait()
        }
        runQuery(record(MV.opSetup) { w in w.u32(1); w.u32(replyRes); w.u32(statusRes) })
        runQuery(record(MV.opLibraryNew) { w in w.u32(2); w.u32(1); w.u32(0); w.u32(0); putString(&w, Self.shaderSource) })
        runQuery(record(MV.opPipelineNew) { w in w.u32(3); w.u32(1); w.u32(1); w.u32(0); putString(&w, "fma_work") })
        return (ctx, dataRes)
    }

    private func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
        return sorted[idx]
    }

    private func runScenario(
        dev: MTLDevice,
        label: String,
        samples: Int,
        aIters: UInt32,
        noisyIters: UInt32?,
        noisyDepth: Int,
        maxActiveCBs: Int?
    ) throws -> Summary {
        var limits = Limits.defaults(for: dev)
        limits.maxActiveCommandBuffersPerContext = maxActiveCBs
        let exec = try MetalExecutor(limits: limits)
        defer { exec.deviceStopped() }
        let q = DispatchQueue(label: "bench.device.\(label)")

        let aTGs: UInt32 = 256
        let aTPTG: UInt32 = 256
        let bTGs: UInt32 = 2048
        let bTPTG: UInt32 = 256

        let (ctxA, resA) = try setupContext(exec, id: 1, baseRes: 100, bufBytes: Int(aTGs * aTPTG) * 4, q: q)

        // Warmup Context A.
        for s in UInt32(1)...5 {
            let sem = DispatchSemaphore(value: 0)
            let cb = makeCB(seq: s, dataRes: resA, iters: aIters, threadgroups: aTGs, tptg: aTPTG)
            q.async { exec.submitCommandBuffer(ctxA, payload: cb, deviceQueue: q) { sem.signal() } }
            sem.wait()
        }

        final class AtomicStop: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return value }
            func stop() { lock.lock(); value = true; lock.unlock() }
        }
        let stopBox = AtomicStop()
        var noisyCompleted = 0
        var noisyPeak = 0
        var noisyCtx: MetalExecutor.Context?
        let noisyDrained = DispatchGroup()

        if let bIters = noisyIters {
            let (ctxB, resB) = try setupContext(exec, id: 2, baseRes: 200, bufBytes: Int(bTGs * bTPTG) * 4, q: q)
            noisyCtx = ctxB

            // Warmup Context B.
            let warmSem = DispatchSemaphore(value: 0)
            let warmCB = makeCB(seq: 1, dataRes: resB, iters: bIters, threadgroups: bTGs, tptg: bTPTG)
            q.async { exec.submitCommandBuffer(ctxB, payload: warmCB, deviceQueue: q) { warmSem.signal() } }
            warmSem.wait()

            let depth = max(1, noisyDepth)
            let depthSem = DispatchSemaphore(value: depth)
            let bQueue = DispatchQueue(label: "bench.noisy.\(label)")
            noisyDrained.enter()
            bQueue.async {
                var seq: UInt32 = 2
                while !stopBox.isStopped {
                    depthSem.wait()
                    if stopBox.isStopped {
                        depthSem.signal()
                        break
                    }
                    let cb = self.makeCB(seq: seq, dataRes: resB, iters: bIters, threadgroups: bTGs, tptg: bTPTG)
                    seq &+= 1
                    q.async {
                        exec.submitCommandBuffer(ctxB, payload: cb, deviceQueue: q) {
                            noisyCompleted += 1
                            depthSem.signal()
                        }
                    }
                }
                for _ in 0..<depth { depthSem.wait() }
                // Restore semaphore count to its initial value before deallocation (GCD requirement).
                for _ in 0..<depth { depthSem.signal() }
                noisyDrained.leave()
            }
            usleep(100_000) // Let Context B saturate its queue before measuring A.
        }

        var latencies: [Double] = []
        latencies.reserveCapacity(samples)
        for i in 0..<samples {
            let seq = UInt32(10 + i)
            let cb = makeCB(seq: seq, dataRes: resA, iters: aIters, threadgroups: aTGs, tptg: aTPTG)
            let sem = DispatchSemaphore(value: 0)
            let t0 = DispatchTime.now().uptimeNanoseconds
            q.async { exec.submitCommandBuffer(ctxA, payload: cb, deviceQueue: q) { sem.signal() } }
            sem.wait()
            let t1 = DispatchTime.now().uptimeNanoseconds
            latencies.append(Double(t1 - t0) / 1e6)
        }

        if noisyIters != nil {
            stopBox.stop()
            noisyDrained.wait()
            q.sync {
                noisyPeak = noisyCtx?.peakActiveCBs ?? 0
            }
        }

        let sorted = latencies.sorted()
        let mean = latencies.reduce(0, +) / Double(latencies.count)
        return Summary(
            label: label,
            samples: samples,
            p50Ms: percentile(sorted, 0.50),
            p95Ms: percentile(sorted, 0.95),
            p99Ms: percentile(sorted, 0.99),
            maxMs: sorted.last ?? 0,
            meanMs: mean,
            noisyPeakActiveCBs: noisyPeak,
            noisyCompletedCBs: noisyCompleted
        )
    }

    func testExecutorContentionBenchmark() throws {
        guard let dev = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let env = ProcessInfo.processInfo.environment
        let samples = Int(env["MVGPU_BENCH_SAMPLES"] ?? "") ?? 120
        let aIters = UInt32(env["MVGPU_BENCH_A_ITERS"] ?? "") ?? 1200
        let b5Iters = UInt32(env["MVGPU_BENCH_B5_ITERS"] ?? "") ?? 4000
        let b25Iters = UInt32(env["MVGPU_BENCH_B25_ITERS"] ?? "") ?? 20000

        var results: [Summary] = []
        results.append(try runScenario(dev: dev, label: "exec-solo", samples: samples, aIters: aIters, noisyIters: nil, noisyDepth: 0, maxActiveCBs: nil))
        results.append(try runScenario(dev: dev, label: "exec-2ctx-5ms-depth8-unshaped", samples: samples, aIters: aIters, noisyIters: b5Iters, noisyDepth: 8, maxActiveCBs: nil))
        results.append(try runScenario(dev: dev, label: "exec-2ctx-5ms-depth8-cap2", samples: samples, aIters: aIters, noisyIters: b5Iters, noisyDepth: 8, maxActiveCBs: 2))
        results.append(try runScenario(dev: dev, label: "exec-2ctx-5ms-depth8-cap1", samples: samples, aIters: aIters, noisyIters: b5Iters, noisyDepth: 8, maxActiveCBs: 1))
        results.append(try runScenario(dev: dev, label: "exec-2ctx-25ms-depth8-unshaped", samples: samples, aIters: aIters, noisyIters: b25Iters, noisyDepth: 8, maxActiveCBs: nil))
        results.append(try runScenario(dev: dev, label: "exec-2ctx-25ms-depth8-cap1", samples: samples, aIters: aIters, noisyIters: b25Iters, noisyDepth: 8, maxActiveCBs: 1))

        print("Executor Contention (\(dev.name), aIters=\(aIters), b5=\(b5Iters), b25=\(b25Iters), samples=\(samples)):")
        print("Scenario                           p50 ms   p95 ms   p99 ms   max ms  mean ms  peakB  doneB")
        for r in results {
            let col = r.label.padding(toLength: 32, withPad: " ", startingAt: 0)
            print("\(col) \(String(format: "%8.2f %8.2f %8.2f %8.2f %8.2f %6d %6d", r.p50Ms, r.p95Ms, r.p99Ms, r.maxMs, r.meanMs, r.noisyPeakActiveCBs, r.noisyCompletedCBs))")
        }

        if let outPath = env["MVGPU_BENCH_OUT"] {
            let report = Report(
                device: dev.name,
                samples: samples,
                interactiveIters: aIters,
                noisy5msIters: b5Iters,
                noisy25msIters: b25Iters,
                results: results
            )
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(report).write(to: URL(fileURLWithPath: outPath))
        }
    }
}
