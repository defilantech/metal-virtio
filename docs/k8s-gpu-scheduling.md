# Capacity-Aware Kubernetes GPU Scheduling and Multi-Pod Isolation

Sharing one Mac's unified GPU across multiple Kubernetes pods raises two distinct problems beyond
data-plane isolation (which `mvgpu-exec` already provides per DRM context):

1. **Capacity-aware scheduling:** `squat/generic-device-plugin` with `count: N` only counts pod
   slots. It does not know whether a node has 21 GiB or 96 GiB of Metal working-set memory, how
   large the `gpu-shm` aperture is, or whether two pods requesting the same device slot will fit
   together.
2. **Pod-level quota enforcement:** per-context quotas (`--gpu-ctx-memory`, `--gpu-ctx-aperture`,
   `--gpu-ctx-blobs`) stop accidental starvation from one DRM context, but a hostile unprivileged
   pod can open `/dev/dri/renderD128` multiple times to get multiple contexts and multiply its
   share.

This document describes the capacity-aware device plugin and host-enforced pod quota grants
implemented in this repo, the Kubernetes 1.36+ Dynamic Resource Allocation (DRA) path, and the
trade-offs between sharing a node VM and isolating each pod in its own VM.

## 1. Implemented Path: Capacity-Aware Device Plugin + Host Pod Quota Grants

### How it works

```
                       macOS 27 host (apple/container machine)
  +-------------------------------------------------------------------------+
  |  MetalVirtioGPU / MetalExecutor (--gpu-quota-admin-key /path/to/key)    |
  |    QuotaGroup table: token -> {maxBytes, maxAperture, maxBlobs, maxCtx} |
  |    Unattached contexts: fail-closed (2 bootstrap blobs / 8 MiB max)     |
  +-------------------------------------------------------------------------+
            ^  MTLV_OP_QUOTA_GRANT / REVOKE             ^  MTLV_OP_QUOTA_ATTACH
            |  (authenticated with 32-byte admin key)   |  (32-byte pod token)
  +-------------------------------------------------------------------------+
  |  Linux Kubernetes node VM (/dev/dri/renderD128)                         |
  |                                                                         |
  |  metal-virtio-device-plugin (DaemonSet, root-only admin key)            |
  |    1. Probes mtlv_caps -> advertises metal-virtio.dev/gpu-memory-gib    |
  |    2. On kubelet Allocate(k units):                                     |
  |         - revokes any stale grant for reused device IDs                 |
  |         - generates 32-byte random token, calls MTLV_OP_QUOTA_GRANT     |
  |         - injects /dev/dri/renderD128 + METAL_VIRTIO_QUOTA_TOKEN        |
  |                                                                         |
  |  Pod A (8 GiB)                       Pod B (8 GiB)                      |
  |    fd 1 -> QUOTA_ATTACH(tokA) \        fd 1 -> QUOTA_ATTACH(tokB)       |
  |    fd 2 -> QUOTA_ATTACH(tokA)  +-> one QuotaGroup (8 GiB total)         |
  +-------------------------------------------------------------------------+
```

- **Capacity discovery (`k8s/device-plugin/`):** at startup, the plugin runs
  `DRM_IOCTL_VIRTGPU_GET_CAPS` on `/dev/dri/renderD128`, decodes `mtlv_caps` (working-set memory,
  `shm_size` aperture, host page size), subtracts `--reserve-gib` headroom, and advertises
  discrete GiB units as `metal-virtio.dev/gpu-memory-gib` (configurable via `--resource-name` and
  `--unit-mib`).
- **Scheduler bin-packing:** kube-scheduler packs pods that fit within the node's advertised GiB
  budget and keeps pods that exceed remaining capacity `Pending` (`Insufficient
  metal-virtio.dev/gpu-memory-gib`).
- **Unmodified LLMKube compatibility:** because `metal-virtio.dev/gpu-memory-gib` is a standard
  Kubernetes extended resource, unmodified LLMKube schedules against it by setting
  `spec.hardware.gpu.resourceName: metal-virtio.dev/gpu-memory-gib` and
  `spec.hardware.gpu.count: <GiB>` (see
  [k8s/manifests/34-multi-pod-capacity-example.yaml](../k8s/manifests/34-multi-pod-capacity-example.yaml)).
