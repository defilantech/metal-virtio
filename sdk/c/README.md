# libmetal_virtio (C11 Guest SDK)

`libmetal_virtio` is the stable, versioned C11 guest library for `metal-virtio`
(Wire Protocol v2, capset 24). It provides a zero-C++-dependency ABI designed for
C, C++, Rust, Go, and Zig consumers running inside Linux VMs, OCI containers,
and Kubernetes pods on Apple Silicon hosts.

## Features

- **Strict C11 ABI (`MV_ABI_VERSION == 1`)**: public header [`include/metal_virtio.h`](include/metal_virtio.h) compiles cleanly with `-std=c11 -Wall -Wextra -Werror -Wpedantic` and uses only standard C11 headers.
- **Structured errors**: every fallible function returns `mv_status` and records a thread-local diagnostic message retrieved via `mv_last_error()`. No exceptions cross the ABI boundary.
- **Device discovery & capabilities**: queries `mtlv_caps` (device name, Apple GPU family, Metal 3/4 support, `host_page_size`, `recommended_max_working_set_size`, `max_buffer_length`, `shm_size`) and supports optional Kubernetes pod quota attachment (`METAL_VIRTIO_QUOTA_TOKEN`).
- **First-class AOT `.metallib` loading**: `mv_library_new_with_data()` loads precompiled executable `.metallib` binaries via `MTLV_OP_LIBRARY_NEW_DATA` (opcode 14). Optional runtime MSL compilation is also supported via `mv_library_new_with_source()`.
- **Tier-1 shared and Tier-2 host-backed buffers**:
  - `MV_BUFFER_TIER1_SHARED`: zero-copy PCI BAR `HOST3D` blobs (`mv_buffer_contents()` returns a guest pointer).
  - `MV_BUFFER_TIER2_PRIVATE`: non-mappable `HOST3D` blobs outside the 8-16 GiB PCI BAR aperture that scale up to `max_buffer_length` / `--gpu-memory`. CPU uploads and readbacks (`mv_buffer_write()` / `mv_buffer_read()`) stream automatically in page-aligned chunks over an internal reusable multi-slot staging ring.
- **Compute, blit, and synchronization**: command queues, enqueue-ordered command buffers, compute encoders (`set_pipeline`, `set_buffer`, `set_bytes`, `set_threadgroup_memory_length`, `memory_barrier_buffers`, `dispatch_threadgroups`), blit copy/fill encoders, and shared events (`encode_signal_event`, `encode_wait_event`, `mv_shared_event_wait`).

## Build and Test

With Make (Linux arm64 or macOS for offline tests):

```bash
make -C sdk/c test
```

With CMake:

```bash
cmake -S sdk/c -B build-sdk
cmake --build build-sdk
ctest --test-dir build-sdk --output-on-failure
```

Install headers, static/shared libraries, and `metal-virtio.pc`:

```bash
make -C sdk/c install PREFIX=/usr/local
pkg-config --cflags --libs metal-virtio
```

## On-Device Guest Conformance Test

Inside a Linux VM or container with `/dev/dri/renderD128` attached:

```bash
./sdk/c/build/test_conformance
# Optionally include AOT .metallib loading verification:
./sdk/c/build/test_conformance --metallib /path/to/kernels.metallib
```
