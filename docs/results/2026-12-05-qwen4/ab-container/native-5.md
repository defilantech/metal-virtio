| model                          |       size |     params | backend    | threads |  fa | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |           pp512 |       2504.43 ± 3.72 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |           tg128 |         91.36 ± 0.23 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |  pp512 @ d32768 |       1863.83 ± 9.02 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |  tg128 @ d32768 |         86.03 ± 0.18 |

build: e339c7d (1)
