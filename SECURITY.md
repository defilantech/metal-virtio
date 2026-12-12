# Security

metal-virtio is a prototype. It gives a Linux guest a path to the Mac's GPU, which makes the guest's
code the attacker and the Mac, and every other guest, the target. This file says what protects what,
what I assume, and what is not done yet.

## Reporting a vulnerability

Please report anything that lets a guest reach the host, another guest, or more of the Mac than this
file says, privately through this repository's security advisories ("Report a vulnerability" on the
Security tab), not in a public issue. I'll answer there.

## Threat model

The attacker is any process in the Linux VM: a program in a `--gpus` container, or a pod on a node
VM. It can send the device anything, in any order. The targets are the Mac (its files, processes,
network and memory), the device's process, and other guest contexts' GPU memory.

## What protects what

**The device** (`mvgpu-host`, or the runtime helper in apple/container):

- Copies each request out of guest memory once and parses only the copy. A bad request fails that
  request (a query error, a failed command buffer), never the device.
- Checks the guest values it parses (blob numbers, offsets, sizes, dispatch sizes, threadgroup memory,
  function-constant indexes, compile macros) before they reach Metal or an addition: Metal does not
  range-check its arguments in release builds, several of its checks are assertions that end the
  process, and Swift traps on overflow.
- A guest names blobs by number and may use only those its own context created, checked by id and
  by the context's generation, so ids Linux reuses after a guest reboot don't match.
- Limits per VM: 64 contexts, 32 executor processes, 16,384 blobs, GPU memory budget defaulting to
  the device's recommended working set (configurable per container/machine via `--gpu-memory` /
  `gpu-memory=...`), 64 MiB per request, 32 outstanding command buffers per context, and a command
  queue per context. For shared Kubernetes node VMs, optional per-context quotas (`--gpu-ctx-memory`
  / `gpu-ctx-memory=...`, `--gpu-ctx-aperture` / `gpu-ctx-aperture=...`, and `--gpu-ctx-blobs` /
  `gpu-ctx-blobs=...`) cap each context's GPU memory, mapped shared-memory aperture, and blob count
  so one context cannot starve co-located contexts. For multi-pod Kubernetes nodes where an
  unprivileged pod might open multiple `/dev/dri/renderD128` descriptors, `--gpu-quota-admin-key` /
  `gpu-quota-admin-key=...` switches the device into fail-closed pod-grant mode: unattached
  contexts are capped at 2 small bootstrap blobs and cannot run GPU work, the root-only node
  device plugin (`k8s/device-plugin/`) authenticates `MTLV_OP_QUOTA_GRANT` / `REVOKE` with the
  32-byte admin key (compared in constant time with `timingsafe_bcmp`), and every context opened
  by a pod attaches via `METAL_VIRTIO_QUOTA_TOKEN` to share one memory, aperture, blob-count, and
  context-count `QuotaGroup` ([docs/k8s-gpu-scheduling.md](docs/k8s-gpu-scheduling.md)). Optional
  per-context active command-buffer shaping (`--gpu-ctx-max-active-cbs` /
  `gpu-ctx-max-active-cbs=...`) caps how many command buffers a context dispatches into Metal at
  once (queuing extras up to 32 in host FIFO order). Crossing any limit fails that request. Blobs
  count until their memory is actually freed in both the device and the executor that mapped them
  (a command buffer still running keeps them), private `metal-cpp` allocations (buffers, textures,
  heaps, acceleration structures, tensors) reserve against the same budgets until deallocated, and
  destroying a context ends its executor and releases its leases and any waiting work.
- Ends a context's executor on destroy, on a guest reboot and when an id is reused (the socket
  closes, then SIGKILL after a short grace), and every executor at once when the device stops or its
  process exits (`exit`, SIGINT, SIGTERM, SIGHUP). If the device process is killed with SIGKILL,
  nothing in it runs: an executor that ignores its closed socket keeps running until it is killed.
- Writes to an executor run on its own queue, never the device's: one that stops reading holds up
  only itself, and is ended once 128 MiB are waiting for it.

**The metal-cpp path** (MLX and other metal-cpp programs):

- The host runs a message only if its (class or protocol, selector) pair is on an allowlist
  generated from Apple's metal-cpp headers, every argument's kind fits the method's real type, and
  every object argument is the class or protocol metal-cpp declares for it. An NSArray argument is
  taken only where its element type is known (each element is checked).
- Release Metal reads and writes CPU-side tables at whatever index, offset or range it is given. So
  every such argument on the allowlist is either checked by the host (argument-table slots against
  Metal's per-function limits, argument-encoder writes against the buffer, descriptor arrays and
  function constants against their real sizes) or is a value only the GPU uses (an encoder's buffer
  offsets); a method with one that is neither is left off the list
  (`poc/mtlcpp/gen/out/unchecked.txt`, kept by the generator).
