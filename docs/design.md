# Metal compute for Linux containers on Apple silicon

Design document · 2026-11-11 · Status: draft for review

## 1. Summary

Give Linux containers run by apple/container direct access to the host GPU through Metal, so
LLM inference engines (llama.cpp first) run on the GPU from inside an ordinary container or
Kubernetes pod at close to native speed.

The mechanism is a virtio-gpu device implemented in Swift on macOS 27's public
`VZCustomVirtioDevice` API. It exposes one new virtio-gpu *context type* whose command stream is
serialized Metal compute work. The guest uses the stock Linux `virtio_gpu` driver; a small guest
library turns Metal-style calls into that command stream; the host replays it on a real
`MTLDevice` and shares buffers with the guest zero-copy through a virtio shared-memory region.
llama.cpp's existing Metal kernels and op code run unchanged; only its two Objective-C files get a
Linux counterpart.

A throwaway spike (section 4) has already shown the stock driver binding, zero-copy buffers,
correct GPU results, ~10-30 µs added per synchronous command buffer, and 95% of native copy
bandwidth.

## 2. Why

**The problem.** Apple silicon Macs are strong inference machines, but Linux containers on them
have no GPU. Today the only way to use the GPU for a containerized workload is to run the engine
natively on the host and talk to it from the container. LLMKube does exactly that: an
out-of-cluster `metal-agent` supervises native `llama-server`/`mlx-server`/`vllm-swift` processes
and relays them into the cluster. It works, but it means a separate agent to install, run, secure
and upgrade per Mac, and Metal workloads are not ordinary pods.

**Who benefits.**
- LLMKube operators with Macs in their fleets: Metal InferenceServices become regular pods on a
  Mac-hosted Linux node, with no metal-agent.
- Anyone running llama.cpp (or other ggml engines) in containers on a Mac with `container run`.
- Sandboxed agents and dev containers that want the Mac's GPU without leaving the sandbox.

**Demand and prior attempts.**
- apple/container #1511 (open): request for `--gpus` on `run`/`create`, for Compose compatibility.
  Its last comment points at macOS 27's custom Virtio API.
- apple/container Discussion #62 (152 upvotes) and apple/containerization #46, #480: repeated
  requests for GPU access; maintainers asked for concrete use cases.
- apple/container PR #1314 (closed March 2026): a `--gpu` flag that only set environment
  variables for an external vsock MLX daemon. Rejected: "I don't think we want to take in a flag
  that relies on an external tool."
- apple/containerization PR #569 (open, unreviewed since March): attaches Apple's stock
  `VZVirtioGraphicsDeviceConfiguration`, which is a 2D framebuffer with no compute.
- Red Hat's API remoting (llama.cpp `ggml-virtgpu`, guest side merged in PR #18718; host side in
  unmerged virglrenderer MR !1590): forwards ggml calls to a host ggml-metal, ~96% of native token
  generation, but Red Hat documents it as single-tenant, running inside the hypervisor's address
  space, one container at a time.
- libkrun/krunkit and UTM: Vulkan over virtio-gpu (Venus) translated to Metal by MoltenVK or
  KosmicKrisp. llama.cpp reaches 74-80% of native Metal; native Vulkan on MoltenVK is itself only
  75-77%, so the loss is the API translation, not virtualization.
- WWDC26 session 224 introduced custom Virtio devices and names "efficient guest access to machine
  learning accelerators" as a use case.

Of the routes above, forwarding at the Metal level is the one measured closest to native speed.
Other projects that reach the Mac's GPU from Linux are listed in the README's Related work.

## 3. Goals, non-goals, anti-goals

**Goals**
1. A Linux container started with `container run --gpus all ...` can run llama.cpp on the host GPU.
2. Token generation (llama-bench `tg128`) within ~5% of native Metal llama.cpp on the same Mac and
   the same llama.cpp commit; prompt processing (`pp512`) close to native as well. API remoting's
   ~96% is the bar to beat. Each chip is compared with its own native baseline.
3. Models larger than the shared window work (the window is 8 GiB in practice, or 16 GiB in a
   container machine whose memory size allows it, set by the guest's 64-bit PCI window; see
   section 5).
4. Safe with many GPU users at once: each guest process's GPU work is isolated from every other
   guest process (including other pods in the same node VM), from other containers, and from the
   host.
