import Foundation
import Metal
import Virtualization

struct RunOptions {
    var disk = "vm/disk.raw"
    var seed = "vm/seed.iso"
    var efiVars = "vm/efi-vars.fd"
    var share = "."
    /// A read-write directory for the guest's output (--work); the repo itself is shared read-only.
    var work: String?
    var console = "vm/console.log"
    var mac = "52:54:00:4d:56:47"
    var cpus = 6
    var memGB: UInt64 = 12
    var shmGB: UInt64 = 8
    var validateOnly = false
    var noGPU = false
    var maxContexts: Int?
    var maxExecutors: Int?
    var maxBlobGiB: UInt64?
    var gpuMemory: String?
    var gpuCtxMemory: String?
    var gpuCtxAperture: String?
    var gpuCtxBlobs: Int?
    var gpuCtxMaxActiveCBs: Int?
    var gpuQuotaAdminKey: String?
}

func parseRun(_ args: ArraySlice<String>) -> RunOptions {
    var o = RunOptions()
    var it = args.makeIterator()
    while let a = it.next() {
        func v() -> String {
            guard let x = it.next() else { fatalError("missing value for \(a)") }
            return x
        }
        switch a {
        case "--disk": o.disk = v()
        case "--seed": o.seed = v()
        case "--efi-vars": o.efiVars = v()
        case "--share": o.share = v()
        case "--work": o.work = v()
        case "--console": o.console = v()
        case "--mac": o.mac = v()
        case "--cpus": o.cpus = Int(v())!
        case "--mem-gb": o.memGB = UInt64(v())!
        case "--shm-gb": o.shmGB = UInt64(v())!
        case "--validate-only": o.validateOnly = true
        case "--max-contexts": o.maxContexts = Int(v())!
        case "--max-executors": o.maxExecutors = Int(v())!
        case "--max-blob-gib": o.maxBlobGiB = UInt64(v())!
        case "--gpu-memory": o.gpuMemory = v()
        case "--gpu-ctx-memory": o.gpuCtxMemory = v()
        case "--gpu-ctx-aperture": o.gpuCtxAperture = v()
        case "--gpu-ctx-blobs": o.gpuCtxBlobs = Int(v())!
        case "--gpu-ctx-max-active-cbs": o.gpuCtxMaxActiveCBs = Int(v())!
        case "--gpu-quota-admin-key": o.gpuQuotaAdminKey = v()
        case "--no-gpu": o.noGPU = true
        default: fatalError("unknown option \(a)")
        }
    }
    return o
}

func makeVMConfiguration(_ o: RunOptions, gpu: MetalVirtioGPU) throws -> VZVirtualMachineConfiguration {
    let c = VZVirtualMachineConfiguration()
    c.cpuCount = o.cpus
    c.memorySize = o.memGB << 30
    c.platform = VZGenericPlatformConfiguration()

    let efiURL = URL(fileURLWithPath: o.efiVars)
    let loader = VZEFIBootLoader()
    loader.variableStore = FileManager.default.fileExists(atPath: efiURL.path)
        ? VZEFIVariableStore(url: efiURL)
        : try VZEFIVariableStore(creatingVariableStoreAt: efiURL)
    c.bootLoader = loader

    let disk = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: o.disk), readOnly: false)
    let seed = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: o.seed), readOnly: true)
    c.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk),
                        VZVirtioBlockDeviceConfiguration(attachment: seed)]

    let net = VZVirtioNetworkDeviceConfiguration()
    net.attachment = VZNATNetworkDeviceAttachment()
    guard let mac = VZMACAddress(string: o.mac) else { throw ProtocolError("bad mac \(o.mac)") }
    net.macAddress = mac
    c.networkDevices = [net]

    let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
    serial.attachment = try VZFileSerialPortAttachment(url: URL(fileURLWithPath: o.console), append: false)
    c.serialPorts = [serial]

    c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

    c.directorySharingDevices = shareSpecs(o).map { s in
        let fs = VZVirtioFileSystemDeviceConfiguration(tag: s.tag)
        fs.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: URL(fileURLWithPath: s.path), readOnly: s.readOnly))
        return fs
    }

    if !o.noGPU {
        try MetalVirtioGPU.validateSharedMemory(
            shmBytes: gpu.shmSize,
            memoryBytes: c.memorySize,
            efiBoot: c.bootLoader is VZEFIBootLoader
        )
        c.customVirtioDevices = [gpu.makeConfiguration()]
    }
    log("vm: custom virtio max shm regions = \(VZCustomVirtioDeviceConfiguration.maximumAllowedSharedMemoryRegionCount), "
        + "max memory = \(VZVirtualMachineConfiguration.maximumAllowedMemorySize >> 30) GiB")
    try c.validate()
    return c
}

final class VMDelegate: NSObject, VZVirtualMachineDelegate {
    let gpu: MetalVirtioGPU
    init(gpu: MetalVirtioGPU) { self.gpu = gpu }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        log("vm: guest stopped (\(gpu.summary()))")
        exit(0)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        log("vm: stopped with error: \(error)")
        exit(1)
    }
}

