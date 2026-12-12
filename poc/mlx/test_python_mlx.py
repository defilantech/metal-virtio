#!/usr/bin/env python3
"""Verify Python mlx on the Metal backend (runs identically on macOS and Linux guest).

Prints deterministic hashes for each op family so guest output can be diffed directly
against native macOS MLX, followed by a brief timing summary on stderr.
"""

import hashlib
import struct
import sys
import time

import mlx.core as mx
import mlx.nn as nn


def digest(arr: mx.array) -> str:
    arr = mx.contiguous(mx.astype(arr, mx.float32))
    mx.eval(arr)
    raw = memoryview(arr).cast("B").tobytes()
    return hashlib.sha256(raw).hexdigest()[:16]


def main() -> int:
    if not mx.metal.is_available():
        print("FAIL: mx.metal.is_available() is False", file=sys.stderr)
        return 1

    dev = mx.default_device()
    if dev.type != mx.DeviceType.gpu:
        print(f"FAIL: default device is {dev}, expected gpu", file=sys.stderr)
        return 1

    info = mx.device_info()
    print(f"metal_available={mx.metal.is_available()}")
    print(f"default_device={dev}")
    print(f"architecture={info.get('architecture', 'unknown')}", file=sys.stderr)
    print(f"device_name={info.get('device_name', 'unknown')}", file=sys.stderr)

    # 1. Dense matmul + elementwise (JIT + STEEL GEMM)
    mx.random.seed(42)
    a = mx.random.normal((256, 512), dtype=mx.float32)
    b = mx.random.normal((512, 256), dtype=mx.float32)
    c = mx.softmax(a @ b, axis=-1)
    print(f"matmul_softmax={digest(c)}")

    # 2. Quantized matmul (4-bit group=64, core LLM path)
    w = mx.random.normal((256, 512), dtype=mx.float16)
    x = mx.random.normal((4, 512), dtype=mx.float16)
    wq, scales, biases = mx.quantize(w, group_size=64, bits=4)
    qout = mx.quantized_matmul(x, wq, scales, biases, transpose=True, group_size=64, bits=4)
    print(f"qmm_4bit={digest(qout)}")

    # 3. Transformer fused ops: RMSNorm, RoPE, SDPA
    h = mx.random.normal((1, 8, 16, 64), dtype=mx.float16)
    rn_w = mx.ones((64,), dtype=mx.float16)
    h_norm = mx.fast.rms_norm(h, rn_w, 1e-5)
    q = mx.fast.rope(h_norm, 64, traditional=False, base=10000.0, scale=1.0, offset=0)
    k = mx.fast.rope(h_norm, 64, traditional=False, base=10000.0, scale=1.0, offset=0)
    attn = mx.fast.scaled_dot_product_attention(q, k, h_norm, scale=64 ** -0.5, mask="causal")
    print(f"transformer_fused={digest(attn)}")

    # 4. FFT
    sig = mx.sin(mx.linspace(0.0, 12.0, 256, dtype=mx.float32))
    spec = mx.abs(mx.fft.rfft(sig))
    print(f"rfft={digest(spec)}")

    # 5. mx.compile graph fusion
    @mx.compile
    def fused(u, v):
        return mx.sigmoid(u) * u + v

    u = mx.linspace(-3.0, 3.0, 1024, dtype=mx.float32)
    v = mx.linspace(1.0, -1.0, 1024, dtype=mx.float32)
    print(f"compiled_silu={digest(fused(u, v))}")

    # 6. Custom Metal kernel compiled via host Metal compiler
    kernel = mx.fast.metal_kernel(
        name="scale_add_one",
        input_names=["inp"],
        output_names=["out"],
        source="""
            uint i = thread_position_in_grid.x;
            out[i] = inp[i] * 2.0f + 1.0f;
        """,
    )
    kin = mx.arange(16, dtype=mx.float32)
    (kout,) = kernel(
        inputs=[kin],
        template=[],
        grid=(16, 1, 1),
        threadgroup=(16, 1, 1),
        output_shapes=[(16,)],
        output_dtypes=[mx.float32],
    )
    mx.eval(kout)
    vals = kout.tolist()
    expected = [float(i * 2 + 1) for i in range(16)]
    assert vals == expected, f"custom metal_kernel mismatch: {vals} != {expected}"
    print(f"custom_metal_kernel={digest(kout)}")

    # 7. mlx.nn layer + autograd value_and_grad
    layer = nn.Linear(64, 32)
    mx.eval(layer.parameters())
    inp = mx.ones((4, 64), dtype=mx.float32) * 0.25

    def loss_fn(model, x_in):
        return mx.mean(model(x_in) ** 2)

    loss, grads = nn.value_and_grad(layer, loss_fn)(layer, inp)
    mx.eval(loss, grads)
    print(f"nn_grad_norm={digest(grads['weight'])}")

    # 8. Small decode-like matmul timing after JIT warmup (not part of stdout hash comparison)
    y = mx.random.normal((1, 2048), dtype=mx.float16)
    wm = mx.random.normal((2048, 2048), dtype=mx.float16)
    mx.eval(y, wm)
    for _ in range(3):
        y = y @ wm
        y = y / (mx.linalg.norm(y) + 1e-6)
    mx.eval(y)
    t0 = time.perf_counter()
    for _ in range(20):
        y = y @ wm
        y = y / (mx.linalg.norm(y) + 1e-6)
    mx.eval(y)
    dt_ms = (time.perf_counter() - t0) * 1e3
    print(f"bench_20x_2048_gemv={dt_ms:.2f} ms", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