5. Runs on every Apple silicon Mac supported by macOS 27; the window size adapts to what each
   machine allows.
6. Upstreamable: host side in apple/containerization and apple/container using only Apple
   frameworks; guest kernel side uses the stock Linux driver; llama.cpp change acceptable to ggml
   maintainers.
7. Kubernetes path: a Mac-hosted Linux node VM exposes the GPU to pods so LLMKube can schedule
   Metal inference as ordinary pods.

**Non-goals**
- Graphics, display, OpenGL, Vulkan, video decode.
- Any Metal surface beyond what llama.cpp's Metal backend uses (render pipelines, textures, MPS,
  MPSGraph). PyTorch's MPS backend is therefore out of scope.
- MLX in v1 (its Metal backend is C++ on metal-cpp with a JIT mode, so it is a plausible later
  consumer of the same protocol).
- x86_64 guests and Rosetta; macOS hosts before 27; Cloud Hypervisor (Linux host) backend.
- VM save/restore with a GPU attached.

**Anti-goals** (failure even if it technically works)
- Requires separately installed host software or a daemon the user must manage (what sank #1314).
- Requires a patched or out-of-tree guest kernel driver.
- Only safe with one container at a time, or lets one container or pod read another's GPU memory.
  Pods sharing a node VM count as separate containers.
- Adds third-party native libraries to the host side of apple/container.

## 4. Evidence: the spike

Code and full numbers: [`spike-results.md`](spike-results.md). Throwaway; nothing
from it is to be reused without review. M5 Max, 128 GB, macOS 27.0.1, Debian 13 guest with stock
kernel 6.12.

- **Driver binding.** Stock `virtio_gpu` bound to a `VZCustomVirtioDevice` (device ID 16, PCI
  class 0x03/0x80, render-only) and accepted a new context type. `/dev/dri/renderD128` appeared.
- **Zero-copy.** Host `mmap` → `MTLBuffer(bytesNoCopy:)` → `VZVirtioSharedMemoryRegion.mapMemory`
  → guest `mmap` of the blob. vadd over 16M floats, in-place increment over 256 MiB, and a 1 GiB
  copy all verified from the guest. The host read 142 KB of commands over 4,414 submits while
  2.6 GB of buffers were shared without host copies.
- **Round trip.** Empty submit 43-47 µs p50. No-op dispatch commit+wait 144-170 µs in the guest vs
  135-144 µs native. GPU copy bandwidth 524 vs 549-553 GB/s.
- **Window size.** 8 GiB per device in practice (one region per device). Larger sizes pass
  `validate()`, and then the VM powers off ~55 ms after start under EFI boot. The cause turned out
  to be the guest's 64-bit PCI window (section 5); under direct kernel boot, 16 GiB maps when the
  guest memory size plus 2 GiB is a multiple of 16 GiB (apple/container `gpu-shm`, patch `0004`).

## 5. Constraints

Facts the design must respect, from the SDK, the Linux driver, and the spike.

- **macOS 27+ only.** `VZCustomVirtioDevice` and friends are `API_AVAILABLE(macos(27.0))`. The
  feature must be gated with `#available` and the rest of apple/container keeps its current
  deployment target.
- **One shared-memory region per device, 8 GiB in practice.** The region becomes a PCI BAR in the
  guest's 64-bit MMIO window, which is exactly 16 GiB and, for the RAM sizes I measured, starts at
  the guest RAM size plus 2 GiB. A BAR is a power of two and starts on a multiple of its size, so
  8 GiB always fits, and more fits only when the window starts on a 16 GiB boundary (guest RAM of 14 or 30 GiB, for
  example). Under EFI boot a region that doesn't fit powers the VM off; under direct kernel boot
  (`VZLinuxBootLoader`, as apple/container uses) virtio-gpu comes up without the region and nothing
  reports an error. Guest page size makes no difference. Details:
  [window-and-page-size.md](window-and-page-size.md). Treat the region as a CPU-access aperture, not
  as GPU memory.
- **Mapping rules.** `mapMemory`/`unmapMemory` take host-page-aligned (16 KiB) offsets and sizes.
  Unmap must name exactly a previously mapped range; partial unmaps and overlapping maps fail with
  `VZErrorDomain` code 10.
- **Page size mismatch.** Debian/Ubuntu arm64 kernels use 4 KiB pages; the host uses 16 KiB. Every
  mappable blob must be a multiple of 16 KiB so the driver's offset allocator stays 16 KiB aligned
  (Linux 7.2 adds `VIRTIO_GPU_F_BLOB_ALIGNMENT`, which the device may also offer).
- **Driver gating.** The device must offer `VIRTIO_GPU_F_VIRGL` even though it implements no
  OpenGL: that bit gates CONTEXT_INIT, EXECBUFFER and HOST3D blobs. Also offer RESOURCE_BLOB and
  CONTEXT_INIT; `num_scanouts = 0` (render-only).
- **Context-type ID must be < 31.** Linux (6.12 through 7.4-rc2) builds the capset mask with a
  32-bit `1 << id`. The spike used 24 provisionally; a real ID must be registered.
- **Guest kernel.** Needs `CONFIG_DRM_VIRTIO_GPU`. apple/container's recommended default kernel is
  Kata's 6.18.56 build (`ContainerSystemConfig.swift`); containerization's own kernel config
  (6.18.5) has `CONFIG_DRM=y` but `# CONFIG_DRM_VIRTIO_GPU is not set`.
- **Device threading.** VZ calls the device delegate on one serial queue. That queue must never
  block on GPU work.
- **TOCTOU.** Read each virtqueue element's guest memory once, into a private copy, and parse only
  the copy.
- **Process model.** Each apple/container container runs in its own VM inside its own runtime
  helper process (`container-runtime-linux`). The device delegate runs in that process. VZ offers
  no handle to guest RAM that a different process can use.
- **Project process.** apple/containerization CONTRIBUTING requires an issue with an agreed plan
  and a maintainer's acknowledgment before code for non-trivial changes, signed commits, and that
  every AI-assisted line be explainable by the contributor.

## 6. Architecture

```
 Linux guest (one VM per container)                 macOS host
 ─────────────────────────────────                  ─────────────────────────────────────────
 llama-server
   ggml-metal ops + .metal kernels (unchanged)
   Linux ggml-metal device/context  ──┐
                                      │ Metal-style calls
 guest client library (C)  ───────────┘
   context init · blobs · command stream · fences
      │ ioctl (DRM virtgpu)
 stock virtio_gpu driver ── virtqueue ──────────►  container-runtime-linux (VM process)
      │                                              MetalGPUDevice (VZCustomVirtioDevice)
      │                                                virtio-gpu control queue, blobs, fences,
      │                                                shared-memory window management
      │                                                    │ commands + shared memory
      │                                              Metal executor (sandboxed helper process)
      │                                                MTLDevice · libraries · pipelines ·
      │                                                command buffers · residency
 mapped blob (aperture) ◄──── same physical pages ────►  MTLBuffer (bytesNoCopy)
                                                         unmapped blobs: GPU-only MTLBuffers
```

## 7. Components

### 7.1 Host device (apple/containerization)

A virtio-gpu device built on `VZCustomVirtioDeviceConfiguration`, attached through
`VZVirtualMachineConfiguration.customVirtioDevices`:

- Device ID 16, PCI class 0x03 subclass 0x80, two queues (control, cursor; cursor is drained and
  ignored), features VIRGL | RESOURCE_BLOB | CONTEXT_INIT (plus BLOB_ALIGNMENT if the guest
  accepts it), device config `num_scanouts = 0`, `num_capsets = 1`.
- One capset: the Metal context type. Its capset data carries the protocol version and the
  device properties the guest needs (section 7.3).
- Shared-memory region ID 1 (`VIRTIO_GPU_SHM_ID_HOST_VISIBLE`), used only as the aperture for
  guest-mappable blobs. Its size is a host setting with a conservative default chosen from the M1
  measurements, never larger than what has been verified to boot on that class of machine.
- **Per-context aperture quota.** The aperture is shared by every guest process in the VM, and the
  guest driver's offset allocator is global, so the host enforces each context's share: a
  RESOURCE_MAP_BLOB that would take a context over its quota fails, and the guest falls back to
  unmapped (GPU-only) blobs plus staging.
- Control-queue commands handled: GET_CAPSET_INFO, GET_CAPSET, CTX_CREATE, CTX_DESTROY,
  CTX_ATTACH/DETACH_RESOURCE, RESOURCE_CREATE_BLOB (HOST3D only), RESOURCE_MAP_BLOB,
  RESOURCE_UNMAP_BLOB, RESOURCE_UNREF, SUBMIT_3D, GET_DISPLAY_INFO (empty). Everything else
  returns `ERR_UNSPEC`.
- **Async completion and fence order.** SUBMIT_3D is handed to the executor and the virtqueue
  element is held until the work completes; the device queue never waits. The driver signals every
  fence up to the completed ID per context ring, so responses for fenced commands on one ring must
  be returned in submission order even if work finishes out of order.
- **Mapping management.** The device tracks every live mapping by exact range. UNMAP_BLOB and
  UNREF arrive back to back; a second unmap of the same range must not be issued and pages must not
  be freed until the in-flight unmap completes (a real bug found in the spike).
- **Lifecycle.** Reset and stop drop all contexts and blobs (after in-flight work completes).
  Pause/resume let in-flight GPU work finish. `supportsSaveRestore = false`.
- **Driver detection.** If the guest driver has not reached DRIVER_OK within a bounded time after
  boot, the container start fails with a clear error naming the kernel requirement, instead of the
  workload silently falling back to CPU.

### 7.2 Metal executor and isolation

The Metal work (shader compilation, pipeline creation, command encoding and submission) runs in a
**separate, sandboxed executor process per guest GPU context** (one per guest process that opens
the GPU), not in the VM process. Reasons:

- Guest-supplied MSL goes through Apple's shader compiler, and the command stream parser faces a
  hostile guest. A compromise should land in a process with no file, network or credential access.
- A Metal shader can address anything in its own process's GPU address space; Metal does not bound
  device pointers to the buffers bound to a dispatch. Per-container processes would isolate
  containers from each other, but pods sharing a Kubernetes node VM would share one process, and
  one pod's kernel could read another pod's weights or KV cache (which holds user prompts). One
  process per context makes the isolation boundary the guest process, in both deployment shapes.
- Blobs are owned by the context that created them (HOST3D blobs already carry a context ID).
  Sharing a blob between contexts is not supported in v1; llama.cpp does not need it.
- Cost: one executor process per context, created at CTX_CREATE. Its startup time and memory
  overhead are measured in M1.

- Blob memory is allocated as shared memory (for example a Mach memory entry or POSIX shm) mapped
  into both processes: the VM process maps it into the guest window, the executor wraps it with
  `newBufferWithBytesNoCopy`. Neither process touches guest RAM directly.
- The VM process forwards each SUBMIT_3D payload (already copied out of the virtqueue) to the
  executor and gets completions back.
- The transport between the two processes is left to the builder (XPC, or a shared ring with a
  doorbell), but its added latency must be measured against the in-process prototype. If the cost
  is material, the out-of-process requirement is a decision for the maintainers, with numbers.
- Milestone 1 may run the executor in-process; nothing goes upstream that way without that
  decision being made explicitly.

### 7.3 Metal context protocol (v1)

The command stream inside SUBMIT_3D for the Metal context type. Little-endian, 4-byte aligned
records `{u32 op, u32 length}`. Its specification document lives in apple/containerization next to
the device and is versioned; capability bits in the capset let both sides evolve.

The op set mirrors what llama.cpp's Metal backend actually uses (counted from
`ggml-metal-device.m` and `ggml-metal-context.m` at llama.cpp `5d4c8eeb24`; about 40 Metal
selectors):