// Globals keep the VM, device, and delegate alive for the process lifetime.
var keepAlive: [AnyObject] = []
var signalSources: [DispatchSourceSignal] = []

func runVM(_ o: RunOptions) throws {
    if !o.noGPU {
        let (shmBytes, shmOverflow) = o.shmGB.multipliedReportingOverflow(by: 1 << 30)
        if shmOverflow {
            throw ProtocolError(
                "shared-memory region of \(o.shmGB) GiB cannot map under EFI boot "
                + "(any size over 8 GiB stops the VM right after start); "
                + "working sizes are 1, 2, 4 or 8 GiB (or 0 to disable)"
            )
        }
        let (memBytes, memOverflow) = o.memGB.multipliedReportingOverflow(by: 1 << 30)
        if memOverflow {
            throw ProtocolError("guest memory size of \(o.memGB) GiB overflows 64-bit byte count")
        }
        try MetalVirtioGPU.validateSharedMemory(shmBytes: shmBytes, memoryBytes: memBytes, efiBoot: true)
    }
    guard let metal = MTLCreateSystemDefaultDevice() else { fatalError("no Metal device") }
    var limits = Limits.defaults(for: metal)
    if let n = o.maxContexts { limits.maxContexts = n }
    if let n = o.maxExecutors { limits.maxExecutors = n }
    if let g = o.maxBlobGiB {
        guard g > 0 else { throw ProtocolError("--max-blob-gib must be positive") }
        let (bytes, overflow) = g.multipliedReportingOverflow(by: 1 << 30)
        guard !overflow else { throw ProtocolError("--max-blob-gib \(g) overflows 64-bit byte count") }
        limits.maxBlobBytes = bytes
    }
    if let raw = o.gpuMemory {
        limits.maxBlobBytes = try Limits.parseByteSize(raw)
    }
    if let raw = o.gpuCtxMemory {
        limits.maxBytesPerContext = try Limits.parseByteSize(raw)
    }
    if let raw = o.gpuCtxAperture {
        limits.maxApertureBytesPerContext = try Limits.parseByteSize(raw)
    }
    if let n = o.gpuCtxBlobs {
        guard n > 0 else { throw ProtocolError("--gpu-ctx-blobs must be positive") }
        limits.maxBlobsPerContext = n
    }
    if let n = o.gpuCtxMaxActiveCBs {
        guard n > 0 else { throw ProtocolError("--gpu-ctx-max-active-cbs must be positive") }
        limits.maxActiveCommandBuffersPerContext = n
    }
    if let path = o.gpuQuotaAdminKey {
        limits.quotaAdminKey = try Limits.loadAdminKey(fromPath: path)
    }
    try raiseFileLimit(for: limits)
    if !o.noGPU && !MetalExecutor.executorsInProcess {
        let exe = MetalExecutor.resolvedExecutorPath
        guard executorPathIsSafe(exe, shares: shareSpecs(o).map(\.path)) else {
            fatalError("refusing to start: the executor \(exe) is inside a directory shared with the guest, or others can "
                       + "replace it; build outside the repo (scripts/run.sh uses --scratch-path)")
        }
    }
    let gpu = try MetalVirtioGPU(shmSize: o.shmGB << 30, limits: limits)
    let config = try makeVMConfiguration(o, gpu: gpu)
    let ctxQuota = limits.contextQuotaSummary.map { " ctx-quotas=\($0)" } ?? ""
    log("vm: configuration valid (cpus=\(o.cpus) mem=\(o.memGB)GiB shm=\(o.shmGB)GiB gpu-mem=\(Limits.formatBytes(limits.maxBlobBytes))\(ctxQuota))")
    if o.validateOnly { exit(0) }

    let vmQueue = DispatchQueue(label: "mvgpu.vm")
    let vm = VZVirtualMachine(configuration: config, queue: vmQueue)
    let delegate = VMDelegate(gpu: gpu)
    vm.delegate = delegate
    keepAlive = [gpu, vm, delegate]

    // Each ends in exit(), whose handler kills every executor (a compromised one ignores its closed socket).
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    signal(SIGHUP, SIG_IGN)
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler {
            log("vm: signal \(sig), requesting guest shutdown (\(gpu.summary()))")
            vmQueue.async {
                do { try vm.requestStop() } catch {
                    vm.stop { _ in exit(0) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                vmQueue.async { vm.stop { _ in exit(0) } }
            }
        }
        src.resume()
        signalSources.append(src)
    }

    vmQueue.async {
        vm.start { result in
            switch result {
            case .success: log("vm: started")
            case .failure(let e):
                log("vm: start failed: \(e)")
                exit(1)
            }
        }
    }
    dispatchMain()
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    print("usage: mvgpu-host run [options] | native-bench --kernels <file>")
    exit(2)
}
do {
    switch args[1] {
    case "run": try runVM(parseRun(args.dropFirst(2)))
    case "native-bench": try nativeBench(args.dropFirst(2))
    default:
        print("unknown command \(args[1])")
        exit(2)
    }
} catch {
    log("error: \(error)")
    exit(1)
}
