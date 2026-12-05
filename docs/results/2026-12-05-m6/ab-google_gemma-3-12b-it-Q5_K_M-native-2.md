| model                          |       size |     params | backend    | threads |  fa |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --: | --------------: | -------------------: |
| gemma3 12B Q5_K - Medium       |   7.86 GiB |    11.77 B | MTL,BLAS   |       2 |   1 |           pp512 |        553.76 ± 0.94 |
| gemma3 12B Q5_K - Medium       |   7.86 GiB |    11.77 B | MTL,BLAS   |       2 |   1 |           tg128 |         17.08 ± 0.20 |

build: e339c7d (1)
