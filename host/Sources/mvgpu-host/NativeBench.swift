import Foundation
import Metal

/// Same kernels, run natively on the host, as the baseline for the guest probe.
func nativeBench(_ args: ArraySlice<String>) throws {
    var kernelsPath = "kernels.metal"
    var it = args.makeIterator()
    while let a = it.next() {
        if a == "--kernels", let v = it.next() { kernelsPath = v }
    }
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
        throw ProtocolError("no Metal device")
    }
    let src = try String(contentsOfFile: kernelsPath, encoding: .utf8)
    let lib = try device.makeLibrary(source: src, options: nil)
    func pipe(_ n: String) throws -> MTLComputePipelineState {
        try device.makeComputePipelineState(function: lib.makeFunction(name: n)!)
    }
    print("native: \(device.name)")

    // Round trip: commit + wait of a 1-threadgroup no-op dispatch.
    let noop = try pipe("noop")
    let tiny = device.makeBuffer(length: 16384, options: .storageModeShared)!
    var walls: [Double] = []
    var gpus: [Double] = []
    for i in 0..<2200 {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let cb = queue.makeCommandBuffer()!
        let enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(noop)
        enc.setBuffer(tiny, offset: 0, index: 0)
        enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if i >= 200 {
            walls.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1000)
            gpus.append((cb.gpuEndTime - cb.gpuStartTime) * 1e6)
        }
    }
    print(String(format: "native latency noop dispatch: p50 %.1f us  p99 %.1f us  (gpu p50 %.1f us)",
                 pct(walls, 50), pct(walls, 99), pct(gpus, 50)))

    // Bandwidth: copy 1 GiB float4 src -> dst.
    let size = 1 << 30
    let a = device.makeBuffer(length: size, options: .storageModeShared)!
    let b = device.makeBuffer(length: size, options: .storageModeShared)!
    memset(a.contents(), 1, size)
    let copy4 = try pipe("copy4")
    var gpuT: [Double] = []
    var wallT: [Double] = []
    for _ in 0..<6 {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let cb = queue.makeCommandBuffer()!
        let enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(copy4)
        enc.setBuffer(a, offset: 0, index: 0)
        enc.setBuffer(b, offset: 0, index: 1)
        enc.dispatchThreadgroups(MTLSize(width: size / 16 / 256, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        wallT.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        gpuT.append((cb.gpuEndTime - cb.gpuStartTime) * 1e3)
    }
    gpuT.removeFirst()
    wallT.removeFirst()
    let g = pct(gpuT, 50)
    print(String(format: "native copy 1 GiB: gpu %.2f ms (%.0f GB/s)  wall %.2f ms",
                 g, 2.0 * Double(size) / (g / 1e3) / 1e9, pct(wallT, 50)))

    // In-place increment over 256 MiB of bytesNoCopy memory (same shape as the guest test).
    let n = 64 << 20
    let bytes = n * 4
    let p = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0)!
    let buf = device.makeBuffer(bytesNoCopy: p, length: bytes, options: .storageModeShared, deallocator: nil)!
    let u = p.bindMemory(to: UInt32.self, capacity: n)
    for i in 0..<n { u[i] = UInt32(i) }
    let inc = try pipe("inc")
    let cb = queue.makeCommandBuffer()!
    let enc = cb.makeComputeCommandEncoder()!
    enc.setComputePipelineState(inc)
    enc.setBuffer(buf, offset: 0, index: 0)
    enc.dispatchThreadgroups(MTLSize(width: n / 256, height: 1, depth: 1),
                             threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    enc.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    var bad = 0
    for i in 0..<n where u[i] != UInt32(i) + 1 { bad += 1 }
    print(String(format: "native inc 256 MiB (bytesNoCopy): gpu %.2f ms, mismatches %d",
                 (cb.gpuEndTime - cb.gpuStartTime) * 1e3, bad))
    munmap(p, bytes)
}

func pct(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return .nan }
    let s = xs.sorted()
    let i = min(s.count - 1, Int((p / 100) * Double(s.count - 1) + 0.5))
    return s[i]
}
