ggml_metal_device_init: testing tensor API for f16 support
ggml_metal_library_compile_pipeline: compiling pipeline: base = 'dummy_kernel', name = 'dummy_kernel'
ggml_metal_library_compile_pipeline: loaded dummy_kernel                               0xaaaaf3e5d610 | th_max = 1024 | th_width =   32
ggml_metal_device_init: testing tensor API for bfloat support
ggml_metal_library_compile_pipeline: compiling pipeline: base = 'dummy_kernel', name = 'dummy_kernel'
ggml_metal_library_compile_pipeline: loaded dummy_kernel                               0xaaaaf3e5d610 | th_max = 1024 | th_width =   32
ggml_metal_library_init: using embedded metal library
ggml_metal_library_compile_all: compiled 'fa_aux' library in 0.002 sec
ggml_metal_library_compile_all: compiled 'fa_f16' library in 0.006 sec
ggml_metal_library_compile_all: compiled 'fa_f32' library in 0.003 sec
ggml_metal_library_compile_all: compiled 'fa_q4_0' library in 0.003 sec
ggml_metal_library_compile_all: compiled 'fa_q4_1' library in 0.002 sec
ggml_metal_library_compile_all: compiled 'fa_q5_0' library in 0.002 sec
ggml_metal_library_compile_all: compiled 'fa_q5_1' library in 0.002 sec
ggml_metal_library_compile_all: compiled 'fa_q8_0' library in 0.001 sec
ggml_metal_library_compile_all: compiled 'fa_tensor' library in 0.001 sec
ggml_metal_library_compile_all: compiled 'fa_vec_f16' library in 0.007 sec
ggml_metal_library_compile_all: compiled 'fa_vec_f32' library in 0.001 sec
ggml_metal_library_compile_all: compiled 'fa_vec_q4_0' library in 0.004 sec
ggml_metal_library_compile_all: compiled 'fa_vec_q4_1' library in 0.005 sec
ggml_metal_library_compile_all: compiled 'fa_vec_q5_0' library in 0.004 sec
ggml_metal_library_compile_all: compiled 'fa_vec_q5_1' library in 0.004 sec
ggml_metal_library_compile_all: compiled 'fa_vec_q8_0' library in 0.004 sec
ggml_metal_library_compile_all: compiled 'mul_mv' library in 0.004 sec
ggml_metal_library_compile_all: compiled 'mul_mv_mma' library in 0.005 sec
ggml_metal_library_compile_all: compiled 'mul_mm' library in 0.006 sec
ggml_metal_library_compile_all: compiled 'mul_mm_tensor' library in 0.006 sec
ggml_metal_library_compile_all: compiled 'quantize' library in 0.002 sec
ggml_metal_library_compile_all: compiled 'softmax' library in 0.001 sec
ggml_metal_library_compile_all: compiled 'norm' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'unary' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'binbcast' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'reduce' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'tri' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'ssm' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'wkv' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'gated_delta_net' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'solve_tri' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'rope' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'conv' library in 0.001 sec
ggml_metal_library_compile_all: compiled 'upscale' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'argsort' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'pool' library in 0.000 sec
ggml_metal_library_compile_all: compiled 'misc' library in 0.001 sec
ggml_metal_library_compile_all: loaded 37 libraries from embedded data in 0.081 sec (max single = 0.007 sec)
ggml_metal_device_init: GPU name:   MTL0 (Apple M5 Max)
ggml_metal_device_init: GPU family: MTLGPUFamilyApple10  (1010)
ggml_metal_device_init: GPU family: MTLGPUFamilyMetal4  (5002)
ggml_metal_device_init: simdgroup reduction   = true
ggml_metal_device_init: simdgroup matrix mul. = true
ggml_metal_device_init: has unified memory    = true
ggml_metal_device_init: has bfloat            = true
ggml_metal_device_init: has tensor            = true
ggml_metal_device_init: use residency sets    = false
ggml_metal_device_init: use shared buffers    = true
ggml_metal_device_init: recommendedMaxWorkingSetSize  = 115448.73 MB
| model                          |       size |     params | backend    | ngl |  fa | lazy_mode  |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | --: | --: | ---------- | --------------: | -------------------: |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |           pp512 |     1740.90 ± 667.13 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |           tg128 |         83.62 ± 1.06 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |  pp512 @ d32768 |      1659.33 ± 87.73 |
| qwen4exp 35B.A3B Q4_K - Medium |  33.74 GiB |    56.38 B | MTL        |  -1 |   1 | off        |  tg128 @ d32768 |         83.85 ± 0.24 |

build: unknown (0)
