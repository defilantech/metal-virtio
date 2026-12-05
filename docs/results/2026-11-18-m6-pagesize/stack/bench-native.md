| model                          |       size |     params | backend    | threads |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --------------: | -------------------: |
| qwen3 8B Q4_K - Medium         |   4.68 GiB |     8.19 B | MTL,BLAS   |       2 |           pp512 |       827.05 ± 15.48 |
| qwen3 8B Q4_K - Medium         |   4.68 GiB |     8.19 B | MTL,BLAS   |       2 |           tg128 |         27.47 ± 0.14 |

build: b1b770d (1)
