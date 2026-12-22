<p align="center">
  <img src="docs/assets/banner.png" alt="metal-virtio: your Mac's GPU, inside Linux. A Linux guest running llama.cpp or MLX talks through the stock virtio_gpu driver to a VZCustomVirtioDevice on the macOS 27 host, which runs the work on Metal." width="100%">
</p>

# metal-virtio

Metal GPU compute for Linux VMs on Apple silicon. A custom virtio-gpu device, written in Swift on
macOS 27's `VZCustomVirtioDevice`, carries Metal work from the guest to the Mac's GPU, and the guest
drives it with the stock Linux `virtio_gpu` driver, so there are no guest kernel patches (container
VMs need a kernel with that driver enabled: [kernel/](kernel/README.md)). llama.cpp's Metal backend
and MLX run in the guest with the same output as native, and llama.cpp generates at native speed from
8B models up in a plain VM, in apple/container, and in a Kubernetes pod.

## Status

A prototype. It runs on the two Macs I have tested (my M5 Max laptop with 128 GB, and an M6 with
32 GB, both on macOS 27), and the wire format, tools and patches will change. It is not part of
apple/container or apple/containerization. I'd like a generic virtio-gpu device to land in
apple/containerization, and I want to work toward that through that project's contribution process.

## Try it

You need an Apple silicon Mac on macOS 27 and Xcode 26.4 or later (apple/container's `BUILDING.md`
requirement for building it). This
serves a small model from a Linux container on the Mac's GPU, in about the time the build takes.

```sh
# 1. apple/container 1.8.0 with this repo's patches. Each user has one set of container services, so
#    stop any container you already run first (`container system stop`). Don't build under
#    ~/Documents or ~/Desktop: apple/container's BUILDING.md says network creation may fail there.
git clone https://github.com/defilantech/metal-virtio.git
git clone --branch 1.8.0 https://github.com/apple/container.git && cd container
git am ../metal-virtio/container/*.patch
make BUILD_CONFIGURATION=release build
make BUILD_CONFIGURATION=release DEST_DIR="$PWD/" SUDO= ALLOW_MISSING_CLUSTER_SHIM=true install  # ./bin and ./libexec, no sudo
bin/container system start --install-root "$PWD" --enable-kernel-install

# 2. A guest kernel with virtio_gpu (built by kernel/build-gpu-kernel.sh; container's default
#    kernel doesn't have the driver)
curl -fLO https://github.com/defilantech/metal-virtio/releases/download/v0.2.0/vmlinux-arm64-gpu
curl -fLO https://github.com/defilantech/metal-virtio/releases/download/v0.2.0/SHA256SUMS
grep ' vmlinux-arm64-gpu$' SHA256SUMS | shasum -a 256 -c -
gh attestation verify vmlinux-arm64-gpu -R defilantech/metal-virtio   # optional: built by this repo's CI

# 3. llama-server on the GPU, from a Linux container, with any GGUF model in ~/models
bin/container run -d --name llm --gpus all --kernel ./vmlinux-arm64-gpu --cpus 4 --memory 8g \
  -v ~/models:/models:ro -p 127.0.0.1:8080:8080 \
  ghcr.io/defilantech/llmkube-llama-mtlv:e339c7d \
  -m /models/Qwen3-0.6B-Q8_0.gguf -ngl 99 --host 0.0.0.0 --port 8080
for i in $(seq 120); do curl -sf http://127.0.0.1:8080/health > /dev/null && break; sleep 1; done   # model loading
curl -sf http://127.0.0.1:8080/health > /dev/null || echo "llama-server not up after 120 s (see the Local Network note below)"
curl -s http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"messages":[{"role":"user","content":"Say hello in five words."}],"max_tokens":40}' \
  | grep -o '"predicted_per_second":[0-9.]*'   # a couple of hundred tokens/s for this model
bin/container system logs --last 5m | grep 'gpu: ctx'   # the device's log of the guest's GPU contexts
```

To run llama.cpp's `test-backend-ops` correctness suite without building the image yourself:

