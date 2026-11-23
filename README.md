# metal-virtio

Metal compute for Linux VMs on Apple silicon, through a virtio-gpu device built on macOS 27's
`VZCustomVirtioDevice` API. The guest uses the stock Linux `virtio_gpu` driver; a small library
(`mtlv`) turns Metal-style calls into a command stream on a new virtio-gpu context type; the host
replays it on a real `MTLDevice` and shares buffers zero-copy through the virtio shared-memory
region. llama.cpp's own Metal kernels run unchanged; only its two Objective-C files get a Linux
counterpart.

The goal is GPU-accelerated LLM inference in Linux containers and Kubernetes pods on Macs
(apple/container, LLMKube) without a host-side agent. This repo is a prototype, not the
upstream implementation; see [docs/design.md](docs/design.md) for the intended design.

## Status

On an M5 Max (128 GB), llama.cpp in a Debian VM through this device:

- Qwen3.8-27B Q4_K_M (17.7 GB): 769 t/s prompt, 26.6 t/s generation vs 755 / 25.8 native.
- Nemotron-Super-49B Q6_K (38 GB) loads and runs in the same range as native.
- `test-backend-ops`: 19,206 passed, 0 failed, identical to native Metal.
- Greedy output byte-identical to native.
- Same device in apple/container (patched 1.7.1, `container run --gpus`): Qwen3-8B Q4_K_M
  2,766 t/s prompt, 95.4 t/s generation vs 2,786 / 97.4 native ([container/](container));
  `test-backend-ops` identical to native.
- LLMKube serving Qwen3.8-27B from an ordinary pod on a `container machine` microk8s node: same
  throughput and the same greedy output as native `llama-server`, under concurrent load too ([k8s/](k8s)).
- An M6 `container machine` joined to an existing microk8s cluster as a GPU worker, through a routed
  path (apple/container has no bridged networking): LLMKube schedules onto it, and pods on other
  nodes call its model across the Calico overlay ([k8s/join/](k8s/join)).

