// metal-cpp conformance program: the same source builds natively on macOS (Apple's runtime) and in
// the Linux guest (this repo's runtime), and the two outputs must be identical. Uses metal-cpp only.
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <cstdint>
#include <cstdio>
#include <cstring>

static const char* kSource = R"(
#include <metal_stdlib>
using namespace metal;

kernel void add_arrays(device const float* a [[buffer(0)]], device const float* b [[buffer(1)]],
                       device float* out [[buffer(2)]], uint i [[thread_position_in_grid]]) {
    out[i] = a[i] + b[i];
}

kernel void scale(device float* x [[buffer(0)]], constant float& k [[buffer(1)]],
                  uint i [[thread_position_in_grid]]) {
    x[i] *= k;
}

kernel void block_sum(device const float* in [[buffer(0)]], device float* out [[buffer(1)]],
                      threadgroup float* tmp [[threadgroup(0)]],
                      uint tid [[thread_index_in_threadgroup]], uint gid [[threadgroup_position_in_grid]],
                      uint n [[threads_per_threadgroup]]) {
    tmp[tid] = in[gid * n + tid];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint s = n / 2; s > 0; s >>= 1) {
        if (tid < s) tmp[tid] += tmp[tid + s];
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (tid == 0) out[gid] = tmp[0];
}
)";

static uint64_t fnv(const void* p, size_t n) {
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t*)p)[i]) * 1099511628211ull;
    return h;
}

static NS::String* str(const char* s) { return NS::String::string(s, NS::UTF8StringEncoding); }