```sh
bin/container run --rm --gpus all --kernel ./vmlinux-arm64-gpu --cpus 4 --memory 8g --entrypoint /app/test-backend-ops ghcr.io/defilantech/llmkube-llama-mtlv:e339c7d-test -b MTL0
```

If curl's connection is reset rather than refused, macOS may be asking for, or have denied, Local
Network access for the container tools: check System Settings, Privacy & Security, Local Network.
To go back to the stock tools: `bin/container system stop`, then start your usual `container`.
Kubernetes (a `container machine` joining a cluster as a GPU worker) is in [k8s/join/](k8s/join/README.md);
it boots `vmlinux-arm64-gpu-k8s` (or `vmlinux-arm64-gpu-k8s-16k`), also in the release, which adds the
netfilter and ipset options Calico needs.

**Choosing 4K vs 16K guest kernels:** releases from `v0.2.0` ship both 4 KiB (`vmlinux-arm64-gpu`,
`vmlinux-arm64-gpu-k8s`) and 16 KiB (`vmlinux-arm64-gpu-16k`, `vmlinux-arm64-gpu-k8s-16k`) builds.
Use `vmlinux-arm64-gpu` (4 KiB) for `container run` on apple/container 1.8.0: `vminitd:0.60.1` sets
an 80 MiB `memory.high` cgroup cap on itself, which a 16 KiB page kernel exceeds during boot and
throttles. For `container machine` VMs (which boot systemd instead of `vminitd`) and Macs that may
push into host swap (for example 16 to 32 GB machines), pick `-16k`: every guest crash seen under
heavy host swap was on a 4K guest ([docs/window-and-page-size.md](docs/window-and-page-size.md)).

### Tested on

| Mac | macOS | Paths |
|---|---|---|
| MacBook Pro, M5 Max, 128 GB | 27.2.1 | standalone VM, `--gpus` container, `container machine` as a Kubernetes worker |
| MacBook Pro, M6, 32 GB | 27.2.1 | standalone VM, `--gpus` container, `container machine` as a Kubernetes worker; this quickstart from a fresh build with Command Line Tools only |

If you run it on another Mac, please open a report with the "It ran on my Mac" issue form, whether it
worked or not. To automate the build, kernel verification, `test-backend-ops` check, and pre-fill
that report in one command, run:

```sh
scripts/try-it.sh                           # add --model ~/models/<file>.gguf for llama-bench, --full-ops for all ops
```

## What works

| | Result |
|---|---|
| llama.cpp `test-backend-ops` (llama.cpp 1.0.0, M6) | 19,266 of 19,266 pass in the guest, the same set of tests as native Metal |
| llama.cpp greedy output | byte-identical to native (Qwen3-0.6B, Qwen3-8B, Qwen3.8-27B) |
| Generation, Qwen3.8-27B Q4_K_M, M5 Max | 25.15 t/s in the VM, 25.36 in a container, 25.70 in an LLMKube pod; 25.45 native |
| Generation, Qwen3-8B Q4_K_M, M6 | 30.63 t/s on a 4K-page guest, 30.72 on a 16K-page guest; 29.81 to 30.27 native |
| A model bigger than the shared region | Nemotron-Super-49B Q6_K (38 GiB) loads and runs in the same range as native |
| MLX on its Metal backend (M6) | its check program prints exactly what it prints natively, 100 runs of 100 |
| A model on MLX | SmolLM2-360M (C++): the same 32 greedy tokens and first-step logits as native; 9.4 ms per token vs 5.85 ms native |
| Python `mlx` + `mlx-lm` in a Linux container (M6) | `poc/mlx/test_python_mlx.py` (matmul, 4-bit QMM, RMSNorm/RoPE/SDPA, FFT, `mx.compile`, custom `metal_kernel`, `mlx.nn` autograd) is byte-identical to native; `mlx-community/Qwen3-8B-4bit` generates at 33.36 t/s vs 34.14 t/s native (97.7%) |
| `Qwen4-35B-A3B-8bit` (55.8 GiB) past the 8 GiB PCI BAR in a 16 GB Linux container (M5 Max) | TensorFold 1.4.2 (Linux arm64 Metal over `libmtlcpp.a`): **98.44 t/s** end-to-end vs **101.23 t/s** native (**97.2%**), token-for-token identical, 63.9 GiB wired on Metal, 807 MB PCI BAR used, 344 MB guest RSS. Python MLX (`mlx-vlm 0.8.4`): 60.96 GB peak GPU memory, 258 MB guest RSS, 25.25 t/s default / 38.83 t/s with `MLX_MAX_MB_PER_BUFFER=500` vs 67.35 t/s native ([docs/poc-results.md](docs/poc-results.md)) |
| metal-cpp conformance | compute, textures (BC, ETC2/EAC, ASTC), render, argument buffers, events, heaps, completion handlers, threads, Metal 4 queues: output identical to native |
| apple/container | `container run --gpus all` with thirteen patches on 1.8.0 (containerization 0.60.1); `test-backend-ops` identical to native |
| Long context, M5 Max | Qwen4-35B-A3B UD-Q4_K_XL (with MTP drafting and its vision projector) serves at a 524,288-token context from an LLMKube pod on a 30 GiB `container machine` with a 16 GiB region; `llama-bench` in the pod: generation 95 to 97% of native, prefill 88% at depth 0 and 97% at a 32K depth ([docs/poc-results.md](docs/poc-results.md)) |
| Kubernetes | a `container machine` joined my home microk8s cluster as a worker; unmodified LLMKube scheduled a model onto it, and a pod on another node called it (27.6 t/s vs 28.1 native) |
| Isolation | a forged GPU address reads 0 of 1,024 values from another guest context's buffer on both the `mtlv` and metal-cpp paths |

