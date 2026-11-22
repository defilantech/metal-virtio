| model                          |       size |     params | backend    | threads |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --------------: | -------------------: |
| gemma3 12B Q5_K - Medium       |   7.86 GiB |    11.77 B | MTL,BLAS   |       2 |           pp512 |        554.71 ± 0.52 |
| gemma3 12B Q5_K - Medium       |   7.86 GiB |    11.77 B | MTL,BLAS   |       2 |           tg128 |         17.01 ± 0.10 |

build: b1b770d (1)
