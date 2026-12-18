// metal-cpp conformance program for Metal 4: the MTL4 command queue, allocators and command
// buffers, a pipeline from the Metal 4 compiler, argument tables bound by GPU address, residency
// sets, barriers inside an encoder, a commit feedback handler, several command buffers in one
// commit, and allocator reuse. The same source builds natively and in the guest; the two outputs
// must be identical.
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <atomic>
#include <cstdio>
#include <cstring>

static const char* kSource = R"(
#include <metal_stdlib>
using namespace metal;
kernel void add1(device uint* x [[buffer(0)]], uint i [[thread_position_in_grid]]) { x[i] += 1u; }
struct VOut { float4 pos [[position]]; float4 col; };
vertex VOut vmain(uint id [[vertex_id]]) {
    float2 p[3] = { {-0.8f, -0.8f}, {0.8f, -0.8f}, {0.0f, 0.8f} };
    float4 c[3] = { {1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1} };
    VOut o; o.pos = float4(p[id], 0, 1); o.col = c[id]; return o;
}
fragment float4 fmain(VOut in [[stage_in]]) { return in.col; }
)";

static NS::String* str(const char* s) { return NS::String::string(s, NS::UTF8StringEncoding); }

static const int N = 4096;

// How many of the buffer's N values are not `want`.
static int wrong(MTL::Buffer* b, uint32_t want) {
    int       bad = 0;
    uint32_t* p = (uint32_t*)b->contents();
    for (int i = 0; i < N; i++) bad += p[i] != want;
    return bad;
}

