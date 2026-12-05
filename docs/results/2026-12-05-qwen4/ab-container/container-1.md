| model                          |       size |     params | backend    | ngl |  fa | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | --: | --: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |           pp512 |      2387.14 ± 50.03 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |           tg128 |         89.35 ± 0.45 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |  pp512 @ d32768 |      1743.99 ± 22.80 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |  tg128 @ d32768 |         84.14 ± 0.29 |

build: unknown (0)
