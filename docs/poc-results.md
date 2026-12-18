# POC results: llama.cpp on Metal from a Linux VM

2026-11-11. Apple M5 Max, 128 GB, macOS 27.0.1. Guest: Debian 13 arm64, stock kernel
6.12.116+deb13-arm64, 8 vCPU, 16 GB RAM, 8 GiB shared-memory window. llama.cpp at `5d4c8ee`
for both the guest (with `llama.cpp-mtlv.patch`) and the native baseline. Single runs of
`llama-bench -p 512 -n 128 -r 3`; numbers are tokens/s, mean ± stddev. LLMKube's native
`llama-server` was stopped for the 27B and 49B runs; it was loaded but idle for the 0.6B runs.

## Correctness

- `test-backend-ops -b MTL0`: guest 19,206 passed / 0 failed / 8,138 not supported. Native:
  19,206 / 0 / 8,138. The set of passing test names is identical.
- Greedy decoding (`llama-simple`) produces byte-identical text to native:
  Qwen3-0.6B Q8_0 (64 tokens) and Qwen3.8-27B Q4_K_M (48 tokens).

## Performance

| Model | Mode | pp512 | tg128 | vs native |
|---|---|---|---|---|
| Qwen3-0.6B Q8_0 (0.6 GiB) | native | 25,465 ± 253 | 388.1 ± 0.6 | |
| | guest, first version | 24,420 ± 569 | 361.1 ± 2.4 | 95.9% / 93.0% |
| | guest, shared buffers + staging pool | 25,155 ± 85 | 377.9 ± 3.8 | 98.8% / 97.4% |
| | guest, all buffers GPU-only | 23,651 ± 120 | 259.2 ± 0.9 | 92.9% / 66.8% |
| | guest, hybrid (weights GPU-only) | 24,795 ± 261 | 369.6 ± 1.8 | 97.4% / 95.2% |
| Qwen3.8-27B Q4_K_M (17.66 GiB) | native | 776.9 ± 0.3 | 25.64 ± 1.05 | |
| | native, rerun | 755.0 ± 14.9 | 25.79 ± 0.44 | |
| | guest, hybrid | 769.5 ± 12.4 | 26.56 ± 0.46 | parity (within noise) |
| Nemotron-Super-49B Q6_K (38.10 GiB) | native | 372.2 ± 47.9 | 10.88 ± 0.37 | |
| | guest, hybrid | 333.2 ± 26.3 | 12.31 ± 0.06 | same range (noisy) |

Notes:

- 0.6B is the worst case: ~2.6 ms per token, so the fixed transport cost shows. The hybrid
  mode costs ~0.13 ms/token there; on 27B it disappears in the noise.
- The guest generating faster than native on 49B is not a claim. Both pp numbers are noisy at
  that size, and native reads weights from file-backed mmap pages while the guest's weights sit in
  anonymous host memory; that difference wasn't investigated.
- Weight upload into GPU-only memory: 17.4 GB in 3.35 s (27B), 37.4 GB in 18.5 s (49B), reading
  the model over virtio-fs.
- Empty command buffer round trip (guest → host Metal commit/complete → guest): ~83 µs.

## Buffer modes

- **Shared**: every ggml buffer is a guest-mappable blob in the 8 GiB window. Fastest, but the
  window caps model + KV + compute size.
- **All GPU-only** (`GGML_METAL_SHARED_BUFFERS_DISABLE=1`): nothing in the window, but llama.cpp
  writes small per-token inputs synchronously, so each becomes a blit + wait across the VM boundary
  (~1.2 ms/token).
