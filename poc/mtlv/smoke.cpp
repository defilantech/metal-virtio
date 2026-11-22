// Smoke test for the mtlv guest library against the host device (POC protocol v2).
#include "mtlv.h"

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>

using namespace mtlv;

#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

static const char * kSrc = R"(
#include <metal_stdlib>
using namespace metal;
constant int  SCALE [[function_constant(0)]];
constant bool NEG   [[function_constant(1)]];
kernel void vadd(device const float *a [[buffer(0)]], device const float *b [[buffer(1)]],
                 device float *c [[buffer(2)]], constant uint &n [[buffer(3)]],
                 uint i [[thread_position_in_grid]]) {
    if (i < n) c[i] = a[i] + b[i];
}
kernel void scale(device float *a [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    float s = float(SCALE);
    a[i] = NEG ? -a[i] * s : a[i] * s;
}
kernel void add1(device uint *a [[buffer(0)]], uint i [[thread_position_in_grid]]) { a[i] += 1u; }
)";

int main() {
    auto t0 = std::chrono::steady_clock::now();
    Device * dev = Device::createSystemDefault();
    CHECK(dev, "no device");
    printf("device: %s unified=%d maxbuf=%llu wset=%llu tgmem=%llu apple9=%d metal3=%d metal4=%d\n",
           dev->name(), dev->hasUnifiedMemory(), (unsigned long long)dev->maxBufferLength(),
           (unsigned long long)dev->recommendedMaxWorkingSetSize(), (unsigned long long)dev->maxThreadgroupMemoryLength(),
           dev->supportsFamily(GPUFamilyApple9), dev->supportsFamily(GPUFamilyMetal3), dev->supportsFamily(GPUFamilyMetal4));

    std::string err;
    CompileOptions opts;
    opts.preprocessorMacros.push_back({"SMOKE", "1"});
    Library * lib = dev->newLibraryWithSource(kSrc, strlen(kSrc), opts, &err);
    CHECK(lib, "library: %s", err.c_str());
    auto names = lib->functionNames();
    printf("functions:");
    for (auto & n : names) printf(" %s", n.c_str());
    printf("\n");

    Function * fvadd = lib->newFunctionWithName("vadd");
    ComputePipelineState * pvadd = dev->newComputePipelineStateWithFunction(fvadd, &err);
    CHECK(pvadd, "pipeline vadd: %s", err.c_str());
    FunctionConstantValues * cv = FunctionConstantValues::create();
    int32_t s3 = 3; bool neg = true;
    cv->setConstantValue(&s3, DataTypeInt, 0);
    cv->setConstantValue(&neg, DataTypeBool, 1);
    Function * fscale = lib->newFunctionWithName("scale", cv, &err);
    ComputePipelineState * pscale = dev->newComputePipelineStateWithFunction(fscale, &err);
    CHECK(pscale, "pipeline scale: %s", err.c_str());
    Function * fadd1 = lib->newFunctionWithName("add1");
    ComputePipelineState * padd1 = dev->newComputePipelineStateWithFunction(fadd1, &err);
    CHECK(padd1, "pipeline add1: %s", err.c_str());
    printf("pipeline vadd: max_threads=%u width=%u\n", pvadd->maxTotalThreadsPerThreadgroup(), pvadd->threadExecutionWidth());

    // vadd + scale (function constants) in one command buffer, two encoders, setBytes
    const uint32_t n = 1u << 20;
    Buffer * a = dev->newBuffer(n * 4, true);
    Buffer * b = dev->newBuffer(n * 4, true);
    Buffer * c = dev->newBuffer(n * 4, true);
    CHECK(a && b && c, "buffers");
    float * fa = (float *)a->contents(); float * fb = (float *)b->contents(); float * fc = (float *)c->contents();
    for (uint32_t i = 0; i < n; i++) { fa[i] = (float)i; fb[i] = 2.0f; fc[i] = 0; }
    CommandQueue * q = dev->newCommandQueue();
    CommandBuffer * cb = q->commandBuffer();
    ComputeCommandEncoder * enc = cb->computeCommandEncoder(true);
    enc->setComputePipelineState(pvadd);
    enc->setBuffer(a, 0, 0); enc->setBuffer(b, 0, 1); enc->setBuffer(c, 0, 2);
    enc->setBytes(&n, 4, 3);
    enc->dispatchThreadgroups({n / 256, 1, 1}, {256, 1, 1});
    enc->memoryBarrierWithScopeBuffers();
    enc->setComputePipelineState(pscale);
    enc->setBuffer(c, 0, 0);
    enc->dispatchThreadgroups({n / 256, 1, 1}, {256, 1, 1});
    enc->endEncoding();
    enc->release();
    cb->commit();
    cb->waitUntilCompleted();
    CHECK(cb->status() == CommandBufferStatusCompleted, "cb status %d: %s", cb->status(), cb->errorMessage() ? cb->errorMessage() : "");
    for (uint32_t i = 0; i < n; i++) CHECK(fc[i] == -3.0f * ((float)i + 2.0f), "vadd/scale mismatch at %u: %f", i, fc[i]);
    cb->release();
    printf("vadd+scale (constants, setBytes, barrier): PASS\n");

    // private (GPU-only) buffer round trip via blits
    Buffer * priv = dev->newBuffer(n * 4, false);
    CHECK(priv && priv->contents() == nullptr, "private buffer");
    cb = q->commandBuffer();
    BlitCommandEncoder * bl = cb->blitCommandEncoder();
    bl->copyFromBuffer(a, 0, priv, 0, n * 4);
    bl->fillBuffer(b, 0, n * 4, 0);
    bl->copyFromBuffer(priv, 0, b, 0, n * 4);
    bl->endEncoding();
    bl->release();
    cb->commit();
    cb->waitUntilCompleted();
    CHECK(cb->status() == CommandBufferStatusCompleted, "blit cb");
    CHECK(memcmp(a->contents(), b->contents(), n * 4) == 0, "blit round trip mismatch");
    cb->release();
    printf("private buffer blit round trip: PASS\n");

    // ordering: enqueue A then B, commit B first; B must run after A
    Buffer * u = dev->newBuffer(4096 * 4, true);
    memset(u->contents(), 0, 4096 * 4);
    const int N = 200;
    CommandBuffer * cbs[N];
    for (int i = 0; i < N; i++) { cbs[i] = q->commandBuffer(); cbs[i]->enqueue(); }
    for (int i = N - 1; i >= 0; i--) {
        ComputeCommandEncoder * e = cbs[i]->computeCommandEncoder();
        e->setComputePipelineState(padd1);
        e->setBuffer(u, 0, 0);
        e->dispatchThreadgroups({16, 1, 1}, {256, 1, 1});
        e->endEncoding();
        e->release();
        cbs[i]->commit();
    }
    cbs[N - 1]->waitUntilCompleted();
    for (int i = 0; i < N; i++) {
        CHECK(cbs[i]->status() == CommandBufferStatusCompleted, "cb %d status %d", i, cbs[i]->status());
        cbs[i]->release();
    }
    for (int i = 0; i < 4096; i++) CHECK(((uint32_t *)u->contents())[i] == (uint32_t)N, "ordering count %u", ((uint32_t *)u->contents())[i]);
    printf("%d async command buffers, reverse commit order: PASS\n", N);

    // events
    SharedEvent * ev = dev->newSharedEvent();
    CHECK(ev, "event");
    cb = q->commandBuffer();
    cb->encodeSignalEvent(ev, 7);
    cb->commit();
    CHECK(ev->waitUntilSignaledValue(7, 2000), "event not signalled");
    cb->release();
    printf("shared event signal/query: PASS (value %llu)\n", (unsigned long long)ev->signaledValue());

    // latency: empty command buffers
    auto l0 = std::chrono::steady_clock::now();
    for (int i = 0; i < 500; i++) { cb = q->commandBuffer(); cb->commit(); cb->waitUntilCompleted(); cb->release(); }
    double us = std::chrono::duration<double, std::micro>(std::chrono::steady_clock::now() - l0).count() / 500;
    printf("empty command buffer round trip: %.1f us avg\n", us);

    printf("all smoke tests passed in %.2f s\n",
           std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count());
    return 0;
}