- **Host-enforced pod quota grants (`MTLV_OP_QUOTA_GRANT`, `REVOKE`, `ATTACH`):**
  - When the host VM starts with `--gpu-quota-admin-key <path>` (or `gpu-quota-admin-key=<path>` on
    `container machine`), the device enters fail-closed pod-grant mode.
  - Unattached contexts are limited to a tiny bootstrap budget (2 blobs, 8 MiB memory/aperture)
    just large enough to run `MTLV_OP_SETUP` and either `MTLV_OP_QUOTA_ATTACH` or admin
    `MTLV_OP_QUOTA_GRANT`/`REVOKE`. Any `mtlv` or `metal-cpp` GPU work on an unattached context is
    refused.
  - On kubelet `Allocate()`, the device plugin generates a fresh 32-byte random token, computes the
    pod's memory budget (`requestedUnits * unitBytes`) and proportional 16 KiB-aligned shared-memory
    aperture share, calls `MTLV_OP_QUOTA_GRANT` authenticated with the host admin key, and injects
    `METAL_VIRTIO_QUOTA_TOKEN`, `METAL_VIRTIO_GPU_MEMORY_BYTES`, and `METAL_VIRTIO_APERTURE_BYTES`
    into the container environment alongside `/dev/dri/renderD128`.
  - Both `poc/mtlv` and `poc/mtlcpp` automatically call `MTLV_OP_QUOTA_ATTACH` right after
    `MTLV_OP_SETUP` when `METAL_VIRTIO_QUOTA_TOKEN` is set, atomically transferring their bootstrap
    reply/status blobs into the pod's `QuotaGroup` and clamping reported working-set and aperture
    caps to the grant.
  - All DRM contexts opened by processes in that pod attach to the same `QuotaGroup` and share one
    aggregate memory, aperture, blob-count, and context-count ceiling, closing the multi-FD bypass.
  - When kubelet reassigns a discrete device ID to a new container after an earlier pod exits, the
    plugin revokes the stale token via `MTLV_OP_QUOTA_REVOKE` before issuing the new grant.

### Setup walkthrough

1. Create a 32-byte admin key on the Mac host:

   ```sh
   umask 077
   openssl rand -hex 32 > ~/metal-virtio-quota-admin.key
   ```

2. Create (or reconfigure) the Kubernetes node machine with `--gpu-quota-admin-key` and
   `--home-mount none`:

   ```sh
   container machine create --gpus all --home-mount none \
     --gpu-quota-admin-key ~/metal-virtio-quota-admin.key \
     --kernel /path/to/vmlinux-arm64-gpu-k8s-16k \
     --cpus 8 --memory 16G --name macnode llmkube-mac-node:dev
   ```

3. Copy the same key into the node VM with root-only permissions (`0600`) so only the DaemonSet
   plugin can read it (ordinary pods cannot):

   ```sh
   container machine run -i -n macnode -- sudo sh -c \
     'mkdir -p /etc/metal-virtio && cat > /etc/metal-virtio/quota-admin.key && chmod 600 /etc/metal-virtio/quota-admin.key' \
     < ~/metal-virtio-quota-admin.key
   ```

4. Build and import the device plugin image, then deploy
   [k8s/manifests/11-capacity-device-plugin.yaml](../k8s/manifests/11-capacity-device-plugin.yaml)
   (uncommenting `--admin-key-file` and the `quota-admin-key` volume) instead of
   `10-device-plugin.yaml`:

   ```sh
   container build --platform linux/arm64 -t metal-virtio-device-plugin:dev k8s/device-plugin
   container image save --platform linux/arm64 -o k8s/out/metal-virtio-device-plugin.tar metal-virtio-device-plugin:dev
   container machine run -i -n macnode -- sudo /snap/bin/microk8s ctr image import - < k8s/out/metal-virtio-device-plugin.tar
   ```

5. Verify advertised capacity on the node:

   ```sh
   kubectl get node <node> -o jsonpath='{.status.allocatable}'
   # includes "metal-virtio.dev/gpu-memory-gib":"19" (for example on a 32 GB Mac with --reserve-gib=2)
   ```

### Security boundary of the admin key

- The admin key stays in the privileged `kube-system` device plugin pod (mounted read-only from
  `/etc/metal-virtio/quota-admin.key`, mode `0600`). Unprivileged workload pods never see it and
  only receive their own random 32-byte `METAL_VIRTIO_QUOTA_TOKEN`.
- The host compares both the admin key and pod tokens in constant time (`timingsafe_bcmp`).
- As documented in [SECURITY.md](../SECURITY.md), guest root (for example a privileged pod on the
  node VM) is part of the node TCB: it can read `/etc/metal-virtio/quota-admin.key` or impersonate
  other contexts. Do not run untrusted privileged pods on a shared node VM; use one-pod-per-VM
  isolation if tenants require root or separate kernels.