- **Hybrid** (default now): `buffer_from_host_ptr` (the mmap'd model file) is copied once into
  GPU-only host memory; the CPU keeps reading the mmap, the GPU reads the copy. KV cache, compute
  buffers and inputs stay in the window. Model size is bounded by host memory.

## Issues found

- `ggml-metal.cpp` uses `std::unique_ptr` without `#include <memory>`; it only compiled on Apple
  libc++ by transitive include. Fixed in the patch; worth an upstream PR on its own.
- virtio-gpu `RESOURCE_CREATE_BLOB` failures are not reported to guest userspace by the Linux
  driver. When the host rejected a 16 GB blob, llama.cpp carried on and every later op failed with
  "no resource". The guest library must confirm blob creation (e.g. a query) before use.
- Every async tensor upload/download allocated a fresh staging blob (several driver round trips).
  A small pool of mapped blobs in `mtlv` fixed it (93% → 97% tg on 0.6B).
- Guest-to-host use-after-free (found by a security review of the first commit): a hostile guest
  kernel could map one blob twice, free a blob while its map was in flight, or reset the device
  with blobs mapped, leaving a guest mapping over freed host memory. Fixed with a per-resource
  map state: one live mapping per resource, unmap waits for in-flight transitions, UNREF drops
  the table entry immediately but frees pages only after the mapping is gone, and reset pins
  every still-mapped resource until it is unmapped. A failed unmap pins for the VM's lifetime.
  The stock driver never triggers these paths; they matter for the security design.
- Long contexts: the KV cache still lives in the window. Next step: make GPU-only uploads
  non-blocking (memcpy into pooled staging + blit, no wait), then move the KV cache to GPU-only
  memory too.

## In apple/container

2026-11-12. The same device and executor inside apple/container 1.7.1 with
[container/](../container) applied: `container run --gpus all --kernel <gpu kernel>` with the
[k8s/image](../k8s/image) llama.cpp build (Debian trixie, `GGML_NATIVE=OFF`), 8 CPUs and 16 GB for
the container. Guest kernel: cz's config-arm64 on 6.18.5 plus `CONFIG_DRM_VIRTIO_GPU=y`
([kernel/](../kernel)). The stock driver negotiates the same features as on the VZ host
(`lo=0x30000019 hi=0x00000005`).

Qwen3-8B Q4_K_M (4.68 GiB), `llama-bench -p 512 -n 128 -r 3`, run back to back:

| Mode | pp512 | tg128 |
|---|---|---|
| native | 2,785.6 ± 20.5 | 97.37 ± 0.98 |
| VM (`host/`) | 2,775.2 ± 5.3 | 96.08 ± 1.90 |
| container | 2,765.8 ± 10.7 | 95.42 ± 2.32 |

The container's first run (2,661 / 94.0) was slower; the second matched the VM.

Qwen3.8-27B Q4_K_M, three interleaved rounds of native, container, VM, `-r 5` each (means of the
three round means):

| Mode | pp512 | tg128 |
|---|---|---|
| native | 616 | 24.4 |
| container | 605 | 23.7 |
| VM (`host/`) | 704 | 23.8 |

The laptop had other load (Discord, Maps, WindowServer) during these runs: native pp512 ranged
577 to 668 against 755 to 777 in the table above, and every mode swung by 40 to 100 t/s between
rounds. Read it as "within noise of native", not as a ranking. A quiet-machine rerun is still to do.
Running a second 16 GB VM (the BuildKit builder) at the same time pushed macOS into swap and cut
both virtualized modes by about 25%; host memory pressure matters more than the transport.

## LLMKube pod on a Mac node

2026-11-12. A `container machine` with `--gpus` and the Kubernetes-node kernel runs microk8s
1.36.2; `squat/generic-device-plugin` advertises `/dev/dri/renderD128` as `devic.es/metal-gpu`;
LLMKube 0.10.17 (unmodified) runs Qwen3-8B Q4_K_M from the Mac's model folder through a hostPath
PV. Details and steps: [k8s/README.md](../k8s/README.md).

`llama-bench -p 512 -n 128 -r 3` inside the pod against native in the same minute: 2,772.2 / 97.35
and 2,776.7 / 97.08 (pod, two runs) vs 2,774.7 / 97.77 (native). A chat request through the
Service returned at 89.5 t/s generation.

## A Mac node in the home cluster (2026-11-14)

The M6 as a worker in the home microk8s cluster (1.35/1.36, Calico VXLAN, nine Linux nodes,
LLMKube 0.10.16), with apple/container patched by both patches in [container/](../container) (the
current device, with the per-context executor). Networking, steps and what went wrong:
[k8s/join](../k8s/join). Raw: [results/2026-11-14-m6/macnode-standalone](results/2026-11-14-m6/macnode-standalone),
[results/2026-11-14-m6/macnode-cluster](results/2026-11-14-m6/macnode-cluster).

- **Standalone first** (single-node microk8s in the machine, LLMKube 0.10.17, the image on llama.cpp
  1.0.0): Model and InferenceService Ready, a chat request answered correctly. `llama-bench -p 512
  -n 128 -r 3` in the pod, three rounds interleaved with native: generation 27.74 vs 28.10 t/s
  (98.7%); prompt processing 749.5 vs 859.7 (87%, noisy within rounds). That run had a 12 GB machine
  and three copies of the 5 GB model loaded on a 32 GB Mac (the pod's idle `llama-server`, the pod's
  `llama-bench`, native), with 3.7 of 4 GB swap in use; native generation fell from 30.2 to 28.1 t/s
  over the same period. The machine is 8 GB since.
- **Joined as a worker** over the routed path (a route to the VM subnet via the Mac on every other
  node; Calico told to accept VXLAN from the Mac's address): Ready 10 s after the join, with its VM
  address; Calico's autodetection picked the same address; the device plugin advertised
  `devic.es/metal-gpu: 1`; the Qwen3-8B Model and InferenceService were Ready in about 20 s.
- **Across the cluster:** a pod on another node called the InferenceService's Service and got the
  right answer, 27.6 t/s generation (native on the M6 at the time: 28.1).

## Overnight run (2026-11-12, quiet machine)

Same M5 Max, nothing else running. Modes: **native** (macOS llama.cpp at the same commit), **VM**
(`host/`, Debian guest), **container** (`container run --gpus`, the k8s/image build), **pod** (`llama-bench`
exec'd inside the LLMKube 27B pod on the `container machine` node). Raw outputs: `docs/results/2026-11-12/`.

### Throughput: three interleaved rounds, `llama-bench -p 512 -n 128 -r 5`, mean of round means

| Model | native | VM | container | pod |
|---|---|---|---|---|
| Qwen3-0.6B Q8_0, pp512 | 25,834 | 25,073 | 25,634 | 25,502 |
| Qwen3-0.6B Q8_0, tg128 | 385.6 | 366.6 | 369.4 | 367.1 |
| Qwen3-8B Q4_K_M, pp512 | 2,544 | 2,744 | 2,720 | 2,745 |
| Qwen3-8B Q4_K_M, tg128 | 94.3 | 94.4 | 95.4 | 95.0 |
| Qwen3.8-27B Q4_K_M, pp512 | 693 | 674 | 608 | 706 |
| Qwen3.8-27B Q4_K_M, tg128 | 25.45 | 25.15 | 25.36 | 25.70 |

Generation is at parity for 8B and 27B in every mode; 0.6B (2.6 ms/token) shows the fixed transport
cost, about 4 to 5% on generation, the same in the VM, the container and the pod. 27B prompt
processing fell in rounds 2 and 3 in every mode including native (native 784, 616, 679), i.e. the
laptop throttling under sustained load; round 1 (coolest) ran native 784, pod 758, VM 725, container 699.
One native 8B round dipped to 2,442.

### Correctness

- `test-backend-ops -b MTL0` in a `--gpus` container: 19,206 OK, 0 failed, 8,138 not supported,
  "19204/19204 tests passed". The set of passing test names is identical to native and to the VM.
  Runtime about 5 minutes.
- Greedy output, byte-identical: `llama-simple` native vs container for Qwen3-0.6B (64 tokens) and
  Qwen3.8-27B (48 tokens); and a temperature-0 27B chat completion from native `llama-server` vs the
  LLMKube pod (same 798 bytes).

### Under load: Qwen3.8-27B, concurrent streaming chat requests

`k8s/bench/loadtest.py`: about 540-token prompts with a unique prefix (no prefix-cache reuse), 256
max tokens, 8 requests per level (16 at concurrency 8). The pod is reached through a NodePort from the
Mac; native `llama-server` runs with the flags LLMKube gave the pod (`-ngl 99 --ctx-size 8192`, 4 slots).
TensorFold runs natively the way the LLMKube metal-agent runs it (MLX 4-bit weights,
`--context 65536 --no-thinking`, its default copy drafts).

| Server | Conc. | Aggregate out tok/s | Per-request decode tok/s | TTFT p50 / p95 (s) | Latency p50 (s) |
|---|---|---|---|---|---|
| LLMKube pod (llama.cpp, mtlv) | 1 | 21.2 | 25.4 | 1.18 / 1.26 | 7.1 |
| | 2 | 29.9 | 19.7 | 2.01 / 2.04 | 8.3 |
| | 4 | 44.4 | 16.2 | 3.81 / 3.81 | 13.1 |
| | 8 | 41.1 | 12.2 | 14.09 / 18.74 | 27.0 |
| native llama-server | 1 | 20.8 | 25.1 | 1.23 / 1.28 | 7.2 |
| | 2 | 29.0 | 19.0 | 2.03 / 2.18 | 8.6 |
| | 4 | 44.1 | 16.1 | 3.85 / 3.85 | 13.2 |
| | 8 | 40.8 | 11.8 | 14.06 / 18.91 | 27.2 |
| native TensorFold (demo config) | 1 | 24.4 | 29.1 | 0.88 / 2.14 | 6.3 |
| | 2 | 24.9 | 29.2 | 6.94 / 7.33 | 11.4 |
| | 4 | 24.9 | 29.2 | 19.56 / 20.28 | 25.0 |
| | 8 | 25.0 | 29.1 | 44.41 / 44.70 | 49.6 |

The pod and native llama.cpp are indistinguishable under load, and produce the same outputs (equal
mean output lengths at every level). TensorFold is faster for one stream (29 vs 25 t/s, 0.9 vs 1.2 s
TTFT) but served requests one at a time in this configuration, so aggregate throughput stays near
25 t/s and queueing dominates from concurrency 2. Rerunning it with `--parallel 4` gave the same
shape (27.2, 26.8, 25.7, 25.3 aggregate). TensorFold can't run inside a container yet: its Metal
backend drives Metal.framework through the Objective-C runtime and uses indirect command buffers,
residency sets, shared events, counter sampling and the ANE, none of which mtlv forwards.

### Sharing

- Two `--gpus` containers at once (two VMs, two devices, one GPU), Qwen3-8B: 1,960 and 1,695 pp512,
  58.2 and 56.5 tg128 each, against 2,720 / 95.4 for one. About 115 t/s of generation combined.
- Two pods in one node VM sharing its device (device plugin `count: 2`): the 8B and 27B
  InferenceServices both Ready, both answered concurrently (8B 29.3 t/s, 27B 22.3 t/s under
  contention; the host log shows a second context in the same VM). Alone, the 8B pod generates at
  90 t/s even when limited to 1 CPU and 3Gi: weights live in host memory outside the guest, so an
  inference pod needs little guest CPU or RAM. The first attempt failed on CPU/memory requests, not
  the GPU. Since the 2026-11-22 hardening this needs the opt-in (`--gpu-allow-shared-mtlv`): both
  pods use the `mtlv` path, whose contexts in one VM share one GPU address space and are not
  isolated from each other, so by default the device refuses a second mtlv tenant.

### Context limits (Qwen3.8-27B, `llama-server --parallel 1` in a container, 8 GiB window)

| `--ctx-size` | Result | KV / recurrent / compute buffers |
|---|---|---|
| 65536 | serves; a 25,628-token prompt prefills at 618 t/s, generates at 23 t/s, correct summary | 4,096 / 150 / 433 MiB |
| 98304 | serves; same prompt at 584 t/s prefill, 23.2 t/s generation | 6,144 / 150 / 593 MiB |
| 131072 | fails cleanly at startup: "failed to create context", server exits with a model-loading error | |

### Host memory

At the time of this run (patch `0001`), the executor allocated every blob, including the weight copies
the guest never maps, as anonymous shared memory in the runtime helper (`mmap(MAP_ANON|MAP_SHARED)`)
wrapped with `makeBuffer(bytesNoCopy:, .storageModeShared)`. Since `0002` (and in `host/`), blobs are
POSIX shared memory instead (`shm_open`, unlinked at once, then `mmap(MAP_SHARED)` of the descriptor;
`ExecIPC.c`), so they can be handed to executor processes; nothing wires either kind. "GPU-only" means not guest-mapped, not Metal private
storage. With the 27B loaded (context 8192) the executor counts 9 blobs and 17.86 GiB. macOS process
statistics don't show that clearly: the helper's footprint stays at about 150 MB, the GPU driver's
"In use system memory" counter doesn't move, and the VM process's RSS (32.2 GiB) sits about 16 GiB
above its footprint (16 GB, the guest RAM, filled by page cache). Why the VM process carries those
pages is not established. A per-container GPU memory budget (design.md 7.7) has to be enforced from
the executor's own blob accounting.

### Negative cases

- No `--gpus`: no `/dev/dri` in the container.
- `--gpus` with container's default kernel (Kata 6.18.56, no virtio-gpu driver): device attached on
  the host, no `/dev/dri` in the guest; llama.cpp reports "no Metal device available over virtio-gpu
  (/dev/dri/renderD128)" and exits rather than silently running on the CPU.
- `--gpus 2`: rejected by argument validation.

### Lifecycle

- Ten back-to-back `--gpus` containers (0.6B, `-p 64 -n 16`): all exit 0, about 1 s each including
  VM boot, 360 t/s each; no runtime helpers left behind, host free memory unchanged (61.1 GiB before
  and after), a clean `gpu: stop` for each.
- Deleting the 27B pod: replacement Ready in 11 s, serving at 26.6 t/s.
- `container machine stop` + start of the node: node Ready in 21 s with `/dev/dri/renderD128`, device
  plugin back, 27B InferenceService Ready in 130 s, serving at 25.8 t/s. Two things to know: the
  machine came back with a different vmnet address (192.168.65.13 to .54; microk8s re-registered the
  node by itself), and the pod that was running at shutdown failed admission with
  `UnexpectedAdmissionError` ("no healthy devices present") because kubelet re-admitted it before the
  device plugin re-registered. The ReplicaSet replaced it; the Failed pod object stays until cleaned up.

## Second Mac: M6 (2026-11-13)

Apple M6, 32 GB, macOS 27.2.1, on AC power. Same host tool (`host/`), same Debian 13 guest
(kernel 6.12.116+deb13-arm64), 8 vCPU, 12 GB guest RAM, 8 GiB window. llama.cpp at `5d4c8ee` for
both the guest (with `llama.cpp-mtlv.patch`) and the native baseline, both built on the M6. Raw
outputs: `docs/results/2026-11-13-m6/`.

- **Device.** The stock `virtio_gpu` driver negotiates the same features as on the M5 Max
  (`lo=0x30000019 hi=0x00000005`). The mtlv smoke tests pass; empty command buffer round trip
  64.7 µs.
- **Window size** (`scripts/shm-sizes.sh 12 4 8 9 10 12 16 24`, EFI boot): 4 and 8 GiB boot with
  the driver up. 9, 10, 12, 16 and 24 GiB pass `validate()`, then the VM stops about 55 ms after
  start, exactly as on the M5 Max. The cap is the same on a 32 GB and a 128 GB Mac and on macOS
  27.0.1 and 27.2.1, so it does not scale with host memory. Under direct kernel boot (what
  apple/container uses) the 8 GiB default runs on the M5 Max; larger sizes under direct boot are
  untried.
- **Correctness.** `test-backend-ops`, guest and native: Metal "19204/19204 tests passed", 0 failed,
  8,138 not supported, the same counts as on the M5 Max. The set of passing test names in the guest
  is identical to native.
- **Tensor API.** llama.cpp turns on its Metal 4 tensor path (Metal Performance Primitives
  `matmul2d`, which targets the GPU neural accelerators) only on M5/A19 and later, after
  test-compiling two kernels. In the guest those kernels compile on the host through the device, and
  the guest reports `has tensor = true` and `has bfloat = true`, as native does. The M5 Max logs show
  the same in the guest and natively, so the correctness runs above exercised that path.
- **GPU family (bug, found here).** The host reports `MTLGPUFamilyApple1` to `Apple10` plus the
  Common/Mac/Metal families, so the guest sees the M6 as Apple10 while native llama.cpp sees
  Apple11. It matters beyond the log line: llama.cpp picks flash-attention decode settings per family
  for KV caches of 1,024 and longer (`fa_vec_pick`). Its table covers families 7 to 10, so native on
  the M6 uses the baseline settings and the guest used the M5 Max's. Shorter KV (including
  `llama-bench -p 512 -n 128`) uses the baseline either way. Fixed: the host now probes Apple1 to
  Apple20 and Metal3 to Metal12 (`host/` and the container patch). The guest reports Apple11, and
  `test-backend-ops -o FLASH_ATTN_EXT` passes 5,351 of 5,351, the same set of names as native.

### M6 throughput: three interleaved rounds, `llama-bench -p 512 -n 128 -r 3`, mean of round means

`scripts/bench-interleaved.sh`, warm-up first. Before the GPU family fix; short context, so the
family doesn't change the kernels used.

| Model | native pp512 | VM pp512 | native tg128 | VM tg128 |
|---|---|---|---|---|
| Qwen3-8B Q4_K_M (4.68 GiB) | 864.6 | 857.8 (99.2%) | 29.53 | 29.99 (101.6%) |
| Gemma 3 12B Q5_K_M (7.86 GiB) | 530.0 | 542.7 (102.4%) | 16.62 | 16.68 (100.4%) |

Generation is at parity on the M6 as on the M5 Max. The host was not quiet: a browser and another
VM were running, and free memory fell from 79% to 26% during the Gemma rounds as both modes loaded
the model, which is why native Gemma pp512 ranged 508 to 553. Per-round numbers:
`docs/results/2026-11-13-m6/llama-bench-interleaved.txt`.

### llama.cpp 1.0.0 (2026-11-14)

llama.cpp 1.0.0 (`b1b770d`, the v1.0.0 tag) is 43 commits after `5d4c8ee` and changes nothing in
`ggml/src/ggml-metal`, so `llama.cpp-mtlv.patch` applies unchanged. Both trees rebuilt on the M6,
same VM (the host now reports the M6 as Apple11, after the GPU family fix). Raw:
[results/2026-11-14-m6/llama-1.0.0/](results/2026-11-14-m6/llama-1.0.0).

- **Correctness.** `test-backend-ops`, Metal: 19,266 of 19,266 passed, 0 failed, 8,143 not
  supported, guest and native; the set of passing test names is identical (19,267 lines each,
  0 differing). `llama-simple`, 64 greedy tokens: byte-identical to native for Qwen3-0.6B Q8_0 and
  Qwen3-8B Q4_K_M.
- **Throughput**, three interleaved rounds of `llama-bench -p 512 -n 128 -r 3`, mean of round
  means, a quiet M6 (load average about 2):

  | Model | native pp512 | VM pp512 | native tg128 | VM tg128 |
  |---|---|---|---|---|
  | Qwen3-8B Q4_K_M | 856.9 | 861.0 (100.5%) | 30.16 | 30.32 (100.5%) |
  | Gemma 3 12B Q5_K_M | 553.1 | 552.9 (100.0%) | 17.20 | 17.15 (99.7%) |

### Guest memory corruption under host memory pressure (not this device; open)

With the M6 deep in swap, the guest's kernel memory read back wrong five times on 2026-11-13.

- **Before the controlled runs (three times):**
  - One hang: the guest stopped answering while its vCPUs spun.
  - One oops on a zeroed `virtio_rng` code page.
  - In a guest left idle for two hours after `test-backend-ops`, with 157 MB of its RAM still
    swapped out, a NULL pointer in the kernel's vmalloc tree, found when an ssh login freed memory
    ([excerpt](results/2026-11-13-m6/memtest/idle-guest-oops-excerpt.txt)).
- **In the controlled runs below (twice).**

Every damaged page that could be seen was kernel module code. It read as zeros at the first
instruction of a function ("Undefined instruction", `Code: 00000000 ...`). Two checkers never
found a bad page:

- `poc/memcheck.c` fills memory and verifies it with data reads.
- `poc/execcheck.c` keeps cold pages of small functions and executes each one before anything
  reads it as data.

**Controlled runs** (`scripts/memtest.sh`):

- **VM:** a fresh one for each run, with 12 GiB of RAM and 8 vCPUs.
- **Checking:** 7 GiB of guest RAM under `memcheck`. Run E split it into 4 GiB `memcheck` and
  3 GiB `execcheck`.
- **Workload:** the guest re-reads an 8.4 GB model over virtio-fs, except in run B.
- **Host pressure** (`scripts/hog.c`): 16 GB of incompressible memory held from before boot, and
  another 16 GB from 45 s after the guest is up.
- **Monitoring:** host swap is sampled every 10 s, and the VM process's swapped memory every 30 s.

| Run | GPU device | 8 GiB window | GPU work | Host swap (max) | VM memory swapped (max) | Result |
|---|---|---|---|---|---|---|
| A | no | none | none | 39.4 GB | 11.7 GB | clean, 20 min |
| A2 | no | none | none | 39.9 GB | 11.9 GB | clean, 20 min |
| D | yes | none (`--shm-gb 0`) | none | 40.1 GB | 10.6 GB | clean, 20 min |
| E | yes | yes | none | 40.1 GB | 11.8 GB | clean, 20 min |
| C | yes | yes | none: no context, blob or mapping | 17.7 GB | 7.8 GB | `virtio_blk` code page zeroed, oops 47.7 s after boot, then CPU lockups |
| B | yes | yes | `llama-bench`, which oopsed in its first blob ioctl | 31.2 GB | 7.7 GB | `drm` code page zeroed, oops 52 s after boot, then CPU lockups |

Notes on the failing runs:

- **B's pressure doubled by accident.** A stray copy of the driver also held 16 GB.
- **C's second 16 GB never started.** Its driver blocked on the hung guest after the oops.
- **The device had done almost nothing.** It had negotiated features and, in B, created two
  contexts. No blob was created and `mapMemory` was never called, so this repo's window-mapping
  code did not run.

**Short runs** (4 minutes each, same pressure) in three configurations: no GPU device at all
(`--no-gpu`), the device without its window (`--shm-gb 0`), and the device with the 8 GiB window.

| Run | GPU device | 8 GiB window | Result |
|---|---|---|---|
| W1, W2, W3, rot-W1 | yes | yes | clean |
| N2, rot-N1 | yes | none | clean |
| N1 | yes | none | kernel panic 74 s after boot: "corrupted stack end detected inside scheduler" |
| N3 | yes | none | the same panic, 300 s after boot |
| **X1** | **no** | none | **the same panic, 56 s after boot** ([excerpt](results/2026-11-13-m6/memtest/rot-X1/oops-excerpt.txt)) |

**All controlled runs:**

| Condition | Runs | Failed |
|---|---|---|
| no GPU device | 3 | 1 |
| device, no window | 5 | 2 |
| device with the 8 GiB window | 7 | 2 |

**Conclusion: this is not caused by this repo's device.** X1 ran with no custom virtio device
(its host log has no device lines at all). Its guest kernel still panicked on a corrupted kernel
stack under host swap, and the failure rate is similar in all three configurations. That puts the
damage in how a VM's memory survives host swapping on this Mac (M6, 32 GB, macOS 27.2.1,
Virtualization.framework), below anything this repo controls.

- **Why the M5 Max never showed it:** it has 128 GB and never swaps.
- **What gets damaged:** every damaged page we could see was kernel memory (module code read back
  as zeros, kernel stacks, the vmalloc tree). The two checkers never found a bad page: `memcheck`
  (data reads) and `execcheck` (code pages executed before they are read).
- **Reproduction, with no custom device involved:** `scripts/memtest.sh <name> nogpu read
  16 16 240`. Use a 32 GB Mac. It fails within a few minutes about a third of the time.

Raw data: [results/2026-11-13-m6/memtest/](results/2026-11-13-m6/memtest/), one directory per run
(`meta.txt`, checker logs, host monitor, host log, first oops). Earlier narrative:
[guest-memory-corruption.txt](results/2026-11-13-m6/guest-memory-corruption.txt).

## After the security hardening (M6, 2026-11-22)

Every workload above, rerun on the M6 with the hardened host (default limits, one mtlv tenant per
device) and with apple/container built from the three patches. llama.cpp 1.0.0, Debian 13 guest with
4 KiB pages, 8 GiB window. Native references regenerated on the M6 and kept out of the guest's
writable share. Raw outputs and the scripts that ran:
[results/2026-11-22-hardening](results/2026-11-22-hardening).

- **Standalone VM.** `check.sh 2` passes: ABI 236 of 236, the escape test all refused, a forged GPU
  address out of reach, every conformance program identical to native twice, crash isolation, MLX
  and SmolLM2-360M identical. `test-backend-ops -b MTL0` 19,266 of 19,266 with the same passing names
  as native; `llama-simple` byte-identical for Qwen3-0.6B and Qwen3-8B; `poc/mlx/repeat.sh 100` 100 of
  100, twice.
- **Throughput** (`scripts/bench-interleaved.sh`, VM as a share of native): Qwen3-8B pp512 100.3%,
  tg128 98.7%; Gemma 3 12B pp512 98.8%, tg128 100.9%. Within noise of the 2026-11-14 run.
- **In a `--gpus` container.** `test-backend-ops` and `llama-simple` identical to native. A second
  mtlv process in the same VM is refused by default; with `--gpu-allow-shared-mtlv` both run.
- **Found on the way:** the escape test reported a refused `init` as run. The guest runtime pipelines
  `init`, so its refusal showed on the next call. The test now reads it there and checks the receiver
  is unchanged afterwards, and a host built without the `init` check makes it fail.

## Qwen4-35B-A3B at a 512K context (M5 Max, 2026-12-04)

llama.cpp e339c7d31 (Qwen4 support; the mtlv patch rebased onto it), apple/container 1.7.1 with
`0001`-`0004` on macOS 27.2.1, a `container machine` with 30 GiB of memory and `gpu-shm=16`, joined
to a microk8s cluster as a worker. The model is unsloth's Qwen4-35B-A3B UD-Q4_K_XL (two shards, 33.7
GiB) with its F16 vision projector, copied onto the machine's disk. Raw outputs:
`results/2026-12-04-qwen4/`.