- Also off the list: lifetime messages (retain, release, autorelease, autorelease pools),
  introspection that prints host addresses, calls that reach host files, processes or Mach ports, raw
  `MTLResourceID` values (Metal dereferences them, and the getters hand out host addresses), compile
  macros, and the families MLX does not use whose tables Metal does not check (function tables,
  indirect command buffers, texture view pools, rasterization rate maps, counters).
- Each guest context runs in its own executor process (`mvgpu-exec`) under a deny-by-default sandbox:
  no network, no starting processes, no reading under `/Users` or `/Volumes`, and one private
  directory to write (mode 0700, made by the device, also its `TMPDIR` and `HOME`). It leads its own
  process group and cannot read other processes, the device process included. It gets blob memory
  only for blobs its own context created. It checks its sandbox at start; the device sends it no
  guest work until that report arrives with every check denied, and ends it otherwise (or after
  10 s without one).
- The process boundary is the memory boundary: Metal binds memory by GPU address, and a guest can
  pass any number, but another process's buffers are out of reach (`poc/mtlcpp/tests/forge.cpp`).

**The mtlv path** (llama.cpp):

- Each `mtlv` guest context runs in its own sandboxed `mvgpu-exec` process (`MtlvExec`), under the
  same deny-by-default sandbox, self-check gate, private directory, process group and scrubbed
  environment as `metal-cpp` contexts.
- Because each context has its own process and GPU address space, multiple `mtlv` tenants can share
  one device safely: a shader forging another context's GPU address reads 0 of 1,024 values
  (`TenancyTests`), and `MEMORY_INFO` reports only that context's own executor's GPU allocations.
- All guest values (blob ids, offsets, sizes, dispatch sizes, threadgroup memory, function-constant
  indexes, compile macros, object counts) are checked before Metal or arithmetic, and compile
  diagnostics keep only the guest's own `program_source`.

## What I assume

- **The guest kernel.** It assigns context ids. Root in the VM, for example a privileged pod on a
  node VM, can act as any context of that VM.
- **The standalone VM** (`scripts/run.sh`) is a development tool. It shares the repo read-only and
  `vm/work` read-write. The host builds its tools outside the repo and refuses to start an executor
  that lives in a shared directory, but anything in `vm/work` is the guest's to change: the repo's
  host scripts never write there (guest root could plant symlinks), and they compare guest output
  with references kept outside it (`vm/check`, `vm/mlx/ref`).
- **A GPU machine whose guest you do not trust**, and every cluster node machine, must be created
  with `--home-mount none`. apple/container's default mounts your home directory read-write into the
  VM, where anything privileged in it could read your keys or change files your shell and login run.
  See [k8s/README.md](k8s/README.md).
- **A Mac node joined to an existing cluster** (`k8s/join/`): VM traffic leaves the Mac NATed to its
  LAN address, so Calico is told to accept overlay (VXLAN) traffic from that address. Every VM on the
  Mac shares it, so any of them could send into the overlay, not only the node VM. Run nothing on that
  Mac's container network that you would not let join the cluster
  ([k8s/join/README.md](k8s/join/README.md)).

## Not done yet

- Guest shaders still reach the host's Metal shader compiler and GPU driver, as web content does
  through WebGPU.
- Metal does not hard-partition GPU compute cores across processes: a co-located context running
  sustained heavy compute shaders can still degrade another context's tail latency, at the same
  rate as two native macOS Metal processes ([docs/results/2026-12-12-m6-contention/](docs/results/2026-12-12-m6-contention/README.md)).
- The executor enters its sandbox with `sandbox_init`, which macOS has deprecated.
- Per-context quotas (`gpu-ctx-memory`, `gpu-ctx-aperture`, `gpu-ctx-blobs`) without
  `--gpu-quota-admin-key` are enforced per DRM context (`open("/dev/dri/renderD128")`), not per
  Kubernetes pod: enable `--gpu-quota-admin-key` with `k8s/device-plugin/` on shared node VMs to
  bind all contexts opened by a pod into one host-enforced `QuotaGroup`. Note that guest root (such
  as a privileged pod on the node VM) remains inside the node VM trust boundary.
- Executors run without Metal's on-disk shader cache (it is shared by every app of the user), so
  they recompile shaders.
- Argument-table indexes are checked against Metal's per-function maximums (31 buffers, 128 textures,
  16 samplers, 8 color attachments), not against a Metal 4 argument table's own, smaller counts (a
  table made for one buffer took slots up to 30 without a fault, natively and under Guard Malloc),
  and an argument encoder's `[[id]]` slots only below 65,536.
- On the `mtlv` path, compile errors keep only the guest's own source; on the metal-cpp path the
  error object goes back as Metal made it, from an executor that can read only its own directories.
- `MVGPU_EXEC=inprocess` runs guest contexts in the device's process, without isolation. It is for
  debugging and logs a warning.
- The executor's standard output and error go to the device's log, escaped and under the same rate
  limit as the device's own lines.
- `kernel/build-gpu-kernel.sh` checks the kernel tarball against kernel.org's checksum list, not its
  signature, and the guest kernels it makes are built wherever you run it: build them on a machine
  you trust.
- macOS 27 only (`VZCustomVirtioDevice`).
