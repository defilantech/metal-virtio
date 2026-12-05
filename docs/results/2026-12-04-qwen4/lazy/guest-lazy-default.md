| model                          |       size |     params | backend    | ngl |         lm |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | --: | ---------: | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 | mmap+mlock |           pp512 |         12.02 ± 0.06 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 | mmap+mlock |           tg128 |          6.95 ± 0.15 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |       mmap |           pp512 |         12.37 ± 0.01 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |       mmap |           tg128 |          7.24 ± 0.17 |

build: unknown (0)