**Correctness.** `test-backend-ops -b MTL0` at this commit: 21,647 of 21,647 pass in a `--gpus`
container, 0 failed, the same set of test names as native (`tbo-summary.txt`). Greedy output of
Qwen4-35B-A3B in a container is byte-identical to native for 64 tokens (`greedy/`).

**Sizing.** About 22 GiB of weights go to GPU-only host memory outside the region, the 10.7 GiB
per-layer n-gram embedding table stays in guest RAM (it is a CPU-side tensor), and at 524,288 tokens
with q8_0 K/V and `-ub 256` the KV cache and compute buffers come to about 8.3 GiB in the region,
plus the MTP draft context. That draft context gets the full context too: at a 1M context its
`-ub 256` compute buffer (3,138 MiB) did not fit beside the main one ("shared buffer of 3290648576
bytes failed", `draft-oom-1m.txt`), so the manifest gives it `--spec-draft-n-ubatch 64` and q8_0 K/V,
and keeps them at 512K.

**`--lazy-mode off`.** By default llama.cpp reads the n-gram table lazily, a row at a time on
demand. In a container reading the model over a virtio-fs share, that ran at 12 t/s prefill and
7 t/s generation; reading the table whole at load gave 2,153 and 84.5
(`lazy/guest-lazy-default.md`, `lazy/guest-lazy-off.md`, `-p 512 -n 128`). The manifest sets it.

**Native vs pod.** Five interleaved rounds on 2026-12-05 (native, then a bench pod on the node, five
times), each `llama-bench -p 512 -n 128 -d 0,32768 -fa 1 -lzm off -r 3`; mean of the round means, t/s
(`results/2026-12-05-qwen4/ab-pod/`). Native is llama.cpp at the same commit built from source with
upstream's default CMake options, with the model on the internal SSD. The pod runs the same commit plus
the mtlv patch on the same `container machine` as the InferenceService, which was scaled to 0 for the
run. Nothing else heavy ran on the Mac.

| | native | LLMKube pod |
|---|---|---|
| pp512 | 2,534 | 2,222 (rounds: 1,741, 2,468, 2,277, 2,461, 2,162) |
| tg128 | 91.4 | 87.0 |
| pp512 at depth 32,768 | 1,802 | 1,752 |
| tg128 at depth 32,768 | 85.9 | 83.6 |

Generation runs at 95 to 97% of native, and prefill at a 32K depth at 97%. pp512 at depth 0 is lower
and moves within a run (up to ±667 t/s in round 1, which also paid about 144,000 swap-ins to fault the
machine's memory back in; see "Memory pressure" below). An earlier three-round run on a busier machine
(`results/2026-12-04-qwen4/ab/`) is superseded. A first attempt that used Homebrew's `llama.cpp
--HEAD` as the native side is not counted: that build loads its backends from Homebrew's separate
`ggml` formula (1.2.0), not the pinned commit, and gave 520-680 t/s prefill.

**Memory pressure.** The same bench in a separate `--gpus` container, started beside the node VM on
the same Mac, was bimodal (`results/2026-12-05-qwen4/ab-container/`): pp512 at 94 and 97% of native in 2
of 5 rounds, and 51, 57 and 54% in the other 3. What else was measured, each in its own file under
`results/2026-12-05-qwen4/diag/`:

- **The Mac was deep in swap** (`host-memory.txt`): 14.8 of its 16 GiB of swap in use, with the
  InferenceService at 0 and no bench running. Later, `footprint` gave the node VM's process a 38 GB
  physical footprint (peak 44 GB).
- **Container runs swapped about 10 GiB back in, every time** (`swap-correlation.txt`, five more
  container runs, all well below native at 834 to 1,130 t/s pp512, 33 to 45%): 617,297 to 679,585 swap-ins of
  16 KiB pages per run. Since all five were slow, this set does not separate the two modes. A pod on
  the node, with no second VM, paid about 144,000 swap-ins in its first round and 1,060 to 4,244 after
  (`ab-pod/summary.txt`), and still ran pp512 at 2,162 to 2,468 against native's 2,512 to 2,548, so
  swap-ins don't account for that smaller gap either.
- **The boundary did the same work every time** (`summary.txt`, eight more container runs, 1,242 to
  1,922 t/s pp512): 798 commands and 488 command buffers per Qwen4 run, with the guest 6.3 to 9.8%
  busy. Qwen3-8B, small enough not to press on memory, ran 2,780 to 2,787 t/s in the same container,
  as it does natively.

Native stayed steady across the `ab-container/` rounds (2,497 to 2,540 t/s), and turning its residency
sets off (`GGML_METAL_NO_RESIDENCY=1`) cost it 0.55% (`native-residency.txt`). My leading explanation
is host memory pressure on the guest's weights: the device holds them in POSIX shared memory (see
"Host memory" above), which macOS can compress or swap and nothing wires, where native llama.cpp maps
the model file. A controlled follow-up on the M5 Max (`docs/results/2026-12-18-mlock/README.md`, 16 GiB
weight blob under a 96 GiB host `hog` burst) confirmed this: unpinned `shm_open` suffered 1.79M
compressed pages and 550K decompressions on Pass 0 (5,673.9 ms / 3.0 GB/s vs 68.7 ms idle), while
wiring the mapping with `mlock` eliminated the compression (`0` hog compressions, `0` swap-ins,
217.3 ms Pass 0, matching native `newBufferWithLength:` at 283.4 ms). `MetalExecutor` now wires
non-mappable GPU-only weight blobs with best-effort `mlock` by default (bounded by `maxBlobBytes`,
opt-out via `MVGPU_PIN_WEIGHTS=0`).

**Served.** The InferenceService from `k8s/manifests/33-qwen4-35b-a3b.yaml` (524,288-token context,
q8_0 K/V, MTP drafting, vision projector loaded), 2026-12-05; server-side timings,
`cache_prompt: false`, seed 1234, so repeated runs of a case drew the same tokens and only the timing
varies (`results/2026-12-05-qwen4/served/`; the script is `results/2026-12-04-qwen4/served/served.py`).

| Prompt | Sampling | Prefill t/s | Generation t/s | Drafts accepted |
|---|---|---|---|---|
| 56 tokens, 512 generated | greedy | 12.2*, 306, 336 | 92.2, 93.7, 97.3 | 45% |
| 56 tokens, 512 generated | T 1.0, top-p 0.95 | 345, 289, 335 | 87.5, 89.6, 89.5 | 39% |
| 31,930 tokens, 256 generated | T 1.0, top-p 0.95 | 1,216, 1,207 | 78.8, 79.4 | 34% |
| 126,505 tokens, 256 generated | T 1.0, top-p 0.95 | 1,135, 1,126 | 76.0, 77.0 | 40% |

\* The first request after the server started. A 56-token prompt is too short for prefill speed to
mean much. The same cases on 2026-12-04, on a busier machine, ran 64 to 88 t/s
(`results/2026-12-04-qwen4/served/`).

A vision request (a solid red image, "what color is this?") answered "red".

**1M tokens** also fits the region, but only with a q4_0 V cache (q8_0 K/V at 1M needs about 16.2 GiB
for KV and compute), and the 4-bit V cache costs about a third of generation speed: with MTP, warm,
over the cluster network, 512K with q8_0/q8_0 ran 86.8-87.3 t/s, 512K with q8_0/q4_0 54.3-54.5, and 1M
with q8_0/q4_0 57.3-58.1. These were single requests whose raw outputs were not kept.

## v0.1.0 on the M6 (2026-12-05)

A new user's path on the M6 (32 GB, macOS 27.2.1, Command Line Tools, no Xcode): this repo at
`140fc21`, apple/container 1.7.1 with `git am container/*.patch` (it applied as written) and `make
BUILD_CONFIGURATION=release container` (164 s), the v0.1.0 release's `vmlinux-arm64-gpu` (checksum
OK), and the README quickstart, with the image loaded locally under its ghcr.io name. Raw outputs and
the script: `results/2026-12-05-m6/`. The native side is the same from-source llama.cpp build at
e339c7d31, built on the M5 Max and copied over.

- **Quickstart**: in `m6-test.sh`, the first run after the services started printed nothing (an
  early connection failure that curl doesn't retry). Rerun on the same Mac (`quickstart-rerun.txt`),
  the first request got a 503 while the model loaded, curl retried, and Qwen3-0.6B answered at 157
  t/s. The quickstart now waits for `/health` first; the same wait, timed, answered at 157 t/s.
- **`test-backend-ops -b MTL0`**: 21,647 of 21,647 in a `--gpus` container, the same passing names as
  native.
- **Five interleaved rounds**, `llama-bench -p 512 -n 128 -fa 1 -r 3`, mean of the round means, t/s:

| | native | `--gpus` container |
|---|---|---|
| Qwen3-8B Q4_K_M, pp512 | 857.8 | 859.0 |
| Qwen3-8B Q4_K_M, tg128 | 28.8 | 29.0 |
| Gemma 3 12B Q5_K_M, pp512 | 545.6 | 553.2 |
| Gemma 3 12B Q5_K_M, tg128 | 17.17 | 16.99 |

Qwen4-35B-A3B on the M6 was not attempted. The smallest of unsloth's quants is 19.8 GiB
(`qwen4-hf-listing.json`: path and size of every GGUF file from the Hugging Face tree API for
`unsloth/Qwen4-35B-A3B-GGUF`, fetched 2026-12-05). In 32 GB that would have to fit beside macOS, with
the weights on the host and the n-gram table (10.7 GiB in the Q4 file) plus the KV cache inside the
container VM's memory; and a 1-bit quant would say little about the model.

## Not done yet

- An executor process for the `mtlv` path (the metal-cpp path has one per guest context, with blobs
  granted only to the context that made them); pause/resume. Since 2026-11-22 the `mtlv` path checks
  that a command buffer names only its own context's buffers, but its contexts still share the
  device's GPU address space, so the device takes one mtlv tenant at a time unless the operator opts
  in.
- The guest memory corruption under host swap (it also happens with no custom device; above). A later A/B crashed 3 of 12 runs on 4K-page guests and 0 of 12 on 16K-page guests: [window-and-page-size.md](window-and-page-size.md).
- TensorFold in a container (needs ICBs, residency sets, events, counters forwarded, or a TensorFold
  backend over mtlv).
- Per-container GPU memory budget from the executor's blob accounting.

## Apple's metal-cpp, 1:1 (M6, 2026-11-13)

The same device, with a second guest path: Apple's metal-cpp headers, unmodified, on a Linux
runtime that forwards every Metal message to the host generically (plan, method and every finding:
[metal-cpp-spike.md](metal-cpp-spike.md)). Same M6 and VM as above.

- **MLX** on its Metal backend in the guest prints exactly what it prints natively, 3 runs of 3:
  run-time-compiled kernels (elementwise, reductions, softmax, matmul at 64, 512 and fp16, sort)
  and `mlx.metallib` kernels (layer norm, RMS norm, RoPE, attention, random), with the NAX kernels
  native MLX uses on the M6. Raw output: [results/2026-11-13-m6/mlx/](results/2026-11-13-m6/mlx).
- **Conformance** (`poc/mtlcpp/check.sh`, PASS): compute, textures and samplers, blits and
  mipmaps, function constants, argument buffers, events, heaps, an offscreen render pass, arrays,
  completion handlers, asynchronous compiles, libraries from files, metal-cpp's constants, and
  threads waiting on each other's signals, each
  identical natively and in the guest; 236 of 236 ABI shapes; every escape attempt refused.
  Raw output: [results/2026-11-13-m6/metal-cpp-conformance/](results/2026-11-13-m6/metal-cpp-conformance).
- **A real model**: SmolLM2-360M on MLX (`poc/mlx/mlx_llm.cpp`, greedy, 32 tokens) generates the
  same tokens as natively with the same first-step logits, 3 runs of 3: 9.4 ms per token in the
  guest (106 tokens/s), 5.85 ms natively (171 tokens/s). It took 64 ms before round trips were cut
  from about 1,000 per token to 6 (spike doc, 2026-11-14). Raw:
  [results/2026-11-14-m6/model/](results/2026-11-14-m6/model).
- **Speed**, medians of three runs, 2026-11-14, with the executor in its own process
  (raw: [results/2026-11-14-m6/bench/](results/2026-11-14-m6/bench)):

  | | native | guest metal-cpp | guest `mtlv` |
  |---|---|---|---|
  | sync call (a value that can change) | 0 µs | 49.8 µs | 33.4 µs |
  | empty command buffer, waited | 11.5 µs | 65.7 µs | 57.7 µs |
  | one dispatch, waited | 83 µs | 165 µs | 146 µs |
  | 100 dispatches per command buffer, waited | 170 µs | 298 µs | 234 µs |
  | dispatch rate | 1.59 M/s | 0.96 M/s | 1.39 M/s |
  | bandwidth | 146 GB/s | 145 GB/s | 145 GB/s |

  With the executor in `mvgpu-host`, the loop took 281 µs and a sync call 35 µs (2026-11-13,
  [results/2026-11-13-m6/metal-cpp-bench/](results/2026-11-13-m6/metal-cpp-bench)).

- **Not 1:1 yet**: presentation (no display in the guest); APIs that reach host files, processes
  or Mach ports, refused by design (libraries from files go through guest data instead); buffers
  over guest memory (`newBufferWithBytesNoCopy`); `allocatedSize` of a shared buffer under 16 KiB
  (16384 in the guest, its length natively); Metal 4 render and machine-learning encoders untested.
  Compressed textures, readbacks over 3 MiB and Metal 4 compute are covered since 2026-11-14.
- **Isolation**: each guest context's executor is its own process, under a deny-by-default
  sandbox. A guest program that trips a fatal Metal assertion stops only its own executor; the
  host and the other guests keep running (`tests/crash.cpp`, in `check.sh`). A forged GPU address
  (Metal 4 argument tables take any number) reads 0 of another guest program's 1,024 values; with
  the executors in one process it read all 1,024 (`tests/forge.cpp`,
  [results/2026-11-14-m6/security/](results/2026-11-14-m6/security)). Cost: about 15 µs per round trip (49 vs 34 µs for a
  synchronous call), 6% on the 100-dispatch loop, and 38 ms when a guest process starts its
  executor ([results/2026-11-13-m6/metal-cpp-bench/](results/2026-11-13-m6/metal-cpp-bench), the
  `executor-*` folders).

## 60 GB Qwen4-35B-A3B-8bit past the PCI BAR: MLX and TensorFold in a 16 GB container (M5 Max, 2026-12-12)

Apple M5 Max (128 GB unified memory, `recommendedMaxWorkingSetSize` 107.5 GiB, macOS 27.2.1),
apple/container 1.7.1 with all 12 patches (`0001` through `0012`, including `MsgExec` fast-path
dispatch and Tier-2 host-backed buffer transfers), Linux arm64 guest (`vmlinux-arm64-gpu`, 8 vCPU,
16 GB RAM, default 8 GiB PCI BAR).

Model: `Qwen4-35B-A3B-8bit`, locally quantized from BF16 `Qwen/Qwen4-35B-A3B` with
`mlx_vlm convert -q --q-bits 8 --q-group-size 64` (8.560 bits/weight, 55.8 GiB on disk /
59.89 GB loaded GPU weights across 3,263 tensors: 945 tensors / 59.16 GB > 4 MiB in Tier-2
host-backed Metal memory, and 2,318 tensors / 0.72 GB <= 4 MiB in Tier-1 direct SHM).

### Parity check

`poc/mlx/test_python_mlx.py` (matmul + softmax, 4-bit quantized matmul, fused RMSNorm/RoPE/SDPA,
rfft, `mx.compile`, custom `mx.fast.metal_kernel`, `mlx.nn` autograd) matched native macOS M5 Max
byte-for-byte in both default Tier-1/2 mode and forced 100% Tier-2 (`MTLCPP_DIRECT_SHM_MAX_MB=0`).

### Throughput (44 prompt tokens, 128 output tokens, `temperature=0.0`, 3 runs)

| Engine | Environment | Load | Warmed Gen | vs Native | Wall (44p+128g) | GPU Mem | PCI BAR Used | Guest RSS |
|---|---|---|---|---|---|---|---|---|
| **TensorFold 1.4.2** | Native macOS | 8.2 s | **101.23 t/s** (end-to-end) | 100% | 1.264 s | 63.9 GiB wired | - | - |
| **TensorFold 1.4.2** | Linux container (`metal-virtio`) | 60.2 s | **98.44 t/s** (end-to-end) | **97.2%** | **1.300 s** | **63.9 GiB wired** | **807 MB** | **344 MB** |
| **MLX (`mlx-vlm 0.8.4`)** | Native macOS | 9.81 s | **67.35 t/s** | 100% | 2.01 s | 60.87 GB peak | - | - |
| **MLX (`mlx-vlm 0.8.4`)** | Linux container (`MLX_MAX_MB=500`) | 58.34 s | **38.83 t/s** | 57.7% | 5.57 s | 60.96 GB peak | ~888 MB | 258 MB |
| **MLX (`mlx-vlm 0.8.4`)** | Linux container (default `max_mb=50`) | 59.27 s | **25.25 t/s** | 37.5% | 6.64 s | 60.86 GB peak | 888 MB | 258 MB |

Notes:

- **TensorFold in a Linux container (`98.44 t/s`, 97.2% of native):** TensorFold's Zig Metal
  backend drives Metal directly through `objc_msgSend`. Cross-compiling TensorFold (`origin/main`
  / `1.4.2`) for `aarch64-linux-gnu` with Zig 0.17.0 (embedding `.metallib` shaders compiled by
  `xcrun metal` on the Mac) and linking against `poc/mtlcpp/runtime` (`libmtlcpp.a` with the
  Objective-C C-API shim in `objc_c_api.cpp`) ran unmodified against the host `MsgExec` allowlist
  with zero host changes. Greedy output was token-for-token identical to native macOS TensorFold,
  with 0.28 ms/token total boundary overhead (1.300 s vs 1.264 s wall).
- **Tier-2 shadow reclamation bug found on Qwen4:** Qwen4's 20.5B-parameter Per-Layer N-gram
  Embedding (PLE) shards are 160,003,584 bytes (not a multiple of Linux's 4 KiB page size).
  MLX's `MetalAllocator` rounded `MTL::Buffer::length()` up to 160,006,144 bytes, so
  `didModifyRange(0, size * itemsize)` fell 2,560 bytes short of `hb.length` and skipped
  unmapping the guest shadow, OOM-killing a 16 GB container on shard 4. Moving `contents()` inside
  `Load::eval_cpu`'s worker lambda and passing `mtl_buf->length()` to `didModifyRange:` fixed it
  completely (59.89 GB loaded in 255 MB guest RSS).
- **Why MLX Qwen4-35B-A3B trails TensorFold over virtio:** MLX's default `max_mb_per_buffer=50`
  commits a new `MTLCommandBuffer` after every large `gather_qmm` MoE op (~337 commits/token on
  Qwen4's 40 layers), each serializing on `flush_async()`'s single in-flight batch wait
  (25.25 t/s). Raising `MLX_MAX_OPS_PER_BUFFER=500 MLX_MAX_MB_PER_BUFFER=500` jumped MLX to
  38.83 t/s (+54%); raising to 4000 MB removed GPU/encoding overlap and dropped back to 25.87 t/s.
  TensorFold's fused kernels emit far fewer command buffers and messages per token, reaching
  98.44 t/s (97.2% of native) in the same container.
