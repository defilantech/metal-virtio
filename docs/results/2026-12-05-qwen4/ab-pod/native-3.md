| model                          |       size |     params | backend    | threads |  fa | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |           pp512 |       2546.86 ± 7.56 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |           tg128 |         91.40 ± 0.28 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |  pp512 @ d32768 |      1748.81 ± 30.75 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |  tg128 @ d32768 |         86.04 ± 0.25 |

build: e339c7d (1)
