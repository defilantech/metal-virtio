#!/usr/bin/env swift
// Native two-process Metal GPU compute contention benchmark (Issue #32).
//
// Measures an interactive decode-like Metal compute stream (Process A: small ~1 ms command buffers)
// solo and while a separate macOS process (Process B: heavy sustained compute kernels) runs
// concurrently at different CB durations and pipeline depths. Separates Apple silicon / Metal
// scheduler contention from virtio-gpu and mvgpu-exec overhead.
//
// Usage:
//   swift scripts/bench-metal-contention.swift [--samples 120] [--out results.json]

import Foundation
import Metal

let shaderSource = """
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
    let throughputOpsPerSec: Double
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
    return sorted[idx]
}

func summarize(_ label: String, _ latenciesMs: [Double], elapsedSec: Double) -> Summary {
    let sorted = latenciesMs.sorted()
    let sum = latenciesMs.reduce(0, +)
    return Summary(
        label: label,
        samples: latenciesMs.count,
        p50Ms: percentile(sorted, 0.50),
        p95Ms: percentile(sorted, 0.95),
        p99Ms: percentile(sorted, 0.99),
        maxMs: sorted.last ?? 0,
        meanMs: latenciesMs.isEmpty ? 0 : sum / Double(latenciesMs.count),
        throughputOpsPerSec: elapsedSec > 0 ? Double(latenciesMs.count) / elapsedSec : 0
    )
}

func buildPipeline(_ device: MTLDevice) throws -> MTLComputePipelineState {
    let lib = try device.makeLibrary(source: shaderSource, options: nil)
    let fn = lib.makeFunction(name: "fma_work")!
    return try device.makeComputePipelineState(function: fn)
}

func dispatchOne(queue: MTLCommandQueue, pipe: MTLComputePipelineState, buf: MTLBuffer,
                 iters: UInt32, threadgroups: Int, tptg: Int,
                 onComplete: (() -> Void)? = nil) -> MTLCommandBuffer {
    var iterVal = iters
    let cb = queue.makeCommandBuffer()!
    let enc = cb.makeComputeCommandEncoder()!
    enc.setComputePipelineState(pipe)
    enc.setBuffer(buf, offset: 0, index: 0)
    enc.setBytes(&iterVal, length: MemoryLayout<UInt32>.size, index: 1)
    enc.dispatchThreadgroups(MTLSize(width: threadgroups, height: 1, depth: 1),
                             threadsPerThreadgroup: MTLSize(width: tptg, height: 1, depth: 1))
    enc.endEncoding()
    if let onComplete {
        cb.addCompletedHandler { _ in onComplete() }
    }
    cb.commit()
    return cb
}

// Calibrate iteration counts so each workload matches a consistent GPU time on the current Mac.
func calibrateIters(device: MTLDevice, queue: MTLCommandQueue, pipe: MTLComputePipelineState,
                    buf: MTLBuffer, threadgroups: Int, tptg: Int, targetMs: Double) -> UInt32 {
    var iters: UInt32 = 256
    for _ in 0..<10 {
        // Warmup + 3-sample median.
        let warm = dispatchOne(queue: queue, pipe: pipe, buf: buf, iters: iters, threadgroups: threadgroups, tptg: tptg)
        warm.waitUntilCompleted()
        var times: [Double] = []
        for _ in 0..<3 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let cb = dispatchOne(queue: queue, pipe: pipe, buf: buf, iters: iters, threadgroups: threadgroups, tptg: tptg)
            cb.waitUntilCompleted()
            times.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        }
        times.sort()
        let med = times[1]
        if abs(med - targetMs) / targetMs < 0.15 { return iters }
        let scaled = Double(iters) * (targetMs / max(med, 0.05))
        iters = UInt32(min(Double(UInt32.max / 4), max(16.0, scaled)))
    }
    return iters
}

func runNoisyWorker(iters: UInt32, depth: Int, threadgroups: Int, tptg: Int, readyFile: String, stopFile: String) {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue(),
          let pipe = try? buildPipeline(device) else {
        fputs("worker: failed to initialize Metal\n", stderr)
        exit(1)
    }
    let elemCount = threadgroups * tptg
    let buf = device.makeBuffer(length: elemCount * MemoryLayout<Float>.size, options: .storageModeShared)!

    // Warm up GPU pipeline before signaling ready.
    let warm = dispatchOne(queue: queue, pipe: pipe, buf: buf, iters: iters, threadgroups: threadgroups, tptg: tptg)
    warm.waitUntilCompleted()

    let sem = DispatchSemaphore(value: max(1, depth))
    var signaled = false
    while !FileManager.default.fileExists(atPath: stopFile) {
        sem.wait()
        _ = dispatchOne(queue: queue, pipe: pipe, buf: buf, iters: iters, threadgroups: threadgroups, tptg: tptg) {
            sem.signal()
        }
        if !signaled {
            FileManager.default.createFile(atPath: readyFile, contents: Data("ready\n".utf8))
            signaled = true
        }
    }
    // Wait for outstanding worker CBs to drain cleanly before exit.
    for _ in 0..<max(1, depth) { sem.wait() }
    exit(0)
}

func measureInteractive(device: MTLDevice, queue: MTLCommandQueue, pipe: MTLComputePipelineState,
                        buf: MTLBuffer, iters: UInt32, threadgroups: Int, tptg: Int,
                        samples: Int, label: String) -> Summary {
    // 5 warmup dispatches
    for _ in 0..<5 {
        let cb = dispatchOne(queue: queue, pipe: pipe, buf: buf, iters: iters, threadgroups: threadgroups, tptg: tptg)
        cb.waitUntilCompleted()
    }
    var latencies: [Double] = []
    latencies.reserveCapacity(samples)
    let wallStart = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<samples {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let cb = dispatchOne(queue: queue, pipe: pipe, buf: buf, iters: iters, threadgroups: threadgroups, tptg: tptg)
        cb.waitUntilCompleted()
        let t1 = DispatchTime.now().uptimeNanoseconds
        latencies.append(Double(t1 - t0) / 1e6)
    }
    let wallSec = Double(DispatchTime.now().uptimeNanoseconds - wallStart) / 1e9
    return summarize(label, latencies, elapsedSec: wallSec)
}

// Parse CLI flags.
let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--worker" {
    let iters = UInt32(args[1])!
    let depth = Int(args[2])!
    let tgs = Int(args[3])!
    let tptg = Int(args[4])!
    let readyFile = args[5]
    let stopFile = args[6]
    runNoisyWorker(iters: iters, depth: depth, threadgroups: tgs, tptg: tptg, readyFile: readyFile, stopFile: stopFile)
}

var samples = 120
var outPath: String? = nil
var idx = 0
while idx < args.count {
    switch args[idx] {
    case "--samples":
        idx += 1
        samples = Int(args[idx])!
    case "--out":
        idx += 1
        outPath = args[idx]
    default:
        break
    }
    idx += 1
}

guard let device = MTLCreateSystemDefaultDevice(),
      let queue = device.makeCommandQueue() else {
    fputs("no Metal device\n", stderr)
    exit(1)
}
let pipe = try buildPipeline(device)

// Interactive A: light decode-like grid (256 threadgroups * 256 threads = 65,536 threads), ~1 ms target.
let aTGs = 256
let aTPTG = 256
let aBuf = device.makeBuffer(length: aTGs * aTPTG * MemoryLayout<Float>.size, options: .storageModeShared)!
let aIters = calibrateIters(device: device, queue: queue, pipe: pipe, buf: aBuf, threadgroups: aTGs, tptg: aTPTG, targetMs: 1.0)

// Noisy B: heavy prefill-like grid (2048 threadgroups * 256 threads = 524,288 threads), calibrated to ~5 ms and ~25 ms.
let bTGs = 2048
let bTPTG = 256
let bBuf = device.makeBuffer(length: bTGs * bTPTG * MemoryLayout<Float>.size, options: .storageModeShared)!
let bIters5ms = calibrateIters(device: device, queue: queue, pipe: pipe, buf: bBuf, threadgroups: bTGs, tptg: bTPTG, targetMs: 5.0)
let bIters25ms = calibrateIters(device: device, queue: queue, pipe: pipe, buf: bBuf, threadgroups: bTGs, tptg: bTPTG, targetMs: 25.0)

// Compile this script once into a temporary binary so worker child processes start instantly.
let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mvgpu-native-bench-\(getpid())")
try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

let binPath = tmpDir.appendingPathComponent("bench-worker").path
let compile = Process()
compile.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
compile.arguments = ["-O", CommandLine.arguments[0], "-o", binPath]
try compile.run()
compile.waitUntilExit()
guard compile.terminationStatus == 0 else {
    fputs("failed to compile worker binary\n", stderr)
    exit(1)
}

func runWithWorker(label: String, iters: UInt32, depth: Int) throws -> Summary {
    let readyFile = tmpDir.appendingPathComponent("ready-\(UUID().uuidString)").path
    let stopFile = tmpDir.appendingPathComponent("stop-\(UUID().uuidString)").path
    let worker = Process()
    worker.executableURL = URL(fileURLWithPath: binPath)
    worker.arguments = ["--worker", "\(iters)", "\(depth)", "\(bTGs)", "\(bTPTG)", readyFile, stopFile]
    try worker.run()
    defer {
        FileManager.default.createFile(atPath: stopFile, contents: Data())
        worker.waitUntilExit()
    }
    let deadline = Date().addingTimeInterval(15)
    while !FileManager.default.fileExists(atPath: readyFile) {
        if Date() > deadline { throw NSError(domain: "bench", code: 1, userInfo: [NSLocalizedDescriptionKey: "worker timed out"]) }
        usleep(10_000)
    }
    // Give the worker 100 ms to saturate the GPU queue before sampling.
    usleep(100_000)
    return measureInteractive(device: device, queue: queue, pipe: pipe, buf: aBuf,
                              iters: aIters, threadgroups: aTGs, tptg: aTPTG,
                              samples: samples, label: label)
}

var results: [Summary] = []
results.append(measureInteractive(device: device, queue: queue, pipe: pipe, buf: aBuf,
                                  iters: aIters, threadgroups: aTGs, tptg: aTPTG,
                                  samples: samples, label: "native-solo"))
results.append(try runWithWorker(label: "native-2proc-5ms-depth1", iters: bIters5ms, depth: 1))
results.append(try runWithWorker(label: "native-2proc-5ms-depth8", iters: bIters5ms, depth: 8))
results.append(try runWithWorker(label: "native-2proc-25ms-depth1", iters: bIters25ms, depth: 1))
results.append(try runWithWorker(label: "native-2proc-25ms-depth8", iters: bIters25ms, depth: 8))

struct Report: Codable {
    let device: String
    let samples: Int
    let interactiveIters: UInt32
    let noisy5msIters: UInt32
    let noisy25msIters: UInt32
    let results: [Summary]
}

let report = Report(
    device: device.name,
    samples: samples,
    interactiveIters: aIters,
    noisy5msIters: bIters5ms,
    noisy25msIters: bIters25ms,
    results: results
)

print("Device: \(device.name) (interactive iters=\(aIters), noisy5ms=\(bIters5ms), noisy25ms=\(bIters25ms), samples=\(samples))")
print("Scenario                       p50 ms   p95 ms   p99 ms   max ms  mean ms")
for r in results {
    let col = r.label.padding(toLength: 28, withPad: " ", startingAt: 0)
    print("\(col) \(String(format: "%8.2f %8.2f %8.2f %8.2f %8.2f", r.p50Ms, r.p95Ms, r.p99Ms, r.maxMs, r.meanMs))")
}

if let outPath {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try enc.encode(report).write(to: URL(fileURLWithPath: outPath))
}