Method, raw outputs and the runs that went wrong: [docs/poc-results.md](docs/poc-results.md) (llama.cpp,
apple/container, Kubernetes, host swap), [docs/metal-cpp-spike.md](docs/metal-cpp-spike.md) (metal-cpp,
MLX, the executor), [docs/spike-results.md](docs/spike-results.md) (the first device spike),
[docs/window-and-page-size.md](docs/window-and-page-size.md) (the 64-bit PCI window, and 4K vs 16K
guests under host swap).

## How it fits together

```
 Linux guest (unpatched kernel)                macOS 27 host
 llama.cpp Metal backend    MLX, metal-cpp code
         |                        |
   mtlv (Metal subset)     metal-cpp runtime (objc_msgSend in the guest)
         +-----------+------------+
                     | DRM virtgpu ioctls
 stock virtio_gpu ====== virtqueues ======>  virtio-gpu device (VZCustomVirtioDevice)
                                               '-- mvgpu-exec: one sandboxed process
                                                   per guest context (mtlv and metal-cpp)
 shared buffers <===== same pages, no copy =====>  MTLBuffer (bytesNoCopy)
```

- **The device** (`host/`) is render-only virtio-gpu with one new context type, blob resources,
  fences and a host-visible shared-memory region. `mvgpu-host` boots a Debian arm64 VM with it; the
  patches in `container/` put the same device into apple/container.
- **Two guest paths.** `mtlv` is a hand-written subset of about 40 Metal calls, enough for llama.cpp,
  whose kernels and op code run unchanged; only its two Objective-C files get a Linux counterpart.
  The metal-cpp path builds Apple's metal-cpp headers, unmodified, against Linux shim headers and a
  small runtime that forwards every message, using a table generated from the headers.
- **Memory.** Buffers the guest touches live in the shared-memory region, and the host wraps the same
  pages as an `MTLBuffer`. Model weights are copied once into GPU-only host memory outside the region,
  so host memory bounds model size, not the region. Design: [docs/design.md](docs/design.md).

## Build and run

You need an Apple silicon Mac on macOS 27. The metal-cpp checks and MLX also need Xcode's Metal
compiler, which is a separate download (`xcodebuild -downloadComponent MetalToolchain`); llama.cpp
doesn't. Run from the repo root.

A standalone VM and llama.cpp:

```sh
scripts/setup.sh                                  # Debian 13 arm64 disk, ssh key, seed ISO -> vm/
scripts/run.sh --shm-gb 8 --mem-gb 16 --cpus 8    # build and sign the host tool, boot the VM;
                                                  # it stays in the foreground, so use a second terminal
scripts/ssh.sh 'sudo apt-get install -y g++ cmake'
poc/setup-llama.sh                                # llama.cpp trees at the pinned commit
scripts/ssh.sh /mnt/spike/poc/build-guest.sh      # build llama.cpp in the guest
scripts/ssh.sh '~/llama-build/bin/llama-bench -m /mnt/spike/poc/models/<model>.gguf -p 512 -n 128 -r 3'
```

The repo root is shared into the guest read-only at `/mnt/spike`, and `vm/work` read-write at
`/mnt/work` (the guest's build output); `scripts/run.sh` builds the host tools outside the repo, under
`~/Library/Caches/metal-virtio`. Models go in `poc/models/`. metal-cpp (the guest needs
`clang lld libblocksruntime-dev make`):

```sh
poc/mtlcpp/setup.sh             # Apple's metal-cpp at a pinned commit (not vendored)
poc/mtlcpp/make-metallib.sh     # the test .metallib, needs Xcode's Metal compiler
poc/mtlcpp/check.sh 2           # every check, native vs guest: PASS or FAIL
poc/mtlcpp/bench.sh <label> 3   # native vs guest metal-cpp vs guest mtlv
```

MLX is built twice from the same commit: once on the Mac, because `mlx.metallib` and the generated
JIT sources need Apple's Metal compiler, and once in the guest from those outputs (the guest needs
`clang lld make cmake libblocksruntime-dev libc++-dev libc++abi-dev libopenblas-dev liblapacke-dev`):

```sh
poc/mlx/build-mac.sh --model    # MLX for macOS, native reference output, SmolLM2-360M (pinned)
scripts/ssh.sh 'bash /mnt/spike/poc/mlx/build-guest.sh /mnt/spike/vm/mlx/src \
  /mnt/spike/vm/mlx/build-mac/_deps /mnt/spike/vm/mlx/build-mac/mlx/backend/metal/jit ~/mlx-build'
poc/mtlcpp/check.sh 2           # now also MLX and the model, against native
poc/mlx/repeat.sh 100           # the MLX check 100 times
```

Python `mlx` and `mlx-lm` in a Linux arm64 container (`apple/container` with `--gpus`):

```sh
poc/mtlcpp/setup.sh
poc/mlx/build-mac.sh
poc/mlx/build-image.sh metal-virtio-mlx:dev
bin/container run --rm --gpus all --kernel /path/to/vmlinux-arm64-gpu --cpus 8 --memory 12g \
  metal-virtio-mlx:dev
bin/container run --rm --gpus all --kernel /path/to/vmlinux-arm64-gpu --cpus 8 --memory 12g \
  metal-virtio-mlx:dev mlx_lm.generate --model mlx-community/Qwen3-8B-4bit \
  --prompt "Explain virtio-gpu in one sentence." --max-tokens 128 --temp 0.0
```

apple/container with `--gpus` (details in [container/](container/README.md), the guest kernel in
[kernel/](kernel/README.md); Kubernetes on a Mac node in [k8s/](k8s/README.md) and
[k8s/join/](k8s/join/README.md)):

```sh
git clone --branch 1.8.0 https://github.com/apple/container.git && cd container
git am /path/to/metal-virtio/container/*.patch
make BUILD_CONFIGURATION=release build
make BUILD_CONFIGURATION=release DEST_DIR="$PWD/" SUDO= ALLOW_MISSING_CLUSTER_SHIM=true install
bin/container system start --install-root "$PWD" --enable-kernel-install
bin/container run --rm --gpus all --kernel /path/to/vmlinux-arm64-gpu \
  docker.io/library/debian:trixie-slim ls -l /dev/dri
```

## Limits

