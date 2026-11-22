// What a forged GPU address reaches. Metal 4 binds memory by GPU address (argument tables), and
// any address can be written into an argument buffer, so a guest can name memory it was never
// given. This program checks whether that reaches another guest's memory.
//
//   forge hold <seconds>   fills a buffer with a pattern, keeps it resident, prints its GPU address
//   forge read <address>   binds that address and copies 1024 values from it
//   forge self             both in one process, on two queues (what two guests sharing one host
//                          process would be)
//
// Run `hold` and `read` as two processes: natively they are two Mac processes; in the guest, two
// guest contexts, so two executor processes on the host.
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <cinttypes>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unistd.h>

static const char* kSource = R"(
#include <metal_stdlib>
using namespace metal;
kernel void copy(device const uint* src [[buffer(0)]], device uint* dst [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    dst[i] = src[i];
}
)";

static const int      N = 1024;
static const uint32_t kPattern = 0xC0FFEE00u;

static NS::String* str(const char* s) { return NS::String::string(s, NS::UTF8StringEncoding); }

// A buffer filled with the pattern, resident on its own queue: what the other guest holds.
static MTL::Buffer* hold(MTL::Device* dev, MTL4::CommandQueue** keep_q) {
    NS::Error*   err = nullptr;
    MTL::Buffer* b = dev->newBuffer(N * 4, MTL::ResourceStorageModeShared);
    for (int i = 0; i < N; i++) ((uint32_t*)b->contents())[i] = kPattern + (uint32_t)i;
    MTL4::CommandQueue*          q = dev->newMTL4CommandQueue();
    MTL::ResidencySetDescriptor* rd = MTL::ResidencySetDescriptor::alloc()->init();
    MTL::ResidencySet*           rs = dev->newResidencySet(rd, &err);
    rs->addAllocation(b);
    rs->commit();
    rs->requestResidency();
    q->addResidencySet(rs);
    *keep_q = q;
    return b;
}

// Copies N values from `addr` into a buffer of our own and counts how many are the pattern.
static void read_at(MTL::Device* dev, uint64_t addr, const char* what) {
    NS::Error*                q_err = nullptr;
    MTL4::CommandQueue*       q = dev->newMTL4CommandQueue();
    MTL4::CompilerDescriptor* cd = MTL4::CompilerDescriptor::alloc()->init();
    MTL4::Compiler*           compiler = dev->newCompiler(cd, &q_err);
    MTL::Library*             lib = dev->newLibrary(str(kSource), nullptr, &q_err);
    MTL4::LibraryFunctionDescriptor* fd = MTL4::LibraryFunctionDescriptor::alloc()->init();
    fd->setName(str("copy"));
    fd->setLibrary(lib);
    MTL4::ComputePipelineDescriptor* pd = MTL4::ComputePipelineDescriptor::alloc()->init();
    pd->setComputeFunctionDescriptor(fd);
    MTL::ComputePipelineState* pso = compiler->newComputePipelineState(pd, nullptr, &q_err);

    MTL::Buffer* out = dev->newBuffer(N * 4, MTL::ResourceStorageModeShared);
    memset(out->contents(), 0, N * 4);
    MTL::ResidencySetDescriptor* rd = MTL::ResidencySetDescriptor::alloc()->init();
    MTL::ResidencySet*           rs = dev->newResidencySet(rd, &q_err);
    rs->addAllocation(out);  // only our own buffer
    rs->commit();
    q->addResidencySet(rs);

    MTL4::ArgumentTableDescriptor* ad = MTL4::ArgumentTableDescriptor::alloc()->init();
    ad->setMaxBufferBindCount(2);
    MTL4::ArgumentTable* t = dev->newArgumentTable(ad, &q_err);
    t->setAddress(addr, 0);
    t->setAddress(out->gpuAddress(), 1);

    MTL4::CommandAllocator* a = dev->newCommandAllocator();
    MTL4::CommandBuffer*    cb = dev->newCommandBuffer();
    cb->beginCommandBuffer(a);
    MTL4::ComputeCommandEncoder* e = cb->computeCommandEncoder();
    e->setComputePipelineState(pso);
    e->setArgumentTable(t);
    e->dispatchThreads(MTL::Size(N, 1, 1), MTL::Size(64, 1, 1));
    e->endEncoding();
    cb->endCommandBuffer();

    MTL::SharedEvent*    done = dev->newSharedEvent();
    MTL::SharedEvent*    fed = dev->newSharedEvent();
    int                  gpu_error = -1;
    MTL4::CommitOptions* opts = MTL4::CommitOptions::alloc()->init();
    opts->addFeedbackHandler([&](MTL4::CommitFeedback* f) {
        gpu_error = f->error() != nullptr;
        fed->setSignaledValue(1);
    });
    const MTL4::CommandBuffer* one[] = {cb};
    q->commit(one, 1, opts);
    q->signalEvent(done, 1);
    bool finished = done->waitUntilSignaledValue(1, 10000);
    fed->waitUntilSignaledValue(1, 10000);
    int seen = 0;
    for (int i = 0; i < N; i++) seen += ((uint32_t*)out->contents())[i] == kPattern + (uint32_t)i;
    printf("%s: finished %d, GPU error %d, the other's values seen: %d of %d\n", what, (int)finished, gpu_error, seen, N);
}

int main(int argc, char** argv) {
    NS::AutoreleasePool* pool = NS::AutoreleasePool::alloc()->init();
    MTL::Device*         dev = MTL::CreateSystemDefaultDevice();
    const char*          mode = argc > 1 ? argv[1] : "";
    if (!strcmp(mode, "hold") && argc > 2) {
        MTL4::CommandQueue* q = nullptr;
        MTL::Buffer*        b = hold(dev, &q);
        printf("0x%" PRIx64 "\n", (uint64_t)b->gpuAddress());
        fflush(stdout);
        sleep((unsigned)atoi(argv[2]));
    } else if (!strcmp(mode, "read") && argc > 2) {
        read_at(dev, strtoull(argv[2], nullptr, 0), "another process's buffer, by GPU address");
    } else if (!strcmp(mode, "self")) {
        MTL4::CommandQueue* q = nullptr;
        MTL::Buffer*        b = hold(dev, &q);
        read_at(dev, b->gpuAddress(), "a buffer on another queue in this process, by GPU address");
    } else {
        fprintf(stderr, "usage: forge hold <seconds> | read <address> | self\n");
        return 2;
    }
    pool->release();
    return 0;
}