On an M6 (32 GB, macOS 27.2.1), the same VM, llama.cpp 1.0.0: prompt and generation at parity
(Qwen3-8B 30.32 vs 30.16 t/s native, Gemma 3 12B 17.15 vs 17.20), `test-backend-ops` identical to
native, llama.cpp's Metal 4
tensor path on in the guest, and the same 8 GiB window cap. With the M6 deep in swap, guest kernel
memory sometimes reads back damaged. It happens just as often in a VM with no custom device at all,
so it is not this device; it is being reported to Apple
([details](docs/poc-results.md#guest-memory-corruption-under-host-memory-pressure-not-this-device-open-with-apple)).

**Apple's metal-cpp, 1:1** ([docs/metal-cpp-spike.md](docs/metal-cpp-spike.md)): instead
of a hand-written subset, Apple's metal-cpp headers, unmodified, build on Linux, and every Metal
call they make is forwarded to the host's Metal generically, from a table generated from the
headers (2,566 class and selector pairs). On the M6:

- MLX, built in the guest on its Metal backend, prints exactly what it prints natively (JIT and
  `mlx.metallib` kernels, NAX matmul and attention), with a ~30-line patch to MLX.
- A real model on MLX (SmolLM2-360M, Llama architecture, from its safetensors) generates the same
  32 greedy tokens as natively, with the same first-step logits: 9.4 ms per token in the guest,
  5.85 ms natively (from 64 ms, by cutting round trips from about 1,000 per token to 6).
- Conformance programs (compute, textures including BC, ETC2/EAC and ASTC, readbacks over 3 MiB,
  render, argument buffers, events, heaps, completion handlers, threads, Metal 4 queues, compiler,
  argument tables and residency sets, libraries from files) are identical to native.
- A llama.cpp-shaped loop of 100 dispatches per command buffer: 298 µs vs 234 µs for `mtlv` and
  170 µs native.
- The host runs only what metal-cpp declares, each argument checked against the method's real type,
  and every index, offset or range either checked (against Metal's limits or the table's real size) or left to the GPU;
  methods with ones nobody checks, raw resource IDs, and anything that reaches host files, processes
  or Mach ports are off the list. `tests/escape.cpp` and the host tests try the attacks found so far.
- On the metal-cpp path, each guest context's Metal work runs in its own process (`mvgpu-exec`)
  under a deny-by-default sandbox with a private directory. A guest that trips a fatal Metal
  assertion takes down only its own executor, and a forged GPU address cannot reach another guest's
  memory (it can when executors share a process: `tests/forge.cpp`). It costs about 15 µs per round
  trip and 38 ms when a guest process starts.
- The `mtlv` path, which llama.cpp uses, still runs in the device's own process, where every mtlv
  context shares one GPU address space. So the device takes one mtlv tenant at a time unless the
  operator opts in to sharing, and shared mtlv tenants are not isolated from each other. See
  [SECURITY.md](SECURITY.md).

Details: [docs/poc-results.md](docs/poc-results.md). Earlier device-level spike (driver binding,
zero-copy, window size, round-trip cost): [docs/spike-results.md](docs/spike-results.md).

Requires macOS 27 (`VZCustomVirtioDevice`). The shared-memory window is 8 GiB at most on both
Macs tested (M5 Max 128 GB, M6 32 GB); model weights don't use it (they're copied once into GPU-only host memory).

## Layout

| Path | What |
|---|---|
| `host/` | Swift tool `mvgpu-host`: boots a Debian arm64 VM with Virtualization.framework and implements the virtio-gpu device + Metal executor (protocol v2). `native-bench` runs the spike kernels natively. `mvgpu-exec` is the sandboxed per-context executor for the metal-cpp path. |
| `poc/mtlv/` | Guest library: `mtlv.h` (the Metal subset llama.cpp uses), `mtlv.cpp` (DRM virtgpu ioctls), `mtlv_proto.h` (wire protocol v2), `smoke.cpp` (tests). |
| `poc/mtlcpp/` | Apple's metal-cpp in the guest: Linux shim headers (`include/`), the generator (`gen/`, run on macOS), the runtime (`runtime/`: `objc_msgSend` trampoline, AAPCS64 decoder, virtio transport, wire format), conformance, ABI, escape and benchmark programs (`tests/`), `check.sh` and `bench.sh`. Host side: `host/Sources/MsgExec`. |
| `poc/mlx/` | MLX on the metal-cpp runtime: Linux patch, guest build script, check program. |
| `poc/llama.cpp-mtlv.patch` | Linux Metal backend for llama.cpp on mtlv, against `poc/LLAMA_CPP_BASE_COMMIT`. |
| `poc/setup-llama.sh` | Recreates `poc/llama.cpp` (patched) and `poc/llama.cpp-native` (baseline). |
| `poc/build-guest.sh` | Builds llama.cpp inside the VM. |
| `poc/memcheck.c`, `poc/execcheck.c` | Guest memory checkers: a data pattern re-verified each pass, and cold code pages executed before they are read; both report damaged pages by guest physical address. |
| `scripts/` | Fetch the Debian image + cloud-init seed, run the VM, ssh in, probe window sizes, interleaved native-vs-VM `llama-bench` (`bench-interleaved.sh`), guest memory integrity under host memory pressure (`memtest.sh` with `hog.c`, `hostmon.sh`). |
| `kernels.metal` | Spike kernels for `mvgpu-host native-bench`. |
| `container/` | Patch for apple/container 1.7.1: the device as a containerization `VZInstanceExtension`, `container run --gpus`, `container machine create --gpus`. |
| `k8s/` | LLMKube on a Mac node: llama-server image, node machine image, manifests, benchmarks. |
| `kernel/` | Guest kernels for container VMs: cz's config-arm64 plus `CONFIG_DRM_VIRTIO_GPU` (and a Kubernetes-node fragment). |
| `docs/` | Design, results, LLMKube POC plan. |

## Reproduce

```sh
scripts/setup.sh                                    # Debian 13 arm64 disk, ssh key, seed ISO -> vm/
scripts/run.sh --shm-gb 8 --mem-gb 16 --cpus 8      # build + sign host, boot VM (foreground)
scripts/ssh.sh 'sudo apt-get install -y g++ cmake'

poc/setup-llama.sh                                  # llama.cpp trees at the pinned commit
scripts/ssh.sh 'cd /mnt/spike/poc/mtlv && g++ -O2 -std=c++17 -o /tmp/smoke smoke.cpp mtlv.cpp -lpthread && /tmp/smoke'
scripts/ssh.sh /mnt/spike/poc/build-guest.sh
scripts/ssh.sh '~/llama-build/bin/llama-bench -m /mnt/spike/poc/models/<model>.gguf -p 512 -n 128 -r 3'
```

The repo root is shared into the guest at `/mnt/spike` (virtio-fs). Put models in `poc/models/`
(APFS clones with `cp -c` cost no disk).

metal-cpp (guest needs `clang lld libblocksruntime-dev make`; a Mac with Xcode builds the test `.metallib`):

```sh
poc/mtlcpp/setup.sh                                 # Apple's metal-cpp at the pinned commit
poc/mtlcpp/make-metallib.sh                         # needs Xcode's Metal compiler
poc/mtlcpp/check.sh 2                               # every check, native vs guest, PASS/FAIL
poc/mtlcpp/bench.sh <label> 3                       # native vs guest metal-cpp vs guest mtlv
```

## Next

- Root cause of the guest memory corruption seen on the M6 under host swap.
- The `mtlv` path in a sandboxed per-context process too (the metal-cpp path already is); a
  per-container GPU memory budget.
- metal-cpp: the guest's cost per message (what is left between 9.4 and 5.85 ms per token).
- KV cache in GPU-only memory for long contexts.
- The real home in apple/containerization.

## License

Apache License 2.0, the same license as apple/container and apple/containerization. See
[LICENSE](LICENSE) and [NOTICE](NOTICE).

The patches in `container/`, `poc/llama.cpp-mtlv.patch` and `poc/mlx/mlx-linux.patch` apply to
apple/container (Apache 2.0), llama.cpp (MIT) and MLX (MIT). The upstream code they carry as
context stays under its own project's license. Apple's metal-cpp is not included:
`poc/mtlcpp/setup.sh` fetches it at a pinned commit.
