import Foundation
import Metal
import Virtualization

/// Minimal virtio-gpu device built on VZCustomVirtioDevice (macOS 27+).
/// Render-only (0 scanouts), one capset (the spike Metal protocol), host-visible
/// shared memory region 1 for zero-copy HOST3D blobs.
final class MetalVirtioGPU: NSObject, VZCustomVirtioDeviceConfigurationDelegate, VZCustomVirtioDeviceDelegate {
    let deviceQueue = DispatchQueue(label: "mvgpu.device", qos: .userInteractive)
    let shmSize: UInt64
    let exec: MetalExecutor
    private var device: VZCustomVirtioDevice?
    private var commands = 0

    init(shmSize: UInt64) throws {
        self.shmSize = shmSize
        self.exec = try MetalExecutor()
        super.init()
    }

    private var region: VZVirtioSharedMemoryRegion? {
        device?.sharedMemoryRegions.first { $0.regionID == VGPU.shmIDHostVisible }
    }

    func makeConfiguration() -> VZCustomVirtioDeviceConfiguration {
        let c = VZCustomVirtioDeviceConfiguration()
        c.deviceID = 16  // virtio-gpu
        c.pciClassID = 0x03  // display controller
        c.pciSubclassID = 0x80  // other
        c.virtioQueueCount = 2  // controlq, cursorq
        c.optionalFeatures.subset0 = VGPU.featVirgl | VGPU.featResourceBlob | VGPU.featContextInit
        var cfg = Writer()
        cfg.u32(0)  // events_read
        cfg.u32(0)  // events_clear
        cfg.u32(0)  // num_scanouts: render-only
        cfg.u32(1)  // num_capsets
        c.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(configurationData: cfg.data)
        // --shm-gb 0: no host-visible window (isolates the device from its shared-memory region).
        c.sharedMemoryRegions = shmSize == 0 ? [] : [
            VZVirtioSharedMemoryRegionConfiguration(regionID: VGPU.shmIDHostVisible, size: shmSize)
        ]
        c.provider = VZCustomVirtioDeviceDelegateProvider(deviceQueue: deviceQueue, delegate: self)
        return c
    }

    func summary() -> String {
        let s = exec.stats
        let encUS = s.submits > 0 ? Double(s.hostEncodeNS) / Double(s.submits) / 1000 : 0
        return "commands=\(commands) cbs=\(s.submits) queries=\(s.queries) dispatches=\(s.dispatches) "
            + "submitBytes=\(s.commandBytes) blobs=\(s.resourcesCreated) blobBytes=\(s.bytesAllocated) "
            + String(format: "hostEncode/cb=%.1fus", encUS)
    }

    // MARK: VZCustomVirtioDeviceConfigurationDelegate

    func customVirtioConfiguration(
        _ deviceConfiguration: VZCustomVirtioDeviceConfiguration, didCreateDevice device: VZCustomVirtioDevice
    ) {
        self.device = device
        device.delegate = self
        let regions = device.sharedMemoryRegions.map { "id=\($0.regionID) size=\($0.size >> 20)MiB" }
        log("gpu: device created, shm regions: \(regions), metal: \(exec.device.name)")
    }

    // MARK: VZCustomVirtioDeviceDelegate

    func customVirtioDeviceDidAcceptDriverOk(_ device: VZCustomVirtioDevice) {
        if let f = device.negotiatedFeatures {
            log(String(format: "gpu: DRIVER_OK, negotiated features lo=0x%08x hi=0x%08x", f.subset0, f.subset1))
        } else {
            log("gpu: DRIVER_OK")
        }
        if ProcessInfo.processInfo.environment["MVGPU_UNMAP_EXPERIMENT"] == "1" { unmapExperiment() }
    }

    func customVirtioDeviceWillReset(_ device: VZCustomVirtioDevice) {
        log("gpu: reset (\(summary()))")
        rings.removeAll()
        // Mappings survive a device reset. Keep every still-mapped resource alive until its
        // mapping is gone; freeing it first would leave the guest pointing at freed host memory.
        for res in exec.takeAllResources() where res.mappedOffset != nil || res.mapInFlight || res.unmapInFlight {
            pin(res)
            unmap(res) { ok in if ok { self.unpin(res) } }
        }
        exec.reset()
    }

    func customVirtioDeviceWillStop(_ device: VZCustomVirtioDevice) {
        log("gpu: stop (\(summary()))")
    }

