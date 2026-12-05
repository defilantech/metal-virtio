| model                          |       size |     params | backend    | ngl |  fa | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | --: | --: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |           pp512 |      1427.57 ± 38.18 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |           tg128 |         85.09 ± 0.35 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |  pp512 @ d32768 |       1213.20 ± 5.41 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |  tg128 @ d32768 |         80.31 ± 0.47 |

build: unknown (0)
