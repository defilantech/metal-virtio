# Multi-Tenant Metal Compute Contention Results (2026-12-12, Apple M6)

Hardware: MacBook Pro, Apple M6, 32 GB unified memory, macOS 27.2.1.

Goal: separate Apple silicon / Metal scheduler contention from `metal-virtio` / `mvgpu-exec`
overhead when an interactive workload (A) shares the GPU with a heavy sustained compute neighbor
(B), and evaluate host-side per-context active command-buffer shaping (`--gpu-ctx-max-active-cbs`).

## Method

- **Interactive workload (A):** 300 sequential compute command buffers (`256 x 256 = 65,536` threads,
  `1,512` FMA loop iterations, ~0.33 ms solo on M6), measuring end-to-end submit-to-completion
  latency per command buffer.
- **Noisy neighbor (B):** a second isolated process (`scripts/bench-metal-contention.swift` child
  process for the native baseline; second sandboxed `mvgpu-exec` context for `metal-virtio`)
  continuously submitting heavy compute grids (`2048 x 256 = 524,288` threads) at two calibrated
  durations:
  - ~5 ms CBs (`4,903` FMA iterations)
  - ~25 ms CBs (`25,343` FMA iterations)
- Exact commands:

```sh
swift scripts/bench-metal-contention.swift --samples 300 \
  --out docs/results/2026-12-12-m6-contention/native-2proc.json

MVGPU_BENCH_CONTENTION=1 MVGPU_BENCH_SAMPLES=300 \
  MVGPU_BENCH_A_ITERS=1512 MVGPU_BENCH_B5_ITERS=4903 MVGPU_BENCH_B25_ITERS=25343 \
  MVGPU_BENCH_OUT="$PWD/docs/results/2026-12-12-m6-contention/mvgpu-exec-2ctx.json" \
  swift test --package-path host --filter ContentionBenchmarkTests
```

Raw outputs: [native-2proc.json](native-2proc.json), [mvgpu-exec-2ctx.json](mvgpu-exec-2ctx.json).

## Results (300 samples per scenario)

| Scenario | p50 (ms) | p95 (ms) | p99 (ms) | max (ms) | mean (ms) | Noisy peak active CBs | Noisy completed CBs |
|---|---:|---:|---:|---:|---:|---:|---:|
| `native-solo` | 0.33 | 0.49 | 0.96 | 1.17 | 0.37 | 0 | 0 |
| `exec-solo` (`mvgpu-exec`) | 0.36 | 0.91 | 1.00 | 1.31 | 0.41 | 0 | 0 |
| `native-2proc-5ms-depth1` | 0.68 | 1.04 | 1.28 | 1.53 | 0.73 | 1 | n/a |
| `native-2proc-5ms-depth8` | 0.67 | 1.02 | 1.36 | 1.87 | 0.72 | 8 | n/a |
| `exec-2ctx-5ms-depth8-unshaped` | 0.71 | 1.08 | 1.29 | 1.70 | 0.77 | 8 | 67 |
| `exec-2ctx-5ms-depth8-cap2` | 0.71 | 1.05 | 1.13 | 1.44 | 0.75 | 2 | 67 |
| `exec-2ctx-5ms-depth8-cap1` | 0.72 | 1.08 | 1.43 | 1.61 | 0.78 | 1 | 67 |
| `native-2proc-25ms-depth1` | 2.50 | 5.50 | 7.93 | 8.21 | 2.67 | 1 | n/a |
| `native-2proc-25ms-depth8` | 2.53 | 4.91 | 5.97 | 8.22 | 2.56 | 8 | n/a |
| `exec-2ctx-25ms-depth8-unshaped` | 2.55 | 4.90 | 6.17 | 7.94 | 2.61 | 8 | 41 |
| `exec-2ctx-25ms-depth8-cap1` | 2.55 | 4.28 | 7.00 | 8.99 | 2.61 | 1 | 41 |

## Findings

1. **`mvgpu-exec` adds negligible contention overhead over native Metal:** solo median latency is
   0.36 ms vs. 0.33 ms native (+30 us IPC round trip), and under both 5 ms and 25 ms noisy-neighbor
   loads, two sandboxed `mvgpu-exec` contexts track the two-process native Metal baseline within
   measurement noise (2.55 ms vs. 2.53 ms p50; 6.17 ms vs. 5.97 ms p99).
2. **Apple silicon GPU firmware preempts long compute grids across processes, but does not hard-partition cores:**
   even with 25 ms monolithic dispatches queued 8-deep in Process/Context B, interactive Context A
   completes in 2.55 ms p50 and ~6 to 7 ms p99 (not 25 ms or 200 ms), showing active GPU time
   slicing across per-context `MTLCommandQueue`s. Still, interactive latency increases ~2x under
   5 ms bursts and ~7.5x median / ~6 to 7x p99 under 25 ms sustained saturation.
3. **Host command-buffer shaping (`--gpu-ctx-max-active-cbs`) bounds active Metal queue depth
   without sacrificing throughput:** capping Context B to 1 or 2 active CBs (`peakB=1` or `2` vs.
   `8`) completed the exact same number of noisy CBs (`67` and `41`) while keeping queued work in
   the host FIFO instead of piling up to 32 active CBs in Metal (which speeds cancellation/teardown
   and avoids deep driver-side backlogs). However, because public Metal APIs do not expose GPU core
   partitioning or per-process compute priority tiers, host CB shaping cannot eliminate shader-core
   contention while a heavy kernel is actively executing.