## 2. Kubernetes 1.36+ DRA Path (`DRAConsumableCapacity` + CDI)

Our microk8s test nodes already run Kubernetes 1.36.2 and containerd 2.2.3, which support
`resource.k8s.io/v1` Dynamic Resource Allocation (DRA) and Container Device Interface (CDI).

### Why DRA improves on the Device Plugin

| Capability | Device Plugin (`v1beta1`) | DRA (`resource.k8s.io/v1` + `DRAConsumableCapacity`) |
|---|---|---|
| Memory granularity | Discrete integer units (1 GiB each) | Arbitrary `Quantity` (MiB/bytes) on one `allowMultipleAllocations: true` device |
| Multi-dimensional capacity | One resource name (`gpu-memory-gib`); aperture derived proportionally | Independent consumable capacities (`memory` and `aperture`) scheduled simultaneously |
| Non-root `/dev/dri/renderD128` | Requires pod `supplementalGroups` or root container | CDI injects device node, env vars, and `render` GID automatically |
| Grant lifecycle | Revoked on device-ID reuse | Native `NodePrepareResources` (grant) and `NodeUnprepareResources` (revoke on pod stop) |
| LLMKube compatibility | Works unmodified (`gpu.resourceName` + `gpu.count`) | Needs LLMKube `ResourceClaimTemplate` support |

### Target DRA resource model

The same host `MTLV_OP_QUOTA_GRANT` / `REVOKE` / `ATTACH` protocol maps directly onto a DRA
kubelet plugin:

- **`ResourceSlice` published per Mac node:** a single device (`metal-gpu-0`) with
  `allowMultipleAllocations: true`, attributes (`metal.name`, `metal.family`, `host.pageSize`), and
  two consumable capacities (`memory` from `mtlv_caps.recommended_max_working_set_size`, `aperture`
  from `mtlv_caps.shm_size`).
- **`NodePrepareResources(claimUID)`:** calls `MTLV_OP_QUOTA_GRANT` with the claim's exact granted
  `memory` and `aperture` capacities, then writes a CDI spec (`/var/run/cdi/metal-virtio-<claim>.json`)
  exposing `/dev/dri/renderD128`, `METAL_VIRTIO_QUOTA_TOKEN`, and the host `render` group GID.
- **`NodeUnprepareResources(claimUID)`:** calls `MTLV_OP_QUOTA_REVOKE` immediately when the pod
  terminates and removes the CDI spec.

Example `DeviceClass` and `ResourceClaimTemplate` (for clusters with the `DRAConsumableCapacity`
feature gate enabled):

```yaml
apiVersion: resource.k8s.io/v1
kind: DeviceClass
metadata:
  name: metal-virtio-gpu
spec:
  selectors:
    - cel:
        expression: device.driver == "gpu.metal-virtio.dev"
---
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: qwen3-8b-gpu-claim
  namespace: metal-virtio
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: metal-virtio-gpu
            capacity:
              requests:
                memory: 8Gi
                aperture: 2Gi
```

We ship the capacity-aware Device Plugin first because it works on any Kubernetes version with
unmodified LLMKube today; a DRA driver can reuse `k8s/device-plugin/caps*.go` and `quota*.go`
unchanged once LLMKube and Kubernetes clusters standardize on `DRAConsumableCapacity`.

## 3. Topology Trade-Offs: Shared Node VM vs. One-Pod-Per-VM

A recurring question for Kubernetes on Apple silicon is whether to run multiple pods inside one
`container machine` node VM (our current setup) or isolate every GPU pod in its own lightweight
`apple/container` VM (a Kata-style CRI runtime).