    func customVirtioDevice(_ device: VZCustomVirtioDevice, didReceiveNotificationFor queue: VZVirtioQueue) {
        while let el = queue.nextElement() {
            if queue.queueIndex == 0 {
                handleControl(el)
            } else {
                el.returnToQueue()  // cursor queue: nothing to do, no response payload
            }
        }
    }

    // MARK: control queue

    private func handleControl(_ el: VZVirtioQueueElement) {
        commands += 1
        let req: Data
        do {
            // Copy the request exactly once (TOCTOU guidance); all parsing uses this copy.
            req = try el.readBytes(withExactLength: el.readBuffersAvailableByteCount)
        } catch {
            log("gpu: read failed: \(error)")
            el.returnToQueue()
            return
        }
        var r = Reader(req)
        let hdr: CtrlHeader
        do { hdr = try CtrlHeader(&r) } catch {
            log("gpu: bad header (\(req.count) bytes)")
            el.returnToQueue()
            return
        }

        do {
            switch hdr.type {
            case VGPU.cmdGetDisplayInfo:
                var w = Writer()
                w.zeros(16 * 24)  // 16 x virtio_gpu_display_one, all disabled
                respond(el, hdr, VGPU.respOkDisplayInfo, w.data)

            case VGPU.cmdGetCapsetInfo:
                let index = try r.u32()
                guard index == 0 else { return respond(el, hdr, VGPU.respErrInvalidParameter) }
                var w = Writer()
                w.u32(MV.capsetID)
                w.u32(MV.capsetVersion)
                w.u32(UInt32(MV.capsSize))
                w.u32(0)
                respond(el, hdr, VGPU.respOkCapsetInfo, w.data)

            case VGPU.cmdGetCapset:
                let id = try r.u32()
                _ = try r.u32()
                guard id == MV.capsetID else { return respond(el, hdr, VGPU.respErrInvalidParameter) }
                respond(el, hdr, VGPU.respOkCapset, exec.capsData(shmSize: shmSize))

            case VGPU.cmdCtxCreate:
                let nlen = Int(try r.u32())
                let contextInit = try r.u32()
                let nameBytes = try r.bytes(64)
                let name = String(decoding: nameBytes.prefix(min(nlen, 64)), as: UTF8.self)
                let capset = contextInit & 0xff
                do {
                    try exec.createContext(id: hdr.ctxID, capset: capset, name: name)
                    log("gpu: ctx \(hdr.ctxID) created capset=\(capset) name=\(name)")
                    respond(el, hdr, VGPU.respOkNodata)
                } catch {
                    log("gpu: ctx create failed: \(error)")
                    respond(el, hdr, VGPU.respErrInvalidParameter)
                }

            case VGPU.cmdCtxDestroy:
                exec.destroyContext(hdr.ctxID)
                dropFences(ctx: hdr.ctxID)
                respond(el, hdr, VGPU.respOkNodata)

            case VGPU.cmdCtxAttachResource, VGPU.cmdCtxDetachResource:
                respond(el, hdr, VGPU.respOkNodata)

            case VGPU.cmdResourceCreateBlob:
                let resID = try r.u32()
                let blobMem = try r.u32()
                let blobFlags = try r.u32()
                let nrEntries = try r.u32()
                let blobID = try r.u64()
                let size = try r.u64()
                guard blobMem == VGPU.blobMemHost3D, nrEntries == 0 else {
                    log("gpu: unsupported blob mem=\(blobMem) entries=\(nrEntries)")
                    return respond(el, hdr, VGPU.respErrInvalidParameter)
                }
                // Only guest-mappable blobs live in the shared window; GPU-only blobs are bounded by
                // host memory and the Metal buffer limit.
                let mappable = (blobFlags & 0x1) != 0
                guard mappable ? size <= shmSize : size <= UInt64(exec.device.maxBufferLength) else {
                    log("gpu: blob \(resID) size \(size) too large (mappable=\(mappable))")
                    return respond(el, hdr, VGPU.respErrOutOfMemory)
                }
                do {
                    try exec.createResource(id: resID, size: Int(size), owner: hdr.ctxID)
                    respond(el, hdr, VGPU.respOkNodata)
                } catch {
                    log("gpu: blob \(resID) (blob_id=\(blobID) flags=\(blobFlags) size=\(size)) failed: \(error)")
                    respond(el, hdr, VGPU.respErrOutOfMemory)
                }

            case VGPU.cmdResourceMapBlob:
                let resID = try r.u32()
                _ = try r.u32()
                let offset = try r.u64()
                mapBlob(el, hdr, resID: resID, offset: offset)

            case VGPU.cmdResourceUnmapBlob:
                let resID = try r.u32()
                guard let res = exec.resource(resID) else { return respond(el, hdr, VGPU.respErrInvalidResourceID) }
                unmap(res) { ok in
                    self.respond(el, hdr, ok ? VGPU.respOkNodata : VGPU.respErrUnspec)
                }

            case VGPU.cmdResourceUnref:
                let resID = try r.u32()
                // Out of the table first, so no new command can reference it. In-flight GPU work
                // keeps its MTLBuffer alive (retained references). The pages are released when
                // `res` goes away, which only happens once no guest mapping remains.
                guard let res = exec.removeResource(resID) else { return respond(el, hdr, VGPU.respErrInvalidResourceID) }
                unmap(res) { _ in
                    self.respond(el, hdr, VGPU.respOkNodata)
                }

            case VGPU.cmdSubmit3D:
                let size = Int(try r.u32())
                _ = try r.u32()
                let payload = try r.bytes(size)
                guard let ctx = exec.context(hdr.ctxID) else { return respond(el, hdr, VGPU.respErrInvalidContextID) }
                let pending = enqueueFenced(el, hdr)
                let firstOp: UInt32 = payload.count >= 4 ? payload.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } : 0
                if firstOp >= MV.opCBBegin {
                    exec.submitCommandBuffer(ctx, payload: payload, deviceQueue: deviceQueue) { self.complete(pending) }
                } else {
                    exec.query(ctx, payload: payload, deviceQueue: deviceQueue) { self.complete(pending) }
                }

            default:
                log(String(format: "gpu: unsupported command 0x%04x", hdr.type))
                respond(el, hdr, VGPU.respErrUnspec)
            }
        } catch {
            log(String(format: "gpu: malformed command 0x%04x: %@", hdr.type, "\(error)"))
            respond(el, hdr, VGPU.respErrInvalidParameter)
        }
    }

    private func mapBlob(_ el: VZVirtioQueueElement, _ hdr: CtrlHeader, resID: UInt32, offset: UInt64) {
        guard let res = exec.resource(resID), let region else {
            return respond(el, hdr, VGPU.respErrInvalidResourceID)
        }
        let page = UInt64(exec.pageSize)
        // One live mapping per resource. A second map (even at a non-overlapping offset) would
        // leave the first one untracked, and it would outlive the pages when the resource is freed.
        // Overlapping maps of different resources are refused by VZ itself.
        guard res.mappedOffset == nil, !res.mapInFlight, !res.unmapInFlight else {
            log("gpu: map res \(resID) rejected: already mapped or transitioning")
            return respond(el, hdr, VGPU.respErrInvalidParameter)
        }
        guard offset % page == 0, offset + UInt64(res.size) <= region.size else {
            log("gpu: map res \(resID) at 0x\(String(offset, radix: 16)) rejected (alignment \(page) / region)")
            return respond(el, hdr, VGPU.respErrInvalidParameter)
        }
        res.mapInFlight = true
        region.mapMemory(res.ptr, atOffset: offset, size: UInt64(res.size)) { error in
            res.mapInFlight = false
            if let error {
                log("gpu: mapMemory res \(resID) off=0x\(String(offset, radix: 16)) size=\(res.size) failed: \(error)")
                self.respond(el, hdr, VGPU.respErrUnspec)
            } else {
                res.mappedOffset = offset
                var w = Writer()
                w.u32(VGPU.mapCacheCached)
                w.u32(0)
                self.respond(el, hdr, VGPU.respOkMapInfo, w.data)
            }
            self.runTransitionWaiters(res)
        }
    }

    /// Resources whose pages must outlive their table entry: still mapped into the guest (or an
    /// unmap failed). They are never freed while the guest can reach them.
    private var pinned: [MetalExecutor.Resource] = []

    private func pin(_ res: MetalExecutor.Resource) {
        if !pinned.contains(where: { $0 === res }) { pinned.append(res) }
    }

    private func unpin(_ res: MetalExecutor.Resource) {
        pinned.removeAll { $0 === res }
    }

    private func runTransitionWaiters(_ res: MetalExecutor.Resource) {
        let waiters = res.transitionWaiters
        res.transitionWaiters = []
        waiters.forEach { $0() }
    }

    /// Removes the resource's guest mapping, if any. Waits for an in-flight map or unmap first:
    /// VZ only unmaps an exact previously-mapped range, and UNMAP_BLOB and UNREF arrive back to
    /// back. On failure the resource is pinned for the life of the VM.
    private func unmap(_ res: MetalExecutor.Resource, then: @escaping (Bool) -> Void) {
        if res.mapInFlight || res.unmapInFlight {
            res.transitionWaiters.append { self.unmap(res, then: then) }
            return
        }
        guard let offset = res.mappedOffset else { return then(true) }
        guard let region else {
            pin(res)
            return then(false)
        }
        res.unmapInFlight = true
        region.unmapMemory(atOffset: offset, size: UInt64(res.size)) { error in
            res.unmapInFlight = false
            if let error {
                log("gpu: unmap res \(res.id) off=0x\(String(offset, radix: 16)) failed: \((error as NSError).code) - pinning")
                self.pin(res)
            } else {
                res.mappedOffset = nil
            }
            then(error == nil)
            self.runTransitionWaiters(res)
        }
    }

    /// Spike experiment (MVGPU_UNMAP_EXPERIMENT=1): probe what the shared-memory API allows,
    /// using scratch pages at the top of the region that the guest allocator reaches last.
    private func unmapExperiment() {
        guard let region else { return }
        let page = exec.pageSize
        func scratch() -> UnsafeMutableRawPointer {
            mmap(nil, page * 4, PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0)!
        }
        let a = scratch(), b = scratch()
        let off = region.size - UInt64(page * 4)
        let size = UInt64(page * 4)
        func code(_ e: Error?) -> String { e.map { "err \(($0 as NSError).code)" } ?? "ok" }
        region.mapMemory(a, atOffset: off, size: size) { e1 in
            log("exp: map A @top              -> \(code(e1))")
            region.unmapMemory(atOffset: off, size: size) { e2 in
                log("exp: unmap A same range      -> \(code(e2))")
                region.mapMemory(b, atOffset: off, size: size) { e3 in
                    log("exp: map B over A (same off) -> \(code(e3))")
                    region.unmapMemory(atOffset: off, size: UInt64(page)) { e4 in
                        log("exp: unmap first page only   -> \(code(e4))")
                        region.unmapMemory(atOffset: 0, size: region.size) { e5 in
                            log("exp: unmap whole region      -> \(code(e5))")
                            region.mapMemory(a, atOffset: off, size: size) { e6 in
                                log("exp: map A again @top        -> \(code(e6))")
                            }
                        }
                    }
                }
            }
        }
    }

    private func respond(_ el: VZVirtioQueueElement, _ hdr: CtrlHeader, _ type: UInt32, _ body: Data = Data()) {
        var w = Writer()
        w.u32(type)
        w.u32(hdr.flags & (VGPU.flagFence | VGPU.flagInfoRingIdx))
        w.u64(hdr.fenceID)
        w.u32(hdr.ctxID)
        w.u8(hdr.ringIdx)
        w.zeros(3)
        w.append(body)
        let out = w.data.prefix(el.writeBuffersAvailableByteCount)
        do { try el.write(Data(out)) } catch { log("gpu: write response failed: \(error)") }
        el.returnToQueue()
    }

    // MARK: fenced completion order

    /// Fences on one context ring must complete in submission order: the driver signals every
    /// earlier fence on that ring when it sees a later one.
    final class Pending {
        let el: VZVirtioQueueElement
        let hdr: CtrlHeader
        var done = false
        init(el: VZVirtioQueueElement, hdr: CtrlHeader) {
            self.el = el
            self.hdr = hdr
        }
    }

    private var rings: [UInt64: [Pending]] = [:]

    private func ringKey(_ hdr: CtrlHeader) -> UInt64 {
        let ring = (hdr.flags & VGPU.flagInfoRingIdx) != 0 ? UInt64(hdr.ringIdx) : 0
        return (UInt64(hdr.ctxID) << 8) | ring
    }

    private func enqueueFenced(_ el: VZVirtioQueueElement, _ hdr: CtrlHeader) -> Pending {
        let p = Pending(el: el, hdr: hdr)
        rings[ringKey(hdr), default: []].append(p)
        return p
    }

    private func complete(_ p: Pending) {
        p.done = true
        let key = ringKey(p.hdr)
        while let first = rings[key]?.first, first.done {
            rings[key]!.removeFirst()
            respond(first.el, first.hdr, VGPU.respOkNodata)
        }
    }

    /// A destroyed context's fences will never be waited for (a metal-cpp event wait, for one, may
    /// never complete). Return their queue elements now, so a later context that gets the same id
    /// does not queue behind them. Work still running for them completes into nothing.
    private func dropFences(ctx: UInt32) {
        for key in rings.keys where key >> 8 == UInt64(ctx) {
            for p in rings[key] ?? [] {
                p.done = true
                respond(p.el, p.hdr, VGPU.respOkNodata)
            }
            rings[key] = nil
        }
    }
}
