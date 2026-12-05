# Spike results, 2026-11-11

Host: Apple M5 Max, 128 GB, macOS 27.0.1 (26A434), Xcode 27.1. Guest: Debian 13 arm64,
stock kernel 6.12.116+deb13-arm64 (4 KiB pages). One idle `llama-server` was resident on the
host during all runs, so numbers carry some noise. Single runs, not a benchmark suite.

## 1. Does the stock Linux driver bind? Yes

`VZCustomVirtioDeviceConfiguration` with device ID 16, PCI class 0x03/0x80, 2 queues,
`num_scanouts = 0`, `num_capsets = 1`, features VIRGL | RESOURCE_BLOB | CONTEXT_INIT, and
shared-memory region 1. The stock Debian driver reports:

```
[drm] pci: virtio-gpu-pci detected at 0000:00:0a.0
[drm] Host memory window: 0x400000000 +0x200000000
[drm] features: +virgl -edid +resource_blob +host_visible
[drm] features: +context_init
[drm] KMS disabled
[drm] cap set 0: id 24, max-version 1, max-size 88
[drm] Initialized virtio_gpu 0.1.0 for 0000:00:0a.0 on minor 0
```

`/dev/dri/renderD128` appears. No guest kernel changes. VZ negotiates packed virtqueues
(features hi = 0x5).

Gotchas found:
- The VIRGL feature bit must be offered even with no OpenGL support: it gates CONTEXT_INIT,
  EXECBUFFER and HOST3D blobs in the driver.
- Linux 6.12 builds the capset mask with a 32-bit `1 << id`, so capset IDs >= 31 silently fail.
  A real design must register an ID (virtio spec + kernel uapi).
- The fbdev client logs `Failed to register client: -95` with KMS disabled; harmless.
- Swift delegate name is `customVirtioConfiguration(_:didCreateDevice:)`; a near-miss compiles
  with only a warning and the VM powers off immediately.

## 2. Zero-copy: yes

Host `mmap` -> `MTLBuffer(bytesNoCopy:)` -> `VZVirtioSharedMemoryRegion.mapMemory` -> guest `mmap`
of the blob via DRM. Guest CPU writes are seen by the GPU, GPU writes are seen by the guest CPU.

| Test | Result |
|---|---|
| vadd 16M floats (3 x 64 MiB) | PASS; steady state 1.25 ms wall, 0.57 ms GPU |
| in-place increment 256 MiB, 2 passes | PASS; second pass 2.0 ms wall, 1.16 ms GPU |
| copy 1 GiB, verified by guest CPU reading the destination | PASS |

Host counters for the whole run: 4,414 submits, **142,664 bytes** of commands read from the
virtqueue, **2.6 GB** of blob memory shared. The host never copies buffer contents.

Gotchas found:
- Guest pages are 4 KiB, host 16 KiB. The guest library must round blob sizes to 16 KiB so the
  driver's allocator keeps offsets host-page aligned (or use Linux 7.2 `VIRTIO_GPU_F_BLOB_ALIGNMENT`).
- `unmapMemory` only accepts an exact previously-mapped range. Partial unmaps, unmapping the whole
  region, and mapping over a live mapping all return `VZErrorDomain` code 10 (not supported).
  UNMAP_BLOB and UNREF arrive back to back, so the device must track in-flight unmaps and must not
  free pages until the unmap completes (initial bug in this spike).
- First use of a fresh `bytesNoCopy` buffer costs ~5-6 ms (256 MiB); later dispatches don't. llama.cpp
  would pay this once at load.

## 3. Shared region size: 8 GiB max per device

`maximumAllowedSharedMemoryRegionCount` = 1. Tested sizes:

| guest RAM | region | result |
|---|---|---|
| 12 GiB | 1, 2, 4, 8 GiB | boots, driver OK |
| 12 GiB | 10, 12, 16, 24, 32 GiB | VM powers off ~55 ms after start, no firmware output |
| 4 GiB | 12, 16 GiB | powers off |
| 48 GiB | 8 GiB | boots (window at 0xe00000000) |
| 48 GiB | 12 GiB | powers off |

At the time I read this as a fixed limit. It isn't: the 64-bit window moves with guest RAM, and with
4, 12 and 48 GiB of RAM it doesn't start on a 16 GiB boundary, so the 16 GiB BAR that a 10, 12 or
16 GiB region rounds up to can't be placed. [window-and-page-size.md](window-and-page-size.md) has
the rule and the RAM sizes where a 16 GiB region works.
`VZVirtualMachineConfiguration.validate()` accepts these configurations; the VM just stops. That
is worth reporting upstream.

Design consequence: the region is a CPU-access aperture, not GPU memory. GPU-only buffers (weights,
KV cache) live in host memory and don't need to be guest-mapped; weights can be streamed through
the aperture at load time or mapped on the host straight from the model file on the shared folder.

## 4. Round-trip cost

| | guest | native |
|---|---|---|
| empty submit (pure transport), p50 / p99 | 43-47 / 63-75 us | n/a |
| noop dispatch commit+wait, p50 | 144-170 us | 135-144 us |
| noop dispatch, p99 | 224-241 us | 236-275 us |
| copy 1 GiB GPU bandwidth | 524 GB/s | 549-553 GB/s |
| library + 4 pipelines compile from MSL | 1.5 ms (0.3 ms cached) | n/a |

Roughly 10-30 us added per synchronous command buffer. llama.cpp submits a few command buffers per
token at millisecond token times, so transport overhead should be under 1% (inference, untested).

## Not tested

- llama.cpp end to end (the real proof).
- Two devices / two 8 GiB windows in one VM.
- Pause/resume, save/restore, guest reset with work in flight.
- Multiple concurrent guest processes or VMs.
- Malformed or hostile command streams; Metal work in a separate sandboxed process.