| Dimension | Shared node VM (`container machine` + capacity plugin) | One-pod-per-VM (`apple/container` CRI / Kata-style) |
|---|---|---|
| **GPU memory isolation** | Per-context sandboxed `mvgpu-exec` process + host `QuotaGroup` grants | Separate VM + separate `VZCustomVirtioDevice` + `--gpu-memory` |
| **Kernel & root isolation** | Shared Linux kernel across pods on the node; guest root compromises the node VM | Dedicated Linux kernel per pod; privileged pods cannot see peers |
| **Shared-memory (`gpu-shm`) efficiency** | One 8 or 16 GiB PCI BAR shared across all pods on the node (bounded per pod via `QuotaGroup`) | Each VM reserves its own guest RAM + PCI BAR mapping (`gpu-shm`); many VMs multiply host RAM pressure and swap risk |
| **Cold start & scheduling latency** | Sub-second container start (existing kubelet/containerd + pre-booted VM) | VM boot + kernel init + virtio-gpu probe per pod (~1 to 3 s) |
| **Model weight storage** | One hostPath/PVC mount shared across pods on the node | Needs virtiofs or block volume attached per VM |
| **Kubernetes integration** | Stock kubelet, containerd, Calico, microk8s, and unmodified LLMKube | Requires a macOS CRI shim implementing `RuntimeService` + `ImageService` over `apple/container` |
| **Best fit** | Trusted or semi-trusted multi-model inference on a Mac cluster node (for example LLMKube serving 2 to 4 models concurrently) | Hard multi-tenant clusters running untrusted code or privileged workloads where a shared Linux kernel is unacceptable |

### Recommendation

- Use the **shared node VM with the capacity-aware device plugin and `--gpu-quota-admin-key`** for
  multi-pod inference today: it preserves unified-memory efficiency (one Linux VM footprint),
  enforces per-pod GPU memory/aperture/blob/context ceilings on the macOS host, isolates every GPU
  context in its own sandboxed `mvgpu-exec` process, and works with unmodified LLMKube.
- Reserve **one-pod-per-VM** (using `apple/container`'s `--gpus` and `--gpu-memory` flags behind a
  CRI runtime) for environments that need a hard Linux kernel boundary between untrusted tenants
  and can afford per-pod VM memory overhead.

## 4. Compute Contention and QoS on Apple Silicon

Per-context `mvgpu-exec` processes provide GPU memory isolation, crash containment, and separate
`MTLCommandQueue`s (so host encoding never head-of-line blocks across contexts), while Metal's
watchdog bounds outright GPU hangs. However, **Metal does not hard-partition GPU shader cores or
expose per-process compute priority tiers in public APIs.**

### Measured contention on Apple M6 (300 samples, native vs. `mvgpu-exec`)

Full raw outputs and methodology are in
[docs/results/2026-12-12-m6-contention/](results/2026-12-12-m6-contention/README.md) (generated by
`scripts/bench-metal-contention.swift` and `ContentionBenchmarkTests`; for end-to-end LLM pod
measurements on a live node VM, run `k8s/bench/contention.sh`).

| Scenario | p50 (ms) | p95 (ms) | p99 (ms) |
|---|---:|---:|---:|
| Interactive solo (native / `mvgpu-exec`) | 0.33 / 0.36 | 0.49 / 0.91 | 0.96 / 1.00 |
| Under 5 ms noisy compute, depth 8 (native / `mvgpu-exec`) | 0.67 / 0.71 | 1.02 / 1.08 | 1.36 / 1.29 |
| Under 25 ms noisy compute, depth 8 (native / `mvgpu-exec`) | 2.53 / 2.55 | 4.91 / 4.90 | 5.97 / 6.17 |
| Under 25 ms noisy compute, `--gpu-ctx-max-active-cbs 1` (`mvgpu-exec`) | 2.55 | 4.28 | 7.00 |

Key takeaways:

- **No virtio-gpu contention penalty:** two isolated `mvgpu-exec` contexts match two native macOS
  Metal processes within ~30 to 40 us across solo and contended regimes.
- **Hardware time-slicing exists, hard core isolation does not:** Apple silicon preempts 25 ms
  compute grids across separate processes/queues so interactive p50 stays at ~2.55 ms (not 25 ms),
  but saturating the shader cores still raises interactive decode latency by ~2x under moderate
  bursts and ~7.5x under heavy sustained compute.
- **Host-side command-buffer shaping (`--gpu-ctx-max-active-cbs <count>` / `gpu-ctx-max-active-cbs`):**
  limits how many command buffers a context can have actively dispatched into Metal at once, queuing
  additional submissions (up to `maxInFlightPerContext = 32`) in a host FIFO instead of failing
  them. This bounds per-context Metal queue depth and cancellation drain time without reducing
  throughput, though it cannot partition GPU cores once a heavy kernel is running.
- **Operational guidance for strict interactive SLOs:** pair `--gpu-ctx-max-active-cbs` and
  host pod quota grants with Kubernetes node taints/labels (separating latency-sensitive interactive
  decode pods from batch/prefill-heavy pods onto separate Mac nodes) or application-level batching
  and concurrency caps.
