| model                          |       size |     params | backend    | threads |  fa | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |           pp512 |      2512.21 ± 11.05 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |           tg128 |         91.73 ± 0.13 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |  pp512 @ d32768 |      1845.77 ± 26.85 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL,BLAS   |       6 |   1 | off        |  tg128 @ d32768 |         86.00 ± 0.09 |

build: e339c7d (1)
