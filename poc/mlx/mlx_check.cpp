// MLX on its Metal backend: the same program natively on macOS and in the Linux guest (MLX built
// against this repo's metal-cpp runtime, poc/mlx/build-guest.sh). The two outputs must be identical.
// It touches kernels MLX compiles at run time (elementwise, reductions, softmax, matmul, sort) and
// kernels from its precompiled mlx.metallib (layer norm, RMS norm, RoPE, attention, random).
#include <cstdint>
#include <cstdio>

#include "mlx/mlx.h"

namespace mx = mlx::core;

static uint64_t fnv(const void* p, size_t n) {
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t*)p)[i]) * 1099511628211ull;
    return h;
}

static void show(const char* name, mx::array a) {
    a = mx::astype(a, mx::float32);
    mx::eval(a);  // MLX is lazy: this runs the computation (not code evaluation)
    const float* d = a.data<float>();
    double       sum = 0;
    for (size_t i = 0; i < a.size(); i++) sum += d[i];
    printf("%-22s [", name);
    for (size_t i = 0; i < a.ndim(); i++) printf("%s%d", i ? "," : "", a.shape(i));
    printf("] first %.6f last %.6f sum %.4f hash %016llx\n", d[0], d[a.size() - 1], sum,
           (unsigned long long)fnv(d, a.size() * sizeof(float)));
}

int main() {
    mx::set_default_device(mx::Device::gpu);
    auto x = mx::reshape(mx::astype(mx::arange(0, 4096), mx::float32), {64, 64}) * mx::array(0.001f);
    auto w = mx::astype(mx::arange(0, 64), mx::float32) * mx::array(0.01f) + mx::array(0.5f);
    auto b = mx::astype(mx::arange(0, 64), mx::float32) * mx::array(-0.002f);

    show("x", x);
    show("exp(sin(x))", mx::exp(mx::sin(x)));
    show("sum over rows", mx::sum(x, 1));
    show("max", mx::max(x));
    show("softmax", mx::softmax(x, std::vector<int>{-1}));
    show("matmul 64", mx::matmul(x, mx::transpose(x)));
    auto big = mx::reshape(mx::astype(mx::arange(0, 512 * 512), mx::float32), {512, 512}) * mx::array(1e-6f);
    show("matmul 512", mx::matmul(big, mx::transpose(big)));
    show("matmul fp16", mx::matmul(mx::astype(x, mx::float16), mx::astype(mx::transpose(x), mx::float16)));
    show("sort", mx::sort(mx::sin(x * mx::array(37.0f)), 1));
    show("layer_norm", mx::fast::layer_norm(x, w, b, 1e-5f));
    show("rms_norm", mx::fast::rms_norm(x, w, 1e-5f));
    auto t = mx::reshape(x, {1, 1, 64, 64});
    show("rope", mx::fast::rope(t, 64, false, 10000.0f, 1.0f, 0));
    auto q = mx::reshape(mx::astype(mx::arange(0, 4 * 32 * 64), mx::float32) * mx::array(1e-4f), {1, 4, 32, 64});
    show("attention", mx::fast::scaled_dot_product_attention(q, q, q, 0.125f));
    show("random normal", mx::random::normal({32, 32}, mx::float32, mx::random::key(42)));
    return 0;
}
