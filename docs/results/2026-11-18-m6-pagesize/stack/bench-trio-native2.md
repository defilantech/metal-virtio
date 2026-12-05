| model                          |       size |     params | backend    | threads |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --------------: | -------------------: |
| qwen3 8B Q4_K - Medium         |   4.68 GiB |     8.19 B | MTL,BLAS   |       2 |           pp512 |        858.94 ± 4.93 |
| qwen3 8B Q4_K - Medium         |   4.68 GiB |     8.19 B | MTL,BLAS   |       2 |           tg128 |         29.81 ± 0.02 |

build: b1b770d (1)
