// tests/bench.cpp's workloads through mtlv, the hand-written subset llama.cpp runs on, for the
// guest-side comparison. mtlv has no generic synchronous call, so "sync call" uses a library's
// function names (one host round trip).
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

#include "../../mtlv/mtlv.h"
#include "bench_kernels.h"

using namespace mtlv;
using Clock = std::chrono::steady_clock;

static double us_since(Clock::time_point t0) { return std::chrono::duration<double, std::micro>(Clock::now() - t0).count(); }

static int scale(int n) {
    const char* s = getenv("BENCH_SCALE");
    double      f = s ? atof(s) : 1.0;
    int         v = (int)(n * f);
    return v > 0 ? v : 1;
}

// BENCH_ONLY=token runs one section (sync, empty, one, rate, token, bandwidth).
static bool run(const char* name) {
    const char* only = getenv("BENCH_ONLY");
    return !only || !strcmp(only, name);
}

int main() {
    Device* dev = Device::createSystemDefault();
    if (!dev) {
        printf("no device\n");
        return 1;
    }
    std::string    err;
    CompileOptions opts;
    Library*       lib = dev->newLibraryWithSource(kBenchSource, strlen(kBenchSource), opts, &err);
    if (!lib) {
        printf("library failed: %s\n", err.c_str());
        return 1;
    }
    ComputePipelineState* pTiny = dev->newComputePipelineStateWithFunction(lib->newFunctionWithName("tiny"), &err);
    ComputePipelineState* pCopy = dev->newComputePipelineStateWithFunction(lib->newFunctionWithName("copy4"), &err);
    CommandQueue*         q = dev->newCommandQueue();
    Buffer*               small = dev->newBuffer(kSmallFloats * sizeof(float), true);
    memset(small->contents(), 0, kSmallFloats * sizeof(float));
    const uint32_t n32 = kSmallFloats;
    printf("backend: mtlv\n");

    for (auto t0 = Clock::now(); us_since(t0) < 500000;) {  // warm-up, as in bench.cpp
        CommandBuffer*         cb = q->commandBuffer();
        ComputeCommandEncoder* enc = cb->computeCommandEncoder();
        enc->setComputePipelineState(pTiny);
        for (int k = 0; k < 100; k++) {
            enc->setBuffer(small, 0, 0);
            enc->setBytes(&n32, sizeof n32, 1);
            enc->dispatchThreadgroups({16, 1, 1}, {256, 1, 1});
        }
        enc->endEncoding();
        enc->release();
        cb->commit();
        cb->waitUntilCompleted();
        cb->release();
    }
    memset(small->contents(), 0, kSmallFloats * sizeof(float));

    if (run("sync")) {
        const int N = scale(2000);
        size_t    sum = 0;
        auto      t0 = Clock::now();
        for (int i = 0; i < N; i++) sum += lib->functionNames().size();
        printf("sync call: %.2f us (%d calls, check %zu)\n", us_since(t0) / N, N, sum / N);
    }
    if (run("empty")) {
        const int N = scale(1000);
        auto      t0 = Clock::now();
        for (int i = 0; i < N; i++) {
            CommandBuffer* cb = q->commandBuffer();
            cb->commit();
            cb->waitUntilCompleted();
            cb->release();
        }
        printf("empty cb: %.1f us\n", us_since(t0) / N);
    }
    if (run("one")) {
        const int N = scale(1000);
        auto      t0 = Clock::now();
        for (int i = 0; i < N; i++) {
            CommandBuffer*         cb = q->commandBuffer();
            ComputeCommandEncoder* enc = cb->computeCommandEncoder();
            enc->setComputePipelineState(pTiny);
            enc->setBuffer(small, 0, 0);
            enc->setBytes(&n32, sizeof n32, 1);
            enc->dispatchThreadgroups({kSmallFloats / 256, 1, 1}, {256, 1, 1});
            enc->endEncoding();
            enc->release();
            cb->commit();
            cb->waitUntilCompleted();
            cb->release();
        }
        printf("one dispatch: %.1f us\n", us_since(t0) / N);
    }
    if (run("rate")) {
        const int              N = scale(20000);
        auto                   t0 = Clock::now();
        CommandBuffer*         cb = q->commandBuffer();
        ComputeCommandEncoder* enc = cb->computeCommandEncoder();
        enc->setComputePipelineState(pTiny);
        for (int i = 0; i < N; i++) {
            enc->setBuffer(small, 0, 0);
            enc->setBytes(&n32, sizeof n32, 1);
            enc->dispatchThreadgroups({1, 1, 1}, {32, 1, 1});
        }
        enc->endEncoding();
        double encode = us_since(t0);
        enc->release();
        cb->commit();
        cb->waitUntilCompleted();
        double total = us_since(t0);
        printf("dispatch rate: encode %.2f us/dispatch, total %.0f dispatches/s (status %d)\n", encode / N, N / (total / 1e6),
               (int)cb->status());
        cb->release();
    }
    if (run("token")) {
        const int     N = scale(300), K = 100;
        auto          t0 = Clock::now();
        unsigned long bad = 0;
        for (int i = 0; i < N; i++) {
            CommandBuffer*         cb = q->commandBuffer();
            ComputeCommandEncoder* enc = cb->computeCommandEncoder();
            for (int k = 0; k < K; k++) {
                enc->setComputePipelineState(pTiny);
                enc->setBuffer(small, 0, 0);
                enc->setBytes(&n32, sizeof n32, 1);
                enc->dispatchThreadgroups({16, 1, 1}, {256, 1, 1});
            }
            enc->endEncoding();
            enc->release();
            cb->commit();
            cb->waitUntilCompleted();
            if (cb->status() != CommandBufferStatusCompleted) bad++;
            cb->release();
        }
        printf("token loop: %.1f us per command buffer of %d dispatches (%lu failed)\n", us_since(t0) / N, K, bad);
    }
    if (run("bandwidth")) {
        const size_t bytes = kBandwidthBytes;
        Buffer*      src = dev->newBuffer(bytes, false);
        Buffer*      dst = dev->newBuffer(bytes, false);
        const int    N = scale(20);
        double       best = 1e30;
        for (int i = 0; i < N; i++) {
            auto                   t0 = Clock::now();
            CommandBuffer*         cb = q->commandBuffer();
            ComputeCommandEncoder* enc = cb->computeCommandEncoder();
            enc->setComputePipelineState(pCopy);
            enc->setBuffer(src, 0, 0);
            enc->setBuffer(dst, 0, 1);
            enc->dispatchThreadgroups({bytes / 16 / 256, 1, 1}, {256, 1, 1});
            enc->endEncoding();
            enc->release();
            cb->commit();
            cb->waitUntilCompleted();
            double us = us_since(t0);
            if (us < best) best = us;
            cb->release();
        }
        printf("bandwidth: %.1f GB/s (best of %d, read + write)\n", 2.0 * bytes / (best * 1e3), N);
        src->release();
        dst->release();
    }
    printf("check: small[0] = %.0f\n", ((const float*)small->contents())[0]);
    return 0;
}