- **macOS 27 only.** `VZCustomVirtioDevice` is new in macOS 27.
- **The shared-memory region is 8 GiB, or 16 GiB in a container machine with the right memory
  size.** It becomes a PCI BAR in the guest's 64-bit MMIO window, which is exactly 16 GiB and, for the
  RAM sizes I measured, starts at the guest RAM size plus 2 GiB. A BAR is a power of two and starts on
  a multiple of its size, so 8 GiB always fits and more fits only when the window starts on a 16 GiB
  boundary: under direct kernel boot, a 16 GiB region worked with 14 or 30 GiB of guest RAM and failed
  with 2, 16 or 48. Both `mvgpu-host` and apple/container (`container run/create --gpus --gpu-shm`,
  `container machine create --gpus --gpu-shm`, `container machine set gpu-shm=...`) refuse
  combinations that can't map before boot, with a message naming the sizes that work. Without that
  check, EFI boot (the standalone VM) passes `validate()` over 8 GiB and stops about 55 ms after
  start, and direct boot brings virtio-gpu up without the region and reports no error. The guest
  page size
  makes no difference. Weights stay out of the region on both paths (`mtlv` copies weights into
  host-private buffers, and `metal-cpp` places shared buffers >4 MiB or over 50% of the region in
  Tier-2 host-backed `MTLBuffer`s outside the PCI BAR, streaming CPU reads/writes through a reusable
  16 MiB staging blob and reclaiming guest shadow RAM on `didModifyRange:`). On `mtlv`, the KV cache
  stays in the region: with 8 GiB, Qwen3.8-27B serves at a 98,304 context and fails cleanly at
  131,072; with 16 GiB, Qwen4-35B-A3B serves at 524,288. On `metal-cpp` / MLX, both weights and
  large KV caches live in Tier-2 host Metal memory bounded by host RAM / `--gpu-memory`, not the
  PCI BAR window.
- **Guest crashes under heavy host swap.** On the M6 (32 GB), guests sometimes crash when the host is
  deep in swap: module code reads back as zeros, a kernel stack end is overwritten, or a kernel
  pointer reads as NULL. It happens with no custom device attached (1 of 3 no-device runs in my first
  controlled set, 5 of 15 across all setups). A later A/B with no device crashed 3 of 12 runs on 4K-page
  guests and 0 of 12 on 16K-page guests: suggestive, not proof (one-sided Fisher's exact test,
  p ≈ 0.11). Every crash I've seen was on a 4K guest; the M5 Max never got deep into swap in those crash A/B runs and never showed it. Use
  a 16K guest kernel if you can, and leave the host memory to spare. Pressure also costs speed: with
  a second large VM beside a node VM holding Qwen4-35B-A3B, on a Mac deep in swap, prefill ran at 51
  to 57% of native in 3 of 5 runs because macOS compressed unwired `shm_open` weight blobs. A
  controlled 16 GiB + 96 GiB `hog` test confirmed this (5,674 ms unpinned vs 217 ms with `mlock`,
  matching native `MTLBuffer` at 283 ms; [docs/results/2026-12-18-mlock/](docs/results/2026-12-18-mlock/README.md)),
  and the device now wires non-mappable GPU-only weight blobs with best-effort `mlock` by default
  (bounded by `--gpu-memory`, opt-out via `MVGPU_PIN_WEIGHTS=0`). `kernel/` ships `16k.fragment` to build 16K kernels (`vmlinux-arm64-gpu-16k`,
  `vmlinux-arm64-gpu-k8s-16k`), and releases include both 4K and 16K builds.
- **Not 1:1 on the metal-cpp path (by design):** presentation (no display in the guest), MetalFX,
  and APIs that reach host files, processes or Mach ports (refused by design). `newBufferWithBytesNoCopy`
  (with pointer identity and custom deallocator blocks), small shared buffer `allocatedSize`, and
  Metal 4 compute, render, and machine-learning encoders are covered by the conformance suite.
- **Other engines.** TensorFold runs in a Linux arm64 container over the metal-cpp / ObjC C-API
  runtime (`poc/mtlcpp/runtime/objc_c_api.cpp`): on Apple M5 Max, TensorFold 1.4.2 serves
  `Qwen4-35B-A3B-8bit` (55.8 GiB weights, 63.9 GiB wired on Metal) inside a 16 GB RAM Linux
  container with an 8 GiB PCI BAR at **98.44 t/s vs 101.23 t/s native (97.2%)** and identical
  greedy output, using 807 MB of the PCI BAR and 344 MB guest RSS. Optional macOS-only paths
  (Apple Neural Engine via `IOSurface` and GPU timestamp counter sampling) fall back cleanly.
