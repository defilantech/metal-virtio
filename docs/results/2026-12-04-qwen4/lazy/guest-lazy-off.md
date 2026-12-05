| model                          |       size |     params | backend    | ngl |         lm | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | --: | ---------: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 | mmap+mlock | off        |           pp512 |      2158.83 ± 16.43 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 | mmap+mlock | off        |           tg128 |         83.74 ± 0.37 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |       mmap | off        |           pp512 |       2152.80 ± 0.63 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |       mmap | off        |           tg128 |         84.52 ± 0.17 |

build: unknown (0)