| Area | Metal used by ggml-metal | Protocol |
|---|---|---|
| Device | `supportsFamily`, working-set size, max buffer, threadgroup memory, unified memory, bfloat/tensor support | Reported in capset data; no op |
| Buffers | `newBufferWithLength`, `newBufferWithBytesNoCopy`, `newBufferWithBytes`, `contents` | HOST3D blobs: *mapped* (in the aperture, guest CPU-visible) or *unmapped* (GPU-only) |
| Libraries | `newLibraryWithSource` with compile options (macros, language version) | `LIBRARY_SOURCE` with options |
| Pipelines | `newFunctionWithName` + `MTLFunctionConstantValues` (`setConstantValue`), `newComputePipelineStateWithFunction` | `PIPELINE` with constants; reply carries max threads per threadgroup, execution width, static threadgroup memory |
| Command buffers | `commandBuffer(WithUnretainedReferences)`, `enqueue`, `commit`, `waitUntilCompleted`, `addCompletedHandler`, `status`/`error` | One command buffer per SUBMIT_3D, with a guest sequence number fixing enqueue order; completion via the virtio-gpu fence; errors via the reply channel |
| Compute | `computeCommandEncoder(WithDispatchType:)` serial/concurrent, `setComputePipelineState`, `setBuffer`, `setBytes`, `setThreadgroupMemoryLength`, `dispatchThreadgroups`, `memoryBarrierWithScope`, debug groups | Matching ops; debug groups may be dropped |
| Blit | `blitCommandEncoder`, `copyFromBuffer`, `fillBuffer` | `COPY`, `FILL` |
| Events | `newSharedEvent`, `encodeSignalEvent`, `encodeWaitForEvent`, `waitUntilSignaledValue` | Event objects + signal/wait ops + host-side wait |
| Residency | `newResidencySetWithDescriptor`, `addAllocation`, `requestResidency`, `endResidency` | Host-managed per context; no guest op |

