| model                          |       size |     params | backend    | ngl |  fa | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | --: | --: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |           pp512 |      1272.80 ± 24.80 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |           tg128 |         85.45 ± 0.09 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |  pp512 @ d32768 |      1137.53 ± 12.96 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |  tg128 @ d32768 |         80.52 ± 0.05 |

build: unknown (0)