- **Small models pay for the boundary:** about 4 to 5% on generation for Qwen3-0.6B (2.6 ms per
  token), within noise from 8B up.
- **Compute isolation on shared GPU nodes:** per-context `mvgpu-exec` processes isolate GPU memory,
  crashes, and `MTLCommandQueue` encoding, and Metal preempts long compute grids across processes
  with no extra contention overhead from `mvgpu-exec` over native two-process Metal. However, Metal
  does not hard-partition GPU cores or expose per-process compute priority tiers: a co-located pod
  saturating the GPU still raises an interactive pod's latency (measured on M6: 0.36 ms solo to
  0.71 ms p50 under 5 ms bursts and 2.55 ms p50 / 6.17 ms p99 under 25 ms sustained compute,
  matching native two-process Metal; [docs/results/2026-12-12-m6-contention/](docs/results/2026-12-12-m6-contention/README.md)).
  `--gpu-ctx-max-active-cbs` bounds active Metal queue depth per context, while strict interactive
  latency SLOs require separating batch and interactive workloads onto dedicated Mac nodes.
- **Also missing:** pause/resume and save/restore with the device
  attached, a Kubernetes DRA (`DRAConsumableCapacity` + CDI) driver and one-pod-per-VM CRI runtime
  (capacity-aware scheduling and host-enforced pod quota grants are implemented via the device
  plugin; see [docs/k8s-gpu-scheduling.md](docs/k8s-gpu-scheduling.md)),
  and bridged networking for machines (joining a cluster takes a route via the Mac and a Calico
  setting, see [k8s/join/](k8s/join/README.md)). The guest kernel needs `CONFIG_DRM_VIRTIO_GPU`,
  which apple/container's default kernel lacks.

## Security model

The threat is a malicious guest. [SECURITY.md](SECURITY.md) has the full model, what I assume, what is
not done, and how to report a problem privately. In short:
- The device copies each request out of guest memory once and parses only the copy, and checks the
  values it parses (blob numbers, offsets, sizes, indexes) before they reach Metal or an addition:
  release Metal doesn't range-check its arguments, some of its checks are assertions that end the
  process, and Swift traps on overflow. Bad input fails that request, not the device.
- A guest names blobs by number and may use only its own context's, by id and by generation, so ids
  reused after a guest reboot don't match. Limits per VM: 64 contexts, 32 executors, 16,384 blobs,
  GPU memory budget (defaulting to the device's recommended working set, configurable via
  `--gpu-memory` / `gpu-memory=...`, counting both virtio-gpu blobs and private `metal-cpp`
  executor allocations), 64 MiB per request, a command queue and 32 outstanding command buffers per
  context. Each allocation counts until its memory is actually freed.
- On the metal-cpp path, a message runs only if its (class or protocol, selector) pair is on an
  allowlist generated from metal-cpp, every argument's kind fits the method's real type, and every
  object argument is the class or protocol metal-cpp declares. Every index, offset or range argument
  on the list is checked (against Metal's limits or the table's real size) or is one only the GPU
  uses; the generator leaves off any method with one nobody checks. Also off: lifetime messages,
  introspection that prints host addresses, raw resource IDs, compile macros, NSArrays of unknown
  element type, and calls that reach host files, processes or Mach ports.
  `poc/mtlcpp/tests/escape.cpp` and the host tests try the attacks found so far.
- Each guest context (both `mtlv` and metal-cpp) gets its own executor process (`mvgpu-exec`) under
  a deny-by-default sandbox modeled on the profile macOS ships for its paravirtualized GPU process:
  no network, no starting processes, no view of other processes (it leads its own process group),
  one private directory to write. It gets blob memory only for blobs its own context created and no
  guest work until its sandbox self-check passes, and every executor is killed when the device stops.
- That process is the memory boundary. A shader or Metal 4 argument table can pass any GPU address:
  with executors in one process, one guest program read all 1,024 values of another's buffer; with
  a process per context it reads none (`tests/forge.cpp`, `TenancyTests`). It also contains Metal's
  process aborts on API misuse (`tests/crash.cpp`). It costs about 15 µs per round trip and 38 ms
  per start.
