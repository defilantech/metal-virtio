# apple/container with `--gpus`

The metal-virtio device running inside apple/container instead of the standalone VZ host in
`host/`. Fifteen patches against apple/container **1.8.0** (`762220b3`, which pins containerization
**0.60.1**). Prototype.

## What the patches do

`0001` attaches the device:

- Adds a `ContainerMetalGPU` target: `VirtioGPU.swift`, `MetalExecutor.swift` and `Protocol.swift`
  are the files from `host/Sources/mvgpu-host/`, unchanged except that log lines go to the runtime
  helper's logger. `MetalGPUExtension.swift` is new.
- The device is a containerization `VZInstanceExtension` that appends the custom virtio device in
  `configureVZ`. `LinuxContainer` builds its `VMConfiguration` without extensions, so
  `RuntimeService` wraps `VZVirtualMachineManager` and appends the extension when the container
  asked for the GPU. containerization itself is unchanged.
- `container run/create --gpus all|1`, `container machine create --gpus all|1`, and
  `container machine set gpu=true|false`. Stored as `ContainerConfiguration.gpu` and
  `MachineConfig.gpu` (both decode to `false` when absent).
- 8 GiB host-visible shared-memory window per VM (`0004` makes it settable).

`0002` brings the device up to the host as of 2026-11-14:

- The metal-cpp guest path (Apple's metal-cpp headers, unmodified, in the guest): the `MsgExec`
  target, with `mtlcpp_wire.h` and the generated tables vendored beside it from
  `poc/mtlcpp/runtime` and `host/Sources/MsgExec`.
- One executor process per guest context (`mvgpu-exec`, `ExecIPC`), under a deny-by-default
  sandbox. The Makefile stages, signs and archives it next to `container-runtime-linux`, where the
  device looks for it. The `mtlv` path still runs in the runtime helper.

`0003` brings in the 2026-11-22 security hardening of `host/` (see [../SECURITY.md](../SECURITY.md)):

- The device and executor files as in `host/`, plus `Limits.swift`: ownership by id and generation,
  every guest value checked before Metal and before arithmetic, limits per VM, a command queue per
  context, executors ended on destroy and reset, the executor's private directory and narrower
  sandbox, and the allowlist without lifetime or introspection selectors, with object arguments
  checked against their declared class or protocol. `scripts/check-vendored.sh <fork>` checks the
  copies file for file (the only accepted differences are in `scripts/vendored/`).
- One mtlv tenant per VM by default. `--gpu-allow-shared-mtlv` (`container run/create`, `container
  machine create`) or `container machine set gpu-shared-mtlv=true` shares it; shared mtlv tenants
  are not isolated from each other. Stored as `ContainerConfiguration.gpuSharedMtlv` and
  `MachineConfig.gpuSharedMtlv` (both decode to `false` when absent).
- The runtime helper raises its open-file limit for the blob and executor caps.

`0004` lets a machine set the size of the shared-memory region:

- `container machine set --name <machine> gpu-shm=<GiB>`, 1, 2, 4, 8 or 16 (default 8). Stored as
  `MachineConfig.gpuShmGiB` and `ContainerConfiguration.gpuShmGiB` (both decode to 8 when absent).
- The region is a PCI BAR in the guest's 64-bit MMIO window, which starts at the guest memory size
  plus 2 GiB ([../docs/window-and-page-size.md](../docs/window-and-page-size.md)), so 16 GiB fits only
  when that start is a multiple of 16 GiB. Validation refuses `gpu-shm=16` unless memory plus 2G is a
  multiple of 16G (14G and 30G are tested). The runtime checks the same rule again whenever it starts
  the VM, so a configuration that didn't come through `machine set` is caught too. Set it before the machine's first
  boot, or stop the machine first: the region is sized when the VM starts.
- Qwen4-35B-A3B at a 512K context needs it (`../k8s/manifests/33-qwen4-35b-a3b.yaml`): its KV cache
  and compute buffers come to about 8.3 GiB, plus the MTP draft context.

`0005` moves the `mtlv` path (llama.cpp) onto the same per-context sandboxed `mvgpu-exec` processes:

- Adds the `MtlvExec` target (vendored from `host/Sources/MtlvExec`), linked into `mvgpu-exec`, and
  syncs `ContainerMetalGPU`, `ExecIPC` and `mvgpu-exec` with `host/`.
- Tracks cross-process blob budget leases (`EXEC_MSG_BLOB_FREED`) so blobs held by in-flight work in
  an executor stay counted until freed or the executor exits.
- Removes the single-tenant `mtlv` limit and `--gpu-allow-shared-mtlv` / `gpu-shared-mtlv`: multiple
  `mtlv` contexts now run concurrently in separate GPU address spaces.

`0006` validates the shared-memory region across every path before boot:

- Adds `--gpu-shm <GiB>` to `container run/create` and `container machine create` (default 8),
  refusing sizes that can't map before fetching the image.
- Syncs `VirtioGPU.swift` with `host/` (`MetalVirtioGPU.validateSharedMemory`), validates in
  `MetalGPUExtension.configureVZ` against the actual `VZVirtualMachineConfiguration`, and reuses the
  same helper from `RuntimeService` so every path names the working region and memory sizes.

`0007` adds a per-container GPU memory budget:

- Adds `--gpu-memory <size>` to `container run/create` and `container machine create`, and
  `container machine set --name <machine> gpu-memory=<size>` (empty value resets to Metal's
  recommended working set). Stored as `ContainerConfiguration.gpuMemoryBytes` and
  `MachineConfig.gpuMemory` (both decode to `nil` when absent).
- Counts both virtio-gpu blobs and private `metal-cpp` allocations created inside `mvgpu-exec`
  (buffers, textures, heaps, acceleration structures, tensors) against the budget, clamps the
  working-set size reported to guests (`caps`, `MEMORY_INFO`, `recommendedMaxWorkingSetSize`), and
  logs the configured budget at device attach and context creation.

`0008` adds per-context GPU memory, shared-aperture, and blob-count quotas for shared node VMs:

- Adds `--gpu-ctx-memory <size>`, `--gpu-ctx-aperture <size>`, and `--gpu-ctx-blobs <count>` to
  `container run/create` and `container machine create`, plus `gpu-ctx-memory`, `gpu-ctx-aperture`,
  and `gpu-ctx-blobs` to `container machine set` (empty value resets to uncapped beyond VM limits).
- Enforces per-context GPU memory (blobs + private `metal-cpp` allocations), blob count, and live
  shared-memory aperture mappings (returning `VIRTIO_GPU_RESP_ERR_OUT_OF_MEMORY` on map overflow),
  keyed by context generation so lingering resources from a destroyed context never charge a
  recreated one.

`0009` adds host-enforced Kubernetes pod quota grants:

- Adds `--gpu-quota-admin-key <path>` to `container run/create` and `container machine create`, and
  `gpu-quota-admin-key=<path>` to `container machine set` (empty value disables enforcement).
- When configured, unattached contexts are fail-closed (limited to 2 tiny bootstrap blobs for
  `MTLV_OP_SETUP` and `MTLV_OP_QUOTA_ATTACH` or admin `MTLV_OP_QUOTA_GRANT`/`REVOKE`), and all DRM
  contexts attached to the same 32-byte pod token share one memory, aperture, blob-count, and
  context-count `QuotaGroup`. See [../docs/k8s-gpu-scheduling.md](../docs/k8s-gpu-scheduling.md).

`0010` adds per-context active command-buffer shaping:

- Adds `--gpu-ctx-max-active-cbs <count>` to `container run/create` and `container machine create`,
  and `gpu-ctx-max-active-cbs=<count>` to `container machine set` (empty value disables shaping).
- Caps how many command buffers a context can have actively dispatched into Metal at once, queuing
  additional submissions (up to `maxInFlightPerContext = 32`) in FIFO order on the host device
  queue and draining queued buffers cleanly on destroy or reset.

`0011` optimizes `MsgExec` hot-path dispatch for high-message-count metal-cpp workloads (such as MLX):

- Syncs `Sources/MsgExec/MsgExec.m` with `host/Sources/MsgExec/MsgExec.m`: direct typed
  `objc_msgSend` fast paths for the 10 hottest Metal signatures (strictly after allowlist,
  argument-type, object-class/protocol, and index-range checks), 1-entry MRU `(class, method)`
  caching on `MXName`, verified protocol-conforming `Class` caching in `arg_type_ok`, lazy stack
  initialization, and lazy batch buffer copying when a blocking wait parks off-queue.

`0012` adds `MsgExec` host-backed buffer transfer operations for >8/16 GiB `metal-cpp` / MLX workloads:

- Syncs `Sources/MsgExec/MsgExec.m` and `Sources/MsgExec/mtlcpp_wire.h` with `host/` and
  `poc/mtlcpp/runtime`: adds `__mtlcpp_bufferWrite` and `__mtlcpp_bufferRead` (`MTLCPP_MSG_FUNCTION`)
  with strict handle, `MTLBuffer`, non-private storage, blob, and overflow-safe bounds checks so
  Tier-2 host-backed shared `MTLBuffer`s outside the virtio-gpu PCI BAR can stream CPU data through
  a reusable staging blob.

`0013` pins non-mappable GPU-only weight blobs with best-effort `mlock`:

- Syncs `Limits.swift`, `MetalExecutor.swift`, and `VirtioGPU.swift` with `host/`: passes `mappable`
  to `createResource`, calls best-effort `mlock` for non-mappable weight blobs when `pinWeightBlobs`
  is enabled (default on, bounded by `--gpu-memory`, opt-out via `MVGPU_PIN_WEIGHTS=0`), and
  `munlock`s on deallocation.

`0014` optimizes `ExecIPC`, pre-warms a standby executor, and advertises `VIRTIO_GPU_F_BLOB_ALIGNMENT`:

- Syncs `ExecIPC.c`, `ExecutorProcess.swift`, `MetalExecutor.swift`, `Protocol.swift`, and
  `VirtioGPU.swift` with `host/`: uses single-syscall `writev` (and 2-iov `sendmsg` when passing an
  fd) with 256 KiB Unix socket buffers, pre-warms one standby `mvgpu-exec` process on `DRIVER_OK`
  (replenished on claim and cleaned up on reset), and advertises `VIRTIO_GPU_F_BLOB_ALIGNMENT`
  (feature bit 5 + `blob_alignment` in config space) for Linux 7.2+ guests.

`0015` hardens `MsgExec` `MTL4ArgumentTable` bounds and shader compile error diagnostics:

- Syncs `Sources/MsgExec/MsgExec.m` with `host/Sources/MsgExec/MsgExec.m`: captures each
  `MTL4ArgumentTable`'s own descriptor bind counts (`maxBufferBindCount`, `maxTextureBindCount`,
  `maxSamplerStateBindCount`) and enforces them on slot writes, and scrubs `NSError` diagnostics
  returned by `newLibraryWithSource:...` (both synchronous and completion handler paths) to keep
  only `program_source:` blocks.

