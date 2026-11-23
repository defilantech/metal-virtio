The 2026-11-22 security hardening, validated in a VM and in apple/container on the M6.

Apple M6, 32 GB, macOS 27.2.1, on AC power. Code: the security-hardening branch at 56418be plus the
escape test fix committed with these results. llama.cpp 1.0.0 (b1b770d) in the guest (with
poc/llama.cpp-mtlv.patch) and natively, both built on the M6. Guest: Debian 13, kernel
6.12.117+deb13-arm64 (4 KiB pages), 8 vCPU, 8 GB RAM, 8 GiB window: scripts/run.sh --shm-gb 8
--mem-gb 8 --cpus 8. Default limits, no --allow-shared-mtlv. The Mac's other VM was stopped for these
runs; free memory stayed at 82% or more and swap did not grow.

Native references were regenerated on the M6 and kept on the host only (vm/ref, vm/mlx/ref), out of
vm/work, which the guest can write (scripts/native-refs.sh): llama-simple output, test-backend-ops, and
MLX's mlx_check and SmolLM2 outputs. The MLX references are byte-identical to the 2026-11-13 and
2026-11-14 ones.

Scripts that ran: scripts/ (step1.sh, step1b.sh, step1c.sh, step2.sh). Each step's timestamps and one-line
results: step1/*.status, step2/step2.status.

Step 1, standalone VM

- poc/mtlcpp/check.sh 2: PASS (step1/check-final.log). compile_all ok; ABI 236 of 236; escape: all
  refused; a forged GPU address does not reach another guest program's buffer; compute, conformance,
  handlers, threads, metal4, textures and metallib each identical to native twice; crash isolation;
  MLX identical to native twice; SmolLM2-360M, 32 greedy tokens, identical (9.0 ms per token).
  The first check.sh run on this host stopped before the guest part because metal-cpp had not been
  fetched yet (poc/mtlcpp/setup.sh); step1.status shows it.
- The escape test, fixed. Its first run reported "-[NSString init] on a live string: RAN"
  (step1/check-before-test-fix.log). The host had refused it: step1/host-escape-excerpt.txt is from the
  final run, and the first run's device log has the same "-init on an initialized object is not
  allowed" line. The test was wrong. The guest runtime pipelines init (it never waits for an init
  answer), so the refusal surfaced on the next call that waits, "-[NSString hash]", which was then
  reported as refused although the host never judged hash. The test now sends init, reads the
  refusal at the next waiting call (-[NSString length], which runs on its own as a control), and then
  checks that the string is still there with its length unchanged. hash gets its own batch, and the
  host refuses it ("-[__NSCFString hash] is not allowed").
  Mutation check: against a host built with the init check removed, the test reports RAN
  (step1/escape-mutation.txt). A first revision that only looked at the next waiting call still said
  "refused" under the mutation, because the init the host ran consumed the receiver and the next
  call failed for that reason (step1/escape-mutation-first-revision.txt). The unchanged-length check
  closes that.
- test-backend-ops -b MTL0: 19,266 of 19,266 passed, 0 failed, 8,143 not supported; the set of passing
  test names is identical to native (tbo-summary.txt).
- llama-simple, 64 greedy tokens, "Write a short paragraph about the history of the Linux kernel.":
  byte-identical to native for Qwen3-0.6B Q8_0 and Qwen3-8B Q4_K_M (step1/greedy-*).
- poc/mlx/repeat.sh 100: 100 of 100 identical to native, twice: with the MLX binary from before the
  hardening (step1/repeat-first-boot.txt) and after check.sh relinked it against the runtime it built
  (step1/repeat-after-relink.txt).
- scripts/bench-interleaved.sh (step1/bench/summary.txt), mean of three round means, tokens/s:

  Model                 test   native   VM       VM/native   before the hardening (2026-11-14)
  Qwen3-8B Q4_K_M       pp512  854.64   856.82   100.3%      100.5%
  Qwen3-8B Q4_K_M       tg128   29.57    29.18    98.7%      100.5%
  Gemma 3 12B Q5_K_M    pp512  533.00   526.61    98.8%      100.0%
  Gemma 3 12B Q5_K_M    tg128   16.79    16.94   100.9%       99.7%

  Within noise of the earlier run. The host was busier at the start (load average 4.7 to 5.4), which
  moved the native numbers as well (Gemma pp512 native 553 on 2026-11-14, 533 here). The 98.7% comes
  from one low VM round (28.52; the other two 29.55 and 29.47).

Step 2, apple/container 1.7.1 with container/0001-0003 (step2/)

- Built on the M6 from a clean 1.7.1 checkout with `git am container/*.patch`: the resulting tree is the
  one recorded when the patches were made (68c77abe), and scripts/check-vendored.sh says the vendored
  files match. `make BUILD_CONFIGURATION=release container`, then `bin/container system start
  --install-root "$PWD"`; the running API server is this tree's.
- `container run --gpus all --kernel <gpu kernel>`: /dev/dri/card0 and /dev/dri/renderD128 in the
  container (step2/dri.txt).
- test-backend-ops -b MTL0 in a --gpus container (the guest-built llama.cpp 1.0.0 binaries mounted
  read-only into debian:trixie-slim): 19,266 of 19,266, passing names identical to native.
- llama-simple in a --gpus container: byte-identical to native for both models.
- Two mtlv processes in one container VM (step2/tenants.sh: a Qwen3-8B llama-bench, then a second
  llama-bench 12 s later while the first runs):
  - Default: the second is refused (exit 1; "another context already uses the mtlv path (one mtlv
    tenant per device; --allow-shared-mtlv shares it)"). The first completes (exit 0; pp512 844.9,
    tg256 29.52). step2/two-processes-default/, step2/gpu-log.txt.
  - --gpu-allow-shared-mtlv: both complete (exit 0). step2/two-processes-shared/.

Seen, not changed

- The refusal text names the standalone host's flag (--allow-shared-mtlv). In apple/container the
  option is --gpu-allow-shared-mtlv. The device files are vendored unchanged, so the text is shared.
- One "executor ... refused: unreachable" line in the device log, as the SmolLM2 program's context
  closed: a write to an executor that was already ending. The program's output was complete and
  identical to native. Not seen in the 200 MLX repeat runs.
- The host unit tests (swift test) did not run on the M6: its Command Line Tools have no XCTest. They
  pass on the M5 Max (129 of 129).
