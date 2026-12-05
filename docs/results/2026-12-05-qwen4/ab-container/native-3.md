| model                          |       size |     params | backend    | threads |  fa | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |           pp512 |      2502.05 ± 11.34 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |           tg128 |         91.51 ± 0.07 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |  pp512 @ d32768 |       1831.00 ± 2.62 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |  tg128 @ d32768 |         85.98 ± 0.15 |

build: e339c7d (1)
