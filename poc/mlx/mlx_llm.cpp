// A real language model on MLX: greedy decoding with a Llama-architecture model (SmolLM2) from its
// safetensors, written against MLX's C++ API (mlx-lm, the usual way, is Python). The same source
// builds natively and in the guest; the generated tokens and the first step's logits must match.
// Timings go to stderr, as they are not expected to match.
//   mlx_llm <model dir> <steps> <prompt token id>...
#include "mlx/mlx.h"

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

namespace mx = mlx::core;
using Clock = std::chrono::steady_clock;

// A number from config.json (flat, as Hugging Face writes them).
static double config_number(const std::string& json, const char* key) {
    size_t p = json.find(std::string("\"") + key + "\"");
    if (p == std::string::npos) {
        fprintf(stderr, "config.json has no %s\n", key);
        exit(1);
    }
    p = json.find(':', p);
    return strtod(json.c_str() + p + 1, nullptr);
}

static uint64_t fnv(const void* p, size_t n) {
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t*)p)[i]) * 1099511628211ull;
    return h;
}

static double ms_since(Clock::time_point t0) { return std::chrono::duration<double, std::milli>(Clock::now() - t0).count(); }

int main(int argc, char** argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: mlx_llm <model dir> <steps> <prompt token id>...\n");
        return 2;
    }
    const std::string dir = argv[1];
    const int         steps = atoi(argv[2]);
    std::vector<int>  prompt;
    for (int i = 3; i < argc; i++) prompt.push_back(atoi(argv[i]));

    std::ifstream     cf(dir + "/config.json");
    std::stringstream ss;
    ss << cf.rdbuf();
    const std::string cfg = ss.str();
    const int         hidden = (int)config_number(cfg, "hidden_size");
    const int         layers = (int)config_number(cfg, "num_hidden_layers");
    const int         heads = (int)config_number(cfg, "num_attention_heads");
    const int         kv_heads = (int)config_number(cfg, "num_key_value_heads");
    const float       eps = (float)config_number(cfg, "rms_norm_eps");
    const float       theta = (float)config_number(cfg, "rope_theta");
    const int         hd = hidden / heads;
    const float       scale = 1.0f / std::sqrt((float)hd);

    auto t0 = Clock::now();
    auto weights = mx::load_safetensors(dir + "/model.safetensors").first;
    std::vector<mx::array> all;
    for (auto& [name, w] : weights) all.push_back(w);
    mx::eval(all);  // MLX is lazy: this computes the arrays (loads the weights), it runs no code
    fprintf(stderr, "loaded %zu tensors in %.0f ms\n", weights.size(), ms_since(t0));
    auto W = [&](const std::string& name) -> const mx::array& { return weights.at(name); };
    // Projections are stored [out, in]: x @ W.T.
    auto linear = [&](const mx::array& x, const std::string& name) { return mx::matmul(x, mx::transpose(W(name))); };

    std::vector<mx::array> k_cache, v_cache;
    // Logits for the last of `tokens`, which follow `offset` tokens already in the cache.
    auto forward = [&](const std::vector<int>& tokens, int offset) {
        const int L = (int)tokens.size();
        mx::array ids(tokens.begin(), {1, L}, mx::int32);
        mx::array x = mx::take(W("model.embed_tokens.weight"), ids, 0);  // [1, L, hidden]
        for (int i = 0; i < layers; i++) {
            const std::string p = "model.layers." + std::to_string(i) + ".";
            mx::array h = mx::fast::rms_norm(x, W(p + "input_layernorm.weight"), eps);
            mx::array q = mx::transpose(mx::reshape(linear(h, p + "self_attn.q_proj.weight"), {1, L, heads, hd}), {0, 2, 1, 3});
            mx::array k = mx::transpose(mx::reshape(linear(h, p + "self_attn.k_proj.weight"), {1, L, kv_heads, hd}), {0, 2, 1, 3});
            mx::array v = mx::transpose(mx::reshape(linear(h, p + "self_attn.v_proj.weight"), {1, L, kv_heads, hd}), {0, 2, 1, 3});
            q = mx::fast::rope(q, hd, false, theta, 1.0f, offset);
            k = mx::fast::rope(k, hd, false, theta, 1.0f, offset);
            if (offset > 0) {
                k = mx::concatenate({k_cache[i], k}, 2);
                v = mx::concatenate({v_cache[i], v}, 2);
                k_cache[i] = k;
                v_cache[i] = v;
            } else {
                k_cache.push_back(k);
                v_cache.push_back(v);
            }
            mx::array a = mx::fast::scaled_dot_product_attention(q, k, v, scale, -1, L > 1 ? "causal" : "");
            a = mx::reshape(mx::transpose(a, {0, 2, 1, 3}), {1, L, hidden});
            x = x + linear(a, p + "self_attn.o_proj.weight");
            h = mx::fast::rms_norm(x, W(p + "post_attention_layernorm.weight"), eps);
            mx::array g = linear(h, p + "mlp.gate_proj.weight");
            mx::array u = linear(h, p + "mlp.up_proj.weight");
            x = x + linear(g * mx::sigmoid(g) * u, p + "mlp.down_proj.weight");
        }
        x = mx::fast::rms_norm(x, W("model.norm.weight"), eps);
        x = mx::slice(x, {0, L - 1, 0}, {1, L, hidden});
        return mx::matmul(x, mx::transpose(W("model.embed_tokens.weight")));  // tied: [1, 1, vocab]
    };

    t0 = Clock::now();
    mx::array logits = forward(prompt, 0);
    mx::array first = mx::astype(logits, mx::float32);
    mx::eval(first);
    const double prefill_ms = ms_since(t0);
    printf("first step logits: %zu values, hash %016llx\n", (size_t)first.size(),
           (unsigned long long)fnv(first.data<float>(), first.size() * 4));
    std::vector<int> out;
    int              next = mx::argmax(mx::reshape(logits, {-1})).item<int>();
    out.push_back(next);
    double decode_ms = 0;
    for (int s = 1; s < steps; s++) {
        auto t1 = Clock::now();
        logits = forward({next}, (int)prompt.size() + s - 1);
        next = mx::argmax(mx::reshape(logits, {-1})).item<int>();
        if (s > 1) decode_ms += ms_since(t1);  // the first decode step compiles its kernels
        out.push_back(next);
    }
    printf("greedy tokens:");
    for (int t : out) printf(" %d", t);
    printf("\n");
    fprintf(stderr, "prompt %zu tokens in %.1f ms; decode %.2f ms per token (%.1f tokens/s) over %d steps\n", prompt.size(),
            prefill_ms, decode_ms / (steps - 2), 1000.0 * (steps - 2) / decode_ms, steps - 2);
    return 0;
}