- Not covered: guest shaders still reach the host's shader compiler and GPU driver through Metal, as
  web content does through WebGPU; the sandbox is entered with `sandbox_init`, which is deprecated.
  The standalone VM is a development tool (it shares the repo read-only and `vm/work` read-write),
  and any GPU machine whose guest you don't trust, cluster nodes included, must be created with
  `--home-mount none`. Details: [SECURITY.md](SECURITY.md), [docs/design.md](docs/design.md) (section 8).

## Repo layout

| Path | What |
|---|---|
| `host/` | `mvgpu-host` (Swift): boots a Debian arm64 VM and implements the virtio-gpu device. `MtlvExec` (`mtlv`) and `MsgExec` (`metal-cpp`) run inside `mvgpu-exec`, one sandboxed executor process per guest context. |
| `poc/mtlv/`, `poc/llama.cpp-mtlv.patch` | The `mtlv` guest library, and a Linux Metal backend for llama.cpp on it (against `poc/LLAMA_CPP_BASE_COMMIT`). |
| `poc/mtlcpp/` | metal-cpp in the guest: Linux shim headers, the generator (`gen/`, runs on macOS), the runtime (`objc_msgSend` trampoline, AAPCS64 decoder, virtio transport), tests, `check.sh`, `bench.sh`. |
| `poc/mlx/` | MLX on the metal-cpp runtime: the Linux patch, Mac/guest C++ and Python build scripts, `Dockerfile` + `build-image.sh` for Python `mlx` + `mlx-lm` containers, and check/model programs. |
| `scripts/`, `poc/memcheck.c`, `poc/execcheck.c` | Set up, run and reach the VM, probe region sizes, interleaved native vs VM `llama-bench`, the host-swap harness and its memory checkers. |
| `.github/workflows/` | PR checks (`ci.yml`, `dco.yml`), automated releases (`release-please.yml`), and arm64 release artifacts (`release.yml`: llama.cpp image + guest kernels with build provenance). |
| `container/` | Thirteen patches for apple/container 1.8.0: the device as a `VZInstanceExtension` and `--gpus`; the sandboxed executor; the security hardening; the `gpu-shm` region size; per-context sandboxed executors for `mtlv`; shared-memory region validation; per-container `--gpu-memory` budget; per-context memory/aperture/blob quotas; host-enforced Kubernetes pod quota grants; per-context active command-buffer shaping; `MsgExec` hot-path dispatch; `MsgExec` host-backed buffer transfer ops; best-effort `mlock` pinning for non-mappable weight blobs. |
| `kernel/` | Guest kernels for container VMs: apple/containerization's `config-arm64` plus `CONFIG_DRM_VIRTIO_GPU`, a Kubernetes-node fragment, 16K page-size fragment, and upstream-targeted Linux `virtio-gpu` cleanup patches (`kernel/patches/`). |
| `k8s/` | LLMKube on a Mac node: images, capacity-aware device plugin (`device-plugin/`), manifests, benchmarks, and joining an existing cluster. |
| `docs/` | Design, wire protocol v2 specification ([protocol-spec.md](docs/protocol-spec.md)), Kubernetes GPU scheduling guide ([k8s-gpu-scheduling.md](docs/k8s-gpu-scheduling.md)), results and raw outputs. |

## Contributing

Contributions, bug reports, and hardware test reports are welcome. See
[CONTRIBUTING.md](CONTRIBUTING.md) for the workflow (Conventional Commits, DCO
sign-off, AI-assistance disclosure, and local checks),
[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md), [MAINTAINERS.md](MAINTAINERS.md), and
[SECURITY.md](SECURITY.md).

## License

Apache License 2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)), as for apple/container and
apple/containerization. The patches in `container/`, `poc/llama.cpp-mtlv.patch` and
`poc/mlx/mlx-linux.patch` apply to apple/container (Apache 2.0), llama.cpp (MIT) and MLX (MIT); the
upstream code they carry as context stays under its own project's license. Apple's metal-cpp is not
included: `poc/mtlcpp/setup.sh` fetches it at a pinned commit.

