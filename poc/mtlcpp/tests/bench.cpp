// metal-cpp performance program: the same source runs natively on macOS and in the Linux guest.
// tests/bench_mtlv.cpp runs the same workloads through mtlv for the three-way comparison.
//
//   sync call        a method that returns a value that can change (one host round trip in the guest)
//   empty cb         commandBuffer, commit, waitUntilCompleted
//   one dispatch     a command buffer with one encoder and one small dispatch, waited on
//   dispatch rate    20,000 small dispatches in one encoder (CPU encode time, then total)
//   token loop       100 dispatches per command buffer, waited on, status checked: the shape of
//                    one llama.cpp decode step
//   bandwidth        a 256 MiB copy kernel
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "bench_kernels.h"

using Clock = std::chrono::steady_clock;

static double us_since(Clock::time_point t0) { return std::chrono::duration<double, std::micro>(Clock::now() - t0).count(); }

static NS::String* str(const char* s) { return NS::String::string(s, NS::UTF8StringEncoding); }

static int scale(int n) {
    const char* s = getenv("BENCH_SCALE");  // BENCH_SCALE=0.1 for a quick run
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
    NS::AutoreleasePool* top = NS::AutoreleasePool::alloc()->init();
    MTL::Device*         dev = MTL::CreateSystemDefaultDevice();
    if (!dev) {
        printf("no device\n");
        return 1;
    }
    NS::Error*    err = nullptr;
    MTL::Library* lib = dev->newLibrary(str(kBenchSource), nullptr, &err);
    if (!lib) {
        printf("library failed\n");
        return 1;
    }
    MTL::Function*             fTiny = lib->newFunction(str("tiny"));
    MTL::Function*             fCopy = lib->newFunction(str("copy4"));
    MTL::ComputePipelineState* pTiny = dev->newComputePipelineState(fTiny, &err);
    MTL::ComputePipelineState* pCopy = dev->newComputePipelineState(fCopy, &err);
    MTL::CommandQueue*         q = dev->newCommandQueue();
    MTL::Buffer*               small = dev->newBuffer(kSmallFloats * sizeof(float), MTL::ResourceStorageModeShared);
    memset(small->contents(), 0, kSmallFloats * sizeof(float));
    const uint32_t n32 = kSmallFloats;
    printf("backend: metal-cpp\n");

    // Warm-up, untimed: about half a second of work so the GPU and CPU clocks are up before any
    // section, whichever sections run.
    for (auto t0 = Clock::now(); us_since(t0) < 500000;) {
        NS::AutoreleasePool*        p = NS::AutoreleasePool::alloc()->init();
        MTL::CommandBuffer*         cb = q->commandBuffer();
        MTL::ComputeCommandEncoder* enc = cb->computeCommandEncoder();
        enc->setComputePipelineState(pTiny);
        for (int k = 0; k < 100; k++) {
            enc->setBuffer(small, 0, 0);
            enc->setBytes(&n32, sizeof n32, 1);
            enc->dispatchThreadgroups(MTL::Size(16, 1, 1), MTL::Size(256, 1, 1));
        }
        enc->endEncoding();
        cb->commit();
        cb->waitUntilCompleted();
        p->release();
    }
    memset(small->contents(), 0, kSmallFloats * sizeof(float));

    if (run("sync")) {  // sync call
        const int N = scale(2000);
        uint64_t  sum = 0;
        auto      t0 = Clock::now();
        // currentAllocatedSize changes as memory is allocated, so the guest cannot keep its answer
        // (a fixed one such as maxThreadgroupMemoryLength is now answered in the guest after the first).
        for (int i = 0; i < N; i++) sum += dev->currentAllocatedSize() > 0;
        printf("sync call: %.2f us (%d calls, check %llu)\n", us_since(t0) / N, N, (unsigned long long)(sum / N));
    }
    if (run("empty")) {  // empty command buffer
        const int N = scale(1000);
        auto      t0 = Clock::now();
        for (int i = 0; i < N; i++) {
            NS::AutoreleasePool* p = NS::AutoreleasePool::alloc()->init();
            MTL::CommandBuffer*  cb = q->commandBuffer();
            cb->commit();
            cb->waitUntilCompleted();
            p->release();
        }
        printf("empty cb: %.1f us\n", us_since(t0) / N);
    }
    if (run("one")) {  // one dispatch per command buffer
        const int N = scale(1000);
        auto      t0 = Clock::now();
        for (int i = 0; i < N; i++) {
            NS::AutoreleasePool*        p = NS::AutoreleasePool::alloc()->init();
            MTL::CommandBuffer*         cb = q->commandBuffer();
            MTL::ComputeCommandEncoder* enc = cb->computeCommandEncoder();
            enc->setComputePipelineState(pTiny);
            enc->setBuffer(small, 0, 0);
            enc->setBytes(&n32, sizeof n32, 1);
            enc->dispatchThreadgroups(MTL::Size(kSmallFloats / 256, 1, 1), MTL::Size(256, 1, 1));
            enc->endEncoding();
            cb->commit();
            cb->waitUntilCompleted();
            p->release();
        }
        printf("one dispatch: %.1f us\n", us_since(t0) / N);
    }
    if (run("rate")) {  // dispatch rate
        const int            N = scale(20000);
        NS::AutoreleasePool* p = NS::AutoreleasePool::alloc()->init();
        auto                 t0 = Clock::now();
        MTL::CommandBuffer*  cb = q->commandBuffer();
        MTL::ComputeCommandEncoder* enc = cb->computeCommandEncoder();
        enc->setComputePipelineState(pTiny);
        for (int i = 0; i < N; i++) {
            enc->setBuffer(small, 0, 0);
            enc->setBytes(&n32, sizeof n32, 1);
            enc->dispatchThreadgroups(MTL::Size(1, 1, 1), MTL::Size(32, 1, 1));
        }
        enc->endEncoding();
        double encode = us_since(t0);
        cb->commit();
        cb->waitUntilCompleted();
        double total = us_since(t0);
        printf("dispatch rate: encode %.2f us/dispatch, total %.0f dispatches/s (status %lu)\n", encode / N, N / (total / 1e6),
               (unsigned long)cb->status());
        p->release();
    }
    if (run("token")) {  // token loop
        const int N = scale(300), K = 100;
        auto      t0 = Clock::now();
        unsigned long bad = 0;
        for (int i = 0; i < N; i++) {
            NS::AutoreleasePool*        p = NS::AutoreleasePool::alloc()->init();
            MTL::CommandBuffer*         cb = q->commandBuffer();
            MTL::ComputeCommandEncoder* enc = cb->computeCommandEncoder();
            for (int k = 0; k < K; k++) {
                enc->setComputePipelineState(pTiny);
                enc->setBuffer(small, 0, 0);
                enc->setBytes(&n32, sizeof n32, 1);
                enc->dispatchThreadgroups(MTL::Size(16, 1, 1), MTL::Size(256, 1, 1));
            }
            enc->endEncoding();
            cb->commit();
            cb->waitUntilCompleted();
            if (cb->status() != MTL::CommandBufferStatusCompleted) bad++;
            p->release();
        }
        printf("token loop: %.1f us per command buffer of %d dispatches (%lu failed)\n", us_since(t0) / N, K, bad);
    }
    if (run("bandwidth")) {  // bandwidth
        const NS::UInteger bytes = kBandwidthBytes;
        MTL::Buffer*       src = dev->newBuffer(bytes, MTL::ResourceStorageModePrivate);
        MTL::Buffer*       dst = dev->newBuffer(bytes, MTL::ResourceStorageModePrivate);
        const int          N = scale(20);
        double             best = 1e30;
        for (int i = 0; i < N; i++) {
            NS::AutoreleasePool*        p = NS::AutoreleasePool::alloc()->init();
            auto                        t0 = Clock::now();
            MTL::CommandBuffer*         cb = q->commandBuffer();
            MTL::ComputeCommandEncoder* enc = cb->computeCommandEncoder();
            enc->setComputePipelineState(pCopy);
            enc->setBuffer(src, 0, 0);
            enc->setBuffer(dst, 0, 1);
            enc->dispatchThreadgroups(MTL::Size(bytes / 16 / 256, 1, 1), MTL::Size(256, 1, 1));
            enc->endEncoding();
            cb->commit();
            cb->waitUntilCompleted();
            double us = us_since(t0);
            if (us < best) best = us;
            p->release();
        }
        printf("bandwidth: %.1f GB/s (best of %d, read + write)\n", 2.0 * bytes / (best * 1e3), N);
        src->release();
        dst->release();
    }
    const float* s = (const float*)small->contents();
    printf("check: small[0] = %.0f\n", s[0]);
    top->release();
    return 0;
}
