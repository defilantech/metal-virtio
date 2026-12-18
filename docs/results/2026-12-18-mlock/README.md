# Weight-blob `mlock` experiment under host memory pressure (#6)

Apple M5 Max (128 GB, macOS 27.2.1 26B131, `vm.global_user_wire_limit = 116,823,110,451` / 108.8 GiB), 2026-12-18.

## Method

`scripts/bench-mlock-pressure.m` allocates a 16 GiB incompressible buffer (matching a quantized LLM weight blob), measures an idle Metal compute read pass, spawns `scripts/hog.c` at 96 GiB for 12 s to put the host under heavy compression/swap pressure, then runs 5 Metal compute read passes spaced 500 ms apart while `hog` continues pressing, recording `host_statistics64` VM deltas (`compressions`, `decompressions`, `swapins`).

Three modes compared on the same Mac:

- `unpinned`: `shm_open` + `mmap(MAP_SHARED)` + `newBufferWithBytesNoCopy:` (previous `mvgpu-host` weight blob path)
- `mlock`: `shm_open` + `mmap(MAP_SHARED)` + `mlock` + `newBufferWithBytesNoCopy:`
- `native`: `[MTLDevice newBufferWithLength:options:MTLResourceStorageModeShared]`

## Raw output

```text
mode=unpinned idle=68.7ms (250.1 GB/s) | under_pressure: 5673.9 79.4 77.0 79.6 78.1 ms (pass0=3.0 GB/s, best=223.2 GB/s) | hog_comp=1793147 pass_decomp=550393 pass_swapin=7
mode=mlock    idle=68.3ms (251.7 GB/s) | under_pressure: 217.3 79.3 79.5 79.3 77.0 ms (pass0=79.1 GB/s, best=223.2 GB/s) | hog_comp=0 pass_decomp=10776 pass_swapin=0
mode=native   idle=68.9ms (249.4 GB/s) | under_pressure: 283.4 79.6 77.3 78.5 78.8 ms (pass0=60.6 GB/s, best=222.2 GB/s) | hog_comp=0 pass_decomp=5471 pass_swapin=0
```

## Finding

Confirmed: under host memory pressure, macOS aggressively compresses/evicts unpinned `shm_open` weight blobs (`1,793,147` compressed pages during the pressure burst and `550,393` decompressions on the first GPU pass, dropping Pass 0 from 250.1 GB/s to 3.0 GB/s — an 82x stall vs idle and 26x slower than `mlock`), whereas native `newBufferWithLength:` is not compressed (`0` hog compressions).

Best-effort `mlock` on non-mappable (`!VIRTGPU_BLOB_FLAG_USE_MAPPABLE`) GPU-only weight blobs eliminates the compression/eviction (`0` hog compressions, `0` swap-ins, Pass 0 `217.3 ms` vs native `283.4 ms`). `MetalExecutor.createResource` now pins non-mappable blobs by default (bounded by `maxBlobBytes`, opt-out via `MVGPU_PIN_WEIGHTS=0`), and `munlock`s them on deallocation.