- **Replies.** Queries (pipeline properties, errors, event values) are answered through a small
  per-context reply blob mapped in the aperture, written by the host before the fence signals.
- **Handles** (libraries, pipelines, events) are per-context IDs chosen by the guest; blobs are
  virtio-gpu resource IDs.
- **Validation.** Every record is bounds-checked against its length, every handle and resource
  against the context's own tables, every buffer binding against the blob size, dispatch sizes
  against pipeline limits. Unknown ops fail the command buffer, not the device.
- **Limits per context:** maximum blob bytes, objects, command-buffer size and in-flight command
  buffers. Exceeding them fails the operation with an error the guest can report.

### 7.4 Guest client library

A small C library with no dependencies beyond the kernel's DRM uapi headers (no libdrm needed):
open the render node, check the capset, `CONTEXT_INIT`, create mapped/unmapped blobs (rounded to
16 KiB), serialize commands, submit with `EXECBUFFER`, wait on fences, read replies. It owns the
aperture budget (how much of the window this process maps at once) and must work with a window as
small as 2 GiB, falling back to unmapped blobs plus staging when its quota is exhausted.

It starts in its own repository so it can iterate quickly and be vendored into llama.cpp (and later
MLX). Its long-term home is open (section 10).

### 7.5 llama.cpp backend port