int main() {
    NS::AutoreleasePool* pool = NS::AutoreleasePool::alloc()->init();

    MTL::Device* dev = MTL::CreateSystemDefaultDevice();
    if (!dev) {
        printf("no device\n");
        return 1;
    }
    printf("device: %s\n", dev->name()->utf8String());
    printf("unified memory: %d\n", dev->hasUnifiedMemory());
    MTL::Size mt = dev->maxThreadsPerThreadgroup();
    printf("max threads per threadgroup: %lu x %lu x %lu\n", (unsigned long)mt.width, (unsigned long)mt.height, (unsigned long)mt.depth);
    printf("max threadgroup memory: %lu\n", (unsigned long)dev->maxThreadgroupMemoryLength());
    printf("max buffer length: %lu\n", (unsigned long)dev->maxBufferLength());
    printf("recommended working set: %llu\n", (unsigned long long)dev->recommendedMaxWorkingSetSize());
    for (int f = 1007; f <= 1011; f++) printf("supports Apple%d: %d\n", f - 1000, dev->supportsFamily((MTL::GPUFamily)f));
    printf("supports Metal3: %d\n", dev->supportsFamily(MTL::GPUFamilyMetal3));

    NS::Error*    err = nullptr;
    MTL::Library* lib = dev->newLibrary(str(kSource), nullptr, &err);
    if (!lib) {
        printf("library failed: %s\n", err ? err->localizedDescription()->utf8String() : "?");
        return 1;
    }
    NS::Array* names = lib->functionNames();
    printf("library functions: %lu\n", (unsigned long)names->count());

    MTL::Function* fAdd = lib->newFunction(str("add_arrays"));
    MTL::Function* fScale = lib->newFunction(str("scale"));
    MTL::Function* fSum = lib->newFunction(str("block_sum"));
    printf("function: %s type %lu\n", fAdd->name()->utf8String(), (unsigned long)fAdd->functionType());
    printf("missing function is null: %d\n", lib->newFunction(str("no_such_kernel")) == nullptr);

    MTL::ComputePipelineState* pAdd = dev->newComputePipelineState(fAdd, &err);
    MTL::ComputePipelineState* pScale = dev->newComputePipelineState(fScale, &err);
    MTL::ComputePipelineState* pSum = dev->newComputePipelineState(fSum, &err);
    if (!pAdd || !pScale || !pSum) {
        printf("pipeline failed\n");
        return 1;
    }
    printf("pipeline: max threads %lu, execution width %lu, static tg memory %lu\n",
           (unsigned long)pAdd->maxTotalThreadsPerThreadgroup(), (unsigned long)pAdd->threadExecutionWidth(),
           (unsigned long)pAdd->staticThreadgroupMemoryLength());

    const NS::UInteger n = 1 << 20, tg = 256;
    MTL::Buffer*       a = dev->newBuffer(n * sizeof(float), MTL::ResourceStorageModeShared);
    MTL::Buffer*       b = dev->newBuffer(n * sizeof(float), MTL::ResourceStorageModeShared);
    MTL::Buffer*       out = dev->newBuffer(n * sizeof(float), MTL::ResourceStorageModeShared);
    MTL::Buffer*       sums = dev->newBuffer(n / tg * sizeof(float), MTL::ResourceStorageModeShared);
    MTL::Buffer*       fill = dev->newBuffer(4096, MTL::ResourceStorageModeShared);
    MTL::Buffer*       copy = dev->newBuffer(4096, MTL::ResourceStorageModeShared);
    float*             pa = (float*)a->contents();
    float*             pb = (float*)b->contents();
    for (NS::UInteger i = 0; i < n; i++) {
        pa[i] = (float)(i % 1000) * 0.25f;
        pb[i] = (float)((i * 7) % 333) - 100.0f;
    }
    printf("buffer length: %lu\n", (unsigned long)a->length());

    MTL::CommandQueue*  q = dev->newCommandQueue();
    MTL::CommandBuffer* cb = q->commandBuffer();

    MTL::ComputeCommandEncoder* enc = cb->computeCommandEncoder();
    enc->setComputePipelineState(pAdd);
    enc->setBuffer(a, 0, 0);
    enc->setBuffer(b, 0, 1);
    enc->setBuffer(out, 0, 2);
    enc->dispatchThreads(MTL::Size(n, 1, 1), MTL::Size(tg, 1, 1));
    enc->memoryBarrier(MTL::BarrierScopeBuffers);
    const float k = 0.5f;
    enc->setComputePipelineState(pScale);
    enc->setBuffer(out, 0, 0);
    enc->setBytes(&k, sizeof k, 1);
    enc->dispatchThreads(MTL::Size(n, 1, 1), MTL::Size(tg, 1, 1));
    enc->memoryBarrier(MTL::BarrierScopeBuffers);
    enc->setComputePipelineState(pSum);
    enc->setBuffer(out, 0, 0);
    enc->setBuffer(sums, 0, 1);
    enc->setThreadgroupMemoryLength(tg * sizeof(float), 0);
    enc->dispatchThreadgroups(MTL::Size(n / tg, 1, 1), MTL::Size(tg, 1, 1));
    enc->endEncoding();

    MTL::BlitCommandEncoder* blit = cb->blitCommandEncoder();
    blit->fillBuffer(fill, NS::Range(0, 4096), 0x5A);
    blit->copyFromBuffer(fill, 0, copy, 0, 2048);
    blit->endEncoding();

    cb->commit();
    cb->waitUntilCompleted();
    printf("command buffer status: %lu, error: %s\n", (unsigned long)cb->status(), cb->error() ? "yes" : "none");

    const float* po = (const float*)out->contents();
    const float* ps = (const float*)sums->contents();
    double       total = 0;
    for (NS::UInteger i = 0; i < n / tg; i++) total += ps[i];
    printf("out[0..3]: %.3f %.3f %.3f %.3f\n", po[0], po[1], po[2], po[n - 1]);
    printf("out hash: %016llx\n", (unsigned long long)fnv(po, n * sizeof(float)));
    printf("block sums hash: %016llx total %.3f\n", (unsigned long long)fnv(ps, n / tg * sizeof(float)), total);
    const uint8_t* pc = (const uint8_t*)copy->contents();
    printf("blit copy: first %02x, last copied %02x, untouched %02x\n", pc[0], pc[2047], pc[2048]);

    // Error paths
    NS::Error*    bad = nullptr;
    MTL::Library* badLib = dev->newLibrary(str("kernel void broken( {"), nullptr, &bad);
    printf("bad source: library %s, error %s, code %ld, domain %s\n", badLib ? "made" : "null", bad ? "set" : "none",
           bad ? (long)bad->code() : 0L, bad ? bad->domain()->utf8String() : "-");

    pool->release();
    return 0;
}
