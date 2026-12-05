| model                          |       size |     params | backend    | threads |  fa |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --: | --------------: | -------------------: |
| qwen3 8B Q4_K - Medium         |   4.68 GiB |     8.19 B | MTL,BLAS   |       2 |   1 |           pp512 |        844.37 ± 7.73 |
| qwen3 8B Q4_K - Medium         |   4.68 GiB |     8.19 B | MTL,BLAS   |       2 |   1 |           tg128 |         25.74 ± 1.39 |

build: e339c7d (1)