Replace llama.cpp's two Objective-C files with Linux implementations of the same C interface
(`ggml-metal-device.h`, `ggml-metal-context.h`) built on the guest client library. Everything else
in `ggml/src/ggml-metal/` (ops, fusion, tuning, `.cpp` device code, `.metal` kernels) is reused
unchanged.

- **Kernels.** Embedded MSL source, compiled on the host from source (`library_init_from_source`
  already exists). Metal caches compiled shaders (spike: 1.5 ms first, 0.3 ms cached).
- **Buffers.** ggml-metal already has *shared* (CPU-visible, `is_host`) and *private* (GPU-only,
  uploads/downloads through blits) buffer types. On Linux: shared → mapped blobs inside the
  aperture budget; private → unmapped blobs. Model weights go to private buffers; compute and I/O
  buffers to shared. The *mapped* buffer type (`buffer_from_host_ptr` over an mmap'd model file)
  is not available, because guest memory is not GPU-visible.
- **Loading large models.** Weights stream from the model file through a mapped staging blob and a
  host-side copy into private buffers. Guest RAM no longer has to hold the weights, so a large
  model can run in a container with modest guest memory. (Mapping the model file on the host
  directly is a later optimization.)
- **Command buffers.** llama.cpp encodes `n_cb + 1` command buffers in parallel threads and relies
  on enqueue order. Encoding is local to the guest, so this works as-is; the client submits in
  enqueue order using the sequence number.
- **Build switch.** Selected when `GGML_METAL=ON` on Linux (exact option name to agree with ggml
  maintainers).
- **Correctness gate.** `test-backend-ops` must pass for every op that passes on native Metal at
  the same commit.

### 7.6 apple/containerization integration

- A first-class option on `VMConfiguration` (alongside `nestedVirtualization`) requesting the GPU
  device. Backends that can't provide it return `ContainerizationError(.unsupported)`, as
  `nestedVirtualization` already requires. The VZ backend attaches the device on macOS 27+; Cloud
  Hypervisor reports unsupported.
- Enable `CONFIG_DRM_VIRTIO_GPU=y` in `kernel/config-arm64`.
- `LinuxContainer` (single container per VM) already mounts devtmpfs on `/dev`, so
  `/dev/dri/renderD128` appears in the container with no OCI changes. `LinuxPod` uses a tmpfs
  `/dev` and needs the render node added explicitly; pods are not required for v1.

### 7.7 apple/container integration

- CLI: `--gpus` on `run` and `create`, accepting the Docker-compatible values that make sense with
  one GPU (`all`, `1`), answering #1511 and Compose. Other values fail with a clear error.
- `ContainerConfiguration` field plumbed through the runtime helper the same way
  `virtualization`/`rosetta` are (`RuntimeService.swift`).
- Clear errors for: macOS < 27, a guest kernel without the driver (with the fix: a GPU-capable
  kernel via `container system kernel set`), and the Cloud Hypervisor backend.
- **GPU memory budget.** Blob memory is host memory outside the VM's RAM, so it needs its own
  limit. Default: the Metal device's recommended working-set size (what a native process gets),
  with an option to cap it per container.
- Documentation, and later `container cluster create --gpus` so cluster nodes get the device.

### 7.8 Kubernetes and LLMKube (later phase, separate design)

Inside a GPU-enabled node VM: a device plugin advertising a shareable GPU resource and mounting
`/dev/dri/renderD128` into pods; a llama.cpp image built with the Linux Metal backend; LLMKube
schedules Metal InferenceServices as pods requesting that resource. Getting a Mac-hosted node VM to
join an existing remote cluster (today `container cluster` only builds local clusters) is new work
and gets its own design.

## 8. Security model

Threat: a malicious or compromised guest.

- **Parsing.** Copy each request out of guest memory once; parse only the copy; bounds-check
  everything; fail the command buffer, not the device.
- **Shader compiler and GPU driver.** Guest-supplied MSL is compiled and run on the host GPU. This
  is the same exposure a browser has with WebGPU/WebGL. On the metal-cpp path it is contained by
  running it in a sandboxed executor process per guest GPU context (7.2). The `mtlv` path still
  compiles and runs guest MSL in the device's own process.
- **Memory isolation.** On the metal-cpp path, each guest GPU context has its own executor process,
  and Metal's per-process GPU address spaces separate contexts, whether they are in different
  containers or in different pods of one node VM. On the `mtlv` path every context of a VM shares
  the device's process and one GPU address space, so a shader can forge a pointer into another mtlv
  context's buffers; the device therefore takes one mtlv tenant at a time unless the operator opts
  in (`--allow-shared-mtlv`, or `--gpu-allow-shared-mtlv` in apple/container), and shared tenants are
  not isolated from each other. On both paths a guest names blobs by number and may use only those
  its own context created (checked by id and by the context's generation, so ids reused after a
  guest reboot don't match).
- **The guest kernel is trusted.** It assigns context ids; a process with root in the VM (for
  example a privileged pod on a node VM) can act as any context of that VM.
- **Resource exhaustion.** Limits per VM: contexts (64), executor processes (32), blobs (16,384),
  blob bytes (the device's recommended working set), 64 MiB per request, 32 outstanding command
  buffers per context, and a command queue per context, so one context's waiting work never holds up
  another's. A blob counts until its memory is freed (a running command buffer keeps it after the
  guest's unref), and writes to an executor run on its own queue, capped at 128 MiB waiting. Not
  yet: a per-container GPU memory budget beyond the blob limits (a metal-cpp executor's own
  allocations are not counted). GPU hangs surface as
  command-buffer errors (Metal's own watchdog); the container sees an error, other containers
  continue.

## 9. Milestones

- **M0: spike.** Done (section 4).
- **M1: end-to-end prototype.** Protocol v1, host device + executor (in-process allowed),
  guest client library, llama.cpp port. Proof: `test-backend-ops` passing and llama-bench numbers
  vs native for an 8B and a >8 GiB model. Run against a containerization fork or a spike-style
  standalone host, whichever is faster to iterate on. First step: measure the largest window that
  boots under direct kernel boot (`VZLinuxBootLoader`, as apple/container uses) on every available
  Mac, and take a native baseline per chip.
  Status: done in both, with protocol v2. `test-backend-ops` identical to native and generation at
  parity on an M5 Max and an M6 ([poc-results.md](poc-results.md)). The region limit is the
  guest's 64-bit PCI window under both boot paths ([window-and-page-size.md](window-and-page-size.md)).
- **M2: upstream proposal.** Open an issue on apple/container linking #1511 and Discussion #62
  with this design and the M1 numbers; get a maintainer to acknowledge the plan. In parallel: have
  `validate()` reject a region the guest's 64-bit window can't hold; send the Linux `1ULL << id`
  capset-mask fix; request a virtio-gpu capset ID.
- **M3: upstream PRs** in the order maintainers agree: containerization (kernel config,
  `VMConfiguration` option, device, executor, protocol spec, tests), container (`--gpus`, docs),
  llama.cpp (Linux Metal backend).
- **M4: LLMKube.** GPU node VM, device plugin, scheduling (separate design).
  Status: POC done. LLMKube 0.10.17, unmodified, serves from a pod on a single-node microk8s
  `container machine` ([../k8s](../k8s)); joining an existing cluster as a worker is next.

## 10. Decisions and open questions

**Decided**
- Metal directly; no Vulkan translation.
- Scope: LLM inference for LLMKube; compute only; llama.cpp first.
- A Mac contributes a GPU-enabled Linux node VM to the cluster; metal-agent not needed for these
  workloads.
- Success bar: token generation within ~5% of native; anti-goals in section 3.
- Spike before design (done).

**Current choices (open to change)**
- Host device in apple/containerization, Swift, Apple frameworks only, macOS 27+.
- virtio-gpu transport with a new context type; no new guest kernel driver.
- Protocol versioned and specified in apple/containerization; requests copied once and validated.
- Metal executor in a sandboxed process per guest GPU context before upstreaming (isolation
  boundary is the guest process, so pods in one node VM are isolated too); in-process allowed in M1.
- Supported hardware: every Apple silicon Mac on macOS 27; window size is a configurable host
  setting with a conservative default, and the guest copes with windows down to 2 GiB.
- First-class `VMConfiguration` option rather than only a `VZInstanceExtension`.
- CLI spelling `--gpus` (Docker-compatible subset) rather than `--gpu`.
- Guest client library starts in its own repository.
- llama.cpp port replaces the two Objective-C files; weights in private (unmapped) buffers loaded
  through a staging blob.
- Default per-container GPU memory budget = the device's recommended working-set size.
- Commits go out under the contributor's own identity, signed, per apple/* contributing rules.

**Left to the builder**
- Wire encoding details, op numbering, reply blob layout, error codes.
- Transport between VM process and executor; shared-memory mechanism.
- Aperture budget policy and staging-chunk sizes.
- Thread model in the guest client; how sequence ordering is enforced.
- Test fixtures (VZ classes can't be instantiated in unit tests, so the device logic needs a seam
  over the queue/element types), fuzzing of the parser.
- Whether events are needed for llama.cpp's single-GPU paths in v1 or can be implemented as
  synchronization fallbacks, as long as `test-backend-ops` and llama-bench pass.

**Open, for maintainers or later**
- Final home of the guest client library (apple/containerization as a reference client, llama.cpp
  vendored copy, or a standalone repository).
- Registered capset ID and the protocol's name.
- Whether Apple ships a GPU-capable default kernel, or users opt in with a separate kernel.
- Whether a larger aperture (or multiple devices) becomes available in later macOS releases.

## 11. References

- Spike and POC results: [spike-results.md](spike-results.md), [poc-results.md](poc-results.md)
- SDK headers: `Virtualization.framework/Headers/VZCustomVirtioDevice*.h`, `VZVirtioQueue*.h`,
  `VZVirtioSharedMemoryRegion*.h` (macOS 27 SDK)
- Linux: `drivers/gpu/drm/virtio/virtgpu_{kms,ioctl,vq,vram}.c`, `include/uapi/linux/virtio_gpu.h`
- llama.cpp `ggml/src/ggml-metal/` at `5d4c8eeb24`
- apple/container #1511, #1314, Discussion #62; apple/containerization #46, #480, #569
- WWDC26 session 224; Red Hat API remoting (llama.cpp PR #18718, virglrenderer MR !1590);
  libkrun/krunkit; rderaison/bromure feasibility study