int main() {
    NS::AutoreleasePool* pool = NS::AutoreleasePool::alloc()->init();
    MTL::Device*         dev = MTL::CreateSystemDefaultDevice();
    NS::Error*           err = nullptr;

    MTL4::CommandQueue*       q = dev->newMTL4CommandQueue();
    MTL4::CompilerDescriptor* cd = MTL4::CompilerDescriptor::alloc()->init();
    MTL4::Compiler*           compiler = dev->newCompiler(cd, &err);
    printf("metal 4 queue: %d, compiler: %d\n", q != nullptr, compiler != nullptr);
    if (!q || !compiler) return 1;

    MTL4::LibraryDescriptor* ld = MTL4::LibraryDescriptor::alloc()->init();
    ld->setSource(str(kSource));
    MTL::Library*                   lib = compiler->newLibrary(ld, &err);
    MTL4::LibraryFunctionDescriptor* fd = MTL4::LibraryFunctionDescriptor::alloc()->init();
    fd->setName(str("add1"));
    fd->setLibrary(lib);
    MTL4::ComputePipelineDescriptor* pd = MTL4::ComputePipelineDescriptor::alloc()->init();
    pd->setComputeFunctionDescriptor(fd);
    MTL::ComputePipelineState* pso = compiler->newComputePipelineState(pd, nullptr, &err);
    printf("library and pipeline from the metal 4 compiler: %d %d\n", lib != nullptr, pso != nullptr);
    if (!pso) return 1;

    MTL::Buffer* bufs[3];
    for (auto& b : bufs) {
        b = dev->newBuffer(N * 4, MTL::ResourceStorageModeShared);
        memset(b->contents(), 0, N * 4);
    }

    // Metal 4 tracks no residency for you: the buffers go in a residency set on the queue.
    MTL::ResidencySetDescriptor* rd = MTL::ResidencySetDescriptor::alloc()->init();
    MTL::ResidencySet*           rs = dev->newResidencySet(rd, &err);
    for (auto* b : bufs) rs->addAllocation(b);
    rs->commit();
    q->addResidencySet(rs);
    printf("residency set: %lu allocations\n", (unsigned long)rs->allocationCount());

    // Bindings are GPU addresses in argument tables, not buffer objects.
    MTL4::ArgumentTableDescriptor* ad = MTL4::ArgumentTableDescriptor::alloc()->init();
    ad->setMaxBufferBindCount(1);
    MTL4::ArgumentTable* tables[3];
    for (int i = 0; i < 3; i++) {
        tables[i] = dev->newArgumentTable(ad, &err);
        tables[i]->setAddress(bufs[i]->gpuAddress(), 0);
    }

    // `times` dispatches of add1 over table `t`'s buffer, a barrier between each.
    auto encode = [&](MTL4::CommandBuffer* c, MTL4::CommandAllocator* a, int t, int times) {
        c->beginCommandBuffer(a);
        MTL4::ComputeCommandEncoder* e = c->computeCommandEncoder();
        e->setComputePipelineState(pso);
        e->setArgumentTable(tables[t]);
        for (int k = 0; k < times; k++) {
            if (k) e->barrierAfterEncoderStages(MTL::StageDispatch, MTL::StageDispatch, MTL4::VisibilityOptionDevice);
            e->dispatchThreads(MTL::Size(N, 1, 1), MTL::Size(64, 1, 1));
        }
        e->endEncoding();
        c->endCommandBuffer();
    };

    MTL::SharedEvent* done = dev->newSharedEvent();
    MTL::SharedEvent* fed = dev->newSharedEvent();

    {  // one command buffer, two dispatches with a barrier, a feedback handler on the commit
        MTL4::CommandAllocator* a = dev->newCommandAllocator();
        MTL4::CommandBuffer*    cb = dev->newCommandBuffer();
        encode(cb, a, 0, 2);
        std::atomic<int>     fb_error{-1}, fb_times{-1};
        MTL4::CommitOptions* opts = MTL4::CommitOptions::alloc()->init();
        opts->addFeedbackHandler([&](MTL4::CommitFeedback* f) {
            fb_error = f->error() != nullptr;
            fb_times = f->GPUEndTime() >= f->GPUStartTime();
            fed->setSignaledValue(1);
        });
        const MTL4::CommandBuffer* one[] = {cb};
        q->commit(one, 1, opts);
        q->signalEvent(done, 1);
        bool finished = done->waitUntilSignaledValue(1, 10000);
        bool fed_back = fed->waitUntilSignaledValue(1, 10000);
        printf("two dispatches with a barrier: finished %d, values wrong %d; feedback called %d, error %d, end after start %d\n",
               (int)finished, wrong(bufs[0], 2), (int)fed_back, fb_error.load(), fb_times.load());

        // The allocator's memory is reusable once the GPU is done with it, and so is the command buffer.
        a->reset();
        encode(cb, a, 0, 1);
        q->commit(one, 1);
        q->signalEvent(done, 2);
        finished = done->waitUntilSignaledValue(2, 10000);
        printf("allocator reset and command buffer reused: finished %d, values wrong %d\n", (int)finished, wrong(bufs[0], 3));
        opts->release();
        cb->release();
        a->release();
    }
    {  // two command buffers, each with its own allocator, in one commit
        MTL4::CommandAllocator* a1 = dev->newCommandAllocator();
        MTL4::CommandAllocator* a2 = dev->newCommandAllocator();
        MTL4::CommandBuffer*    c1 = dev->newCommandBuffer();
        MTL4::CommandBuffer*    c2 = dev->newCommandBuffer();
        encode(c1, a1, 1, 1);
        encode(c2, a2, 2, 3);
        const MTL4::CommandBuffer* two[] = {c1, c2};
        q->commit(two, 2);
        q->signalEvent(done, 3);
        bool finished = done->waitUntilSignaledValue(3, 10000);
        printf("two command buffers in one commit: finished %d, values wrong %d %d\n", (int)finished, wrong(bufs[1], 1),
               wrong(bufs[2], 3));
        c1->release();
        c2->release();
        a1->release();
        a2->release();
    }
    {  // Metal 4 offscreen render encoder + machine-learning encoder lifecycle
        MTL4::LibraryFunctionDescriptor* vf = MTL4::LibraryFunctionDescriptor::alloc()->init();
        vf->setName(str("vmain"));
        vf->setLibrary(lib);
        MTL4::LibraryFunctionDescriptor* ff = MTL4::LibraryFunctionDescriptor::alloc()->init();
        ff->setName(str("fmain"));
        ff->setLibrary(lib);
        MTL4::RenderPipelineDescriptor* rpd = MTL4::RenderPipelineDescriptor::alloc()->init();
        rpd->setVertexFunctionDescriptor(vf);
        rpd->setFragmentFunctionDescriptor(ff);
        rpd->colorAttachments()->object(0)->setPixelFormat(MTL::PixelFormatRGBA8Unorm);
        MTL::RenderPipelineState* rpso = compiler->newRenderPipelineState(rpd, nullptr, &err);

        const int W = 32, H = 32;
        MTL::TextureDescriptor* td = MTL::TextureDescriptor::texture2DDescriptor(MTL::PixelFormatRGBA8Unorm, W, H, false);
        td->setUsage(MTL::TextureUsageRenderTarget | MTL::TextureUsageShaderRead);
        td->setStorageMode(MTL::StorageModeShared);
        MTL::Texture* tex = dev->newTexture(td);
        rs->addAllocation(tex);
        rs->commit();

        MTL4::RenderPassDescriptor* rp = MTL4::RenderPassDescriptor::alloc()->init();
        rp->colorAttachments()->object(0)->setTexture(tex);
        rp->colorAttachments()->object(0)->setLoadAction(MTL::LoadActionClear);
        rp->colorAttachments()->object(0)->setStoreAction(MTL::StoreActionStore);
        rp->colorAttachments()->object(0)->setClearColor(MTL::ClearColor::Make(0.25, 0.5, 0.75, 1.0));

        MTL4::CommandAllocator* ra = dev->newCommandAllocator();
        MTL4::CommandBuffer*    rcb = dev->newCommandBuffer();
        rcb->beginCommandBuffer(ra);
        MTL4::RenderCommandEncoder* re = rcb->renderCommandEncoder(rp);
        re->setRenderPipelineState(rpso);
        re->drawPrimitives(MTL::PrimitiveTypeTriangle, (NS::UInteger)0, (NS::UInteger)3);
        re->endEncoding();
        // Exercise Metal 4 ML command encoder creation/encoding lifecycle as well.
        MTL4::MachineLearningCommandEncoder* mle = rcb->machineLearningCommandEncoder();
        const int ml_enc_ok = mle != nullptr;
        if (mle) mle->endEncoding();
        rcb->endCommandBuffer();

        const MTL4::CommandBuffer* rone[] = {rcb};
        q->commit(rone, 1);
        q->signalEvent(done, 4);
        bool rfin = done->waitUntilSignaledValue(4, 10000);

        uint8_t px[W * H * 4];
        memset(px, 0, sizeof px);
        tex->getBytes(px, W * 4, MTL::Region::Make2D(0, 0, W, H), 0);
        uint64_t h = 14695981039346656037ull;
        for (size_t i = 0; i < sizeof px; i++) h = (h ^ px[i]) * 1099511628211ull;
        const uint8_t* c0 = px;
        const uint8_t* mid = px + ((H / 2) * W + (W / 2)) * 4;
        printf("metal 4 render: pso %d, finished %d, corner %u %u %u %u, center %u %u %u %u, hash %016llx; ml encoder %d\n",
               rpso != nullptr, (int)rfin, c0[0], c0[1], c0[2], c0[3], mid[0], mid[1], mid[2], mid[3],
               (unsigned long long)h, ml_enc_ok);

        rcb->release();
        ra->release();
        rp->release();
        rs->removeAllocation(tex);
        rs->commit();
        tex->release();
        rpso->release();
        rpd->release();
        ff->release();
        vf->release();
    }

    for (auto* t : tables) t->release();
    for (auto* b : bufs) b->release();
    q->removeResidencySet(rs);
    rs->release();
    rd->release();
    ad->release();
    done->release();
    fed->release();
    pso->release();
    pd->release();
    fd->release();
    lib->release();
    ld->release();
    compiler->release();
    cd->release();
    q->release();
    pool->release();
    return 0;
}