## Acknowledgements

Almost none of the hard parts are mine. llama.cpp's Metal backend and MLX do the real work in the
guest, Apple's metal-cpp headers build on Linux without a byte changed, the stock Linux `virtio_gpu`
driver needed nothing from me, and apple/container's extension hook gave the device a way in. The
Kubernetes path stands on microk8s, Calico, `squat/generic-device-plugin` and LLMKube.

## Related work

As far as I know, this is the first project in which llama.cpp and MLX run with their Metal
backends inside a Linux guest on a Mac, with the same output as native. llama.cpp also runs that way in
an apple/container container (same output as native) and in a Kubernetes pod on a `container machine`
node, at native speed from 8B models up (small models pay 4 to 5%; see Limits). The guest calls
Apple's Metal API, and the calls cross through the stock Linux `virtio_gpu` driver with no guest
kernel patches. Programs written against metal-cpp build unchanged against this repo's shim headers
and runtime (APIs the host doesn't forward fail at run time). llama.cpp's Metal ops and kernels run as
they are; its two Objective-C files get Linux counterparts, plus build changes and a five-line edit to
`ggml-metal.cpp` (`poc/llama.cpp-mtlv.patch`). MLX needs a small patch (~85 lines) for Linux build
plumbing, macOS-only API calls, and avoiding redundant same-stream `MTLSharedEvent` polling
(`poc/mlx/mlx-linux.patch`).

Others reach the Mac's GPU from Linux in other ways: they translate Vulkan, forward Metal, CUDA, ggml
or MLX work to a host process, or call an inference service that runs on the host.

- [MetalPassthrough](https://github.com/giuseppegambino92/MetalPassthrough): Metal compute shaders
  and CUDA/PTX programs from apple/container Linux containers on the Mac's GPU, through its own API and
  a custom virtio device that maps the container's memory zero-copy. It plugs into apple/container as a
  runtime plugin or a `--gpu` patch, and runs each guest process's GPU work in its own host process.
  It was published in November 2026, independently of this work.
- [llama.cpp `ggml-virtgpu`](https://github.com/ggml-org/llama.cpp/blob/master/docs/backend/VirtGPU.md):
  forwards ggml operations from a VM over virtio-gpu to a host ggml backend (ggml-metal on macOS).
- [libkrun/krunkit](https://github.com/libkrun/krunkit): VMs with virtio-gpu Venus, so guest Vulkan
  reaches the Mac's GPU through translation to Metal.
- [onexay/msl](https://github.com/onexay/msl): a WSL-style Linux environment for macOS 27. Its docs
  say Linux distributions don't get the Mac's GPU yet and that the work is in progress; its dev log
  (September 2026) records a spike of a custom virtio device with its own guest kernel driver,
  carrying llama.cpp's ggml-rpc to a Metal server on the host. Its notes attribute guest kernel
  memory corruption under host memory pressure with 4 KiB guest pages to Virtualization.framework's
  4 KiB IPA granule path ([msl#42](https://github.com/onexay/msl/issues/42)), and it uses 16 KiB pages
  to avoid it.
- [saiyam1814/kiac](https://github.com/saiyam1814/kiac): local Kubernetes on apple/container. With
  its opt-in GPU workers (beta, since September 2026) the whole cluster runs on krunkit VMs instead,
  and pods run llama.cpp on Vulkan through Venus. Since v0.13.0 (November 2026, alpha), pods on
  apple/container nodes can lease a Metal service on the Mac through a Kubernetes DRA claim, for fixed
  Metal compute or llama.cpp inference; that work runs on the host, not in the pod.
- [minikube's krunkit driver](https://minikube.sigs.k8s.io/docs/tutorials/ai-playground/): since
  minikube 1.37.0 (September 2025), an experimental driver on krunkit (above) lets Kubernetes pods on a
  Mac run llama.cpp with GPU acceleration.
- [container-toolkit-mlx](https://github.com/RobotFlow-Labs/container-toolkit-mlx): apple/container
  Linux containers call an MLX server on the Mac over vsock; the model runs on the host.
