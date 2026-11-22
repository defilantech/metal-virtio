# apple/container with `--gpus`

The metal-virtio device running inside apple/container instead of the standalone VZ host in
`host/`. Two patches against apple/container **1.7.1** (`a15b4609`, which pins containerization
**0.54.0**). Prototype.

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
- 8 GiB host-visible shared-memory window per VM.

`0002` brings the device up to the host as of 2026-11-14:

- The metal-cpp guest path (Apple's metal-cpp headers, unmodified, in the guest): the `MsgExec`
  target, with `mtlcpp_wire.h` and the generated tables vendored beside it from
  `poc/mtlcpp/runtime` and `host/Sources/MsgExec`.
- One executor process per guest context (`mvgpu-exec`, `ExecIPC`), under a deny-by-default
  sandbox. The Makefile stages, signs and archives it next to `container-runtime-linux`, where the
  device looks for it. The `mtlv` path still runs in the runtime helper.

The guest needs a kernel with `CONFIG_DRM_VIRTIO_GPU`; container's default kernel (Kata's) doesn't
have it. See [../kernel](../kernel).

## Build and run

```sh
git clone --branch 1.7.1 https://github.com/apple/container.git && cd container
git am /path/to/metal-virtio/container/*.patch
make BUILD_CONFIGURATION=release container        # installs into ./bin and ./libexec, no sudo
bin/container system start --install-root "$PWD" --enable-kernel-install

bin/container run --rm --gpus all --kernel /path/to/vmlinux-arm64-gpu \
  docker.io/library/debian:trixie-slim ls -l /dev/dri
```

Pass `--install-root`. On a Mac that also has a stock apple/container (Homebrew, the installer),
launchd can keep running the stock API server and plugins registered by an earlier `system start`,
and then nothing has the device: `--gpus` is dropped without an error, the VM boots without a GPU,
and the runtime helper logs no `gpu:` lines. Check with
`ps -p $(pgrep -x container-apiserver) -o comm=`; if it isn't this tree's `bin/container-apiserver`,
stop the stock one (`launchctl bootout gui/$(id -u)/<label>` for each `com.apple.container.*`
label in `launchctl list`) and start again.

Use a release build: the Metal executor runs in the runtime helper. Device log lines appear in
`bin/container system logs` as `gpu: ...` (device created, `DRIVER_OK`, per-VM stats on stop).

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
- The window size is fixed; no per-container GPU memory budget (design.md 7.7).
- The `mtlv` path's executor runs in the runtime helper, not in its own process.
- `container cluster` nodes don't take `--gpus`.
