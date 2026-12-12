# Benchmarks and tests for the container path

The scripts behind the 2026-11-12 results in [../../docs/poc-results.md](../../docs/poc-results.md);
raw outputs are in [../../docs/results/2026-11-12](../../docs/results/2026-11-12). Each takes an output
directory as its first argument.

Common environment:

| Variable | Default | What |
|---|---|---|
| `CONTAINER` | `container` | the CLI built from [../../container](../../container) (needs `--gpus`) |
| `GPU_KERNEL` | required where used | a kernel built with [../../kernel](../../kernel) and `gpu.fragment` |
| `MODELS` | `poc/models` | GGUF files |
| `NODE` | `macnode` | the container machine running the microk8s node |
| `TF_MODEL`, `TENSORFOLD` | | MLX model directory and binary, for the TensorFold run |

Native baselines use `poc/llama.cpp-native/build/bin` (`llama-bench`, `llama-simple`, `llama-server`).
Images: `llmkube-llama-mtlv:dev` and, for correctness runs, `llmkube-llama-mtlv:test`
(`TARGET=test ../image/build.sh llmkube-llama-mtlv:test`).

| Script | What it measures |
|---|---|
| `llama-bench-interleaved.sh` | native, VM (`host/`), `--gpus` container and LLMKube pod, three rounds, three models |
| `loadtest.py` | concurrent streaming chat load against any OpenAI-compatible endpoint (stdlib only) |
| `loadtest-native-llamacpp.sh` | native `llama-server` with the flags LLMKube gives the pod, under `loadtest.py` |
| `loadtest-tensorfold.sh` | native TensorFold with the LLMKube metal-agent's command line, under `loadtest.py` |
| `greedy.sh` | greedy output native vs container (`llama-simple`), native server vs pod (temperature 0) |
| `sharing.sh` | two `--gpus` containers at once; two pods sharing one node's device |
| `quotas.sh` | two pods sharing one node VM with `gpu-ctx-memory` / `gpu-ctx-aperture`: rogue pod hits its quota cleanly while a co-located serving pod stays up |
| `contention.sh` | interactive decode p50/p95/p99 latency on Pod A solo vs. under heavy prefill from Pod B (plus optional native two-process baseline); see also `scripts/bench-metal-contention.swift` and [../../docs/results/2026-12-12-m6-contention/](../../docs/results/2026-12-12-m6-contention/README.md) |
| `context-limits.sh` | 27B at 65536 and 98304 context with a 25k-token prompt; memory breakdown |
| `host-memory.sh` | where a loaded 27B shows up in host memory statistics |
| `lifecycle.sh` | ten back-to-back GPU containers, pod delete, node machine stop and start |

`test-backend-ops` is a single command:

```sh
container run --rm --gpus all --kernel "$GPU_KERNEL" --cpus 8 --memory 16g \
  llmkube-llama-mtlv:test /app/test-backend-ops -b MTL0
```

`container machine run` re-splits its arguments, so the scripts pass JSON through files and parse
`-o json` on the Mac. The node VM's address can change when the machine restarts; the scripts look it
up from the node's InternalIP.
