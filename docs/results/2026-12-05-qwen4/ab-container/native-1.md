| model                          |       size |     params | backend    | threads |  fa | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |           pp512 |       2539.68 ± 7.08 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |           tg128 |         91.77 ± 0.03 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |  pp512 @ d32768 |      1790.85 ± 50.44 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |  tg128 @ d32768 |         85.08 ± 0.30 |

build: e339c7d (1)
