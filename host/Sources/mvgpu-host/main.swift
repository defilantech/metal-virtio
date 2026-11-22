import Foundation
import Virtualization

struct RunOptions {
    var disk = "vm/disk.raw"
    var seed = "vm/seed.iso"
    var efiVars = "vm/efi-vars.fd"
    var share = "."
    var console = "vm/console.log"
    var mac = "52:54:00:4d:56:47"
    var cpus = 6
    var memGB: UInt64 = 12
    var shmGB: UInt64 = 32
    var validateOnly = false
    var noGPU = false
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
        case "--console": o.console = v()
        case "--mac": o.mac = v()
        case "--cpus": o.cpus = Int(v())!
        case "--mem-gb": o.memGB = UInt64(v())!
        case "--shm-gb": o.shmGB = UInt64(v())!
        case "--validate-only": o.validateOnly = true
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

    let fs = VZVirtioFileSystemDeviceConfiguration(tag: "spike")
    fs.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: URL(fileURLWithPath: o.share), readOnly: false))
    c.directorySharingDevices = [fs]

    if !o.noGPU { c.customVirtioDevices = [gpu.makeConfiguration()] }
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
    let gpu = try MetalVirtioGPU(shmSize: o.shmGB << 30)
    let config = try makeVMConfiguration(o, gpu: gpu)
    log("vm: configuration valid (cpus=\(o.cpus) mem=\(o.memGB)GiB shm=\(o.shmGB)GiB)")
    if o.validateOnly { exit(0) }

    let vmQueue = DispatchQueue(label: "mvgpu.vm")
    let vm = VZVirtualMachine(configuration: config, queue: vmQueue)
    let delegate = VMDelegate(gpu: gpu)
    vm.delegate = delegate
    keepAlive = [gpu, vm, delegate]

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    for sig in [SIGINT, SIGTERM] {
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