The guest needs a kernel with `CONFIG_DRM_VIRTIO_GPU`; container's default kernel (Kata's) doesn't
have it. See [../kernel](../kernel).

## Build and run

```sh
git clone --branch 1.8.0 https://github.com/apple/container.git && cd container
git am /path/to/metal-virtio/container/*.patch
make BUILD_CONFIGURATION=release build
make BUILD_CONFIGURATION=release DEST_DIR="$PWD/" SUDO= ALLOW_MISSING_CLUSTER_SHIM=true install  # installs into ./bin and ./libexec, no sudo
bin/container system start --install-root "$PWD" --enable-kernel-install

bin/container run --rm --gpus all --kernel /path/to/vmlinux-arm64-gpu \
  docker.io/library/debian:trixie-slim ls -l /dev/dri
```

`ALLOW_MISSING_CLUSTER_SHIM=true` skips 1.8.0's `cluster-shim` container build (which otherwise stops
running container services to compile a Linux binary only needed by `container cluster`).

Pass `--install-root`. On a Mac that also has a stock apple/container (Homebrew, the installer),
launchd can keep running the stock API server and plugins registered by an earlier `system start`,
and then nothing has the device: `--gpus` is dropped without an error, the VM boots without a GPU,
and the runtime helper logs no `gpu:` lines. Check with
`ps -p $(pgrep -x container-apiserver) -o comm=`; if it isn't this tree's `bin/container-apiserver`,
stop the stock one (`launchctl bootout gui/$(id -u)/<label>` for each `com.apple.container.*`
label in `launchctl list`) and start again.

Use a release build. Both the `mtlv` and metal-cpp paths run in one sandboxed `mvgpu-exec` process
per guest context. For any GPU machine whose guest you do not trust, and always for one that joins a
cluster, use `--home-mount none` (see [../k8s/README.md](../k8s/README.md)). Device log lines appear
in `bin/container system logs` as `gpu: ...` (device created, `DRIVER_OK`, per-VM stats on stop).

llama.cpp in a container, with the image from [../k8s/image](../k8s/image):

```sh
bin/container run --rm --gpus all --kernel /path/to/vmlinux-arm64-gpu --cpus 8 --memory 16g \
  -v /path/to/models:/models:ro --entrypoint /app/llama-bench llmkube-llama-mtlv:dev \
  -m /models/Qwen3-8B-Q4_K_M.gguf -p 512 -n 128 -r 3
```

Results: [../docs/poc-results.md](../docs/poc-results.md#in-applecontainer). A `container machine`
with `--gpus` as a worker in an existing Kubernetes cluster: [../k8s/join](../k8s/join).

## Not done

- New files have no Apache license headers yet.
- `container cluster` nodes don't take `--gpus`.
