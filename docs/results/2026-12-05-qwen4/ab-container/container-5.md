| model                          |       size |     params | backend    | ngl |  fa | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | --: | --: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |           pp512 |      1359.36 ± 12.28 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |           tg128 |         85.37 ± 0.22 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |  pp512 @ d32768 |      1228.47 ± 13.19 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |  tg128 @ d32768 |         81.09 ± 0.70 |

build: unknown (0)
