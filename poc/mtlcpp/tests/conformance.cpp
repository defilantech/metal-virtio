// metal-cpp conformance program, wider than compute.cpp: descriptors made with alloc()->init(),
// textures (upload, readback, compute writes, sampling, blits, mipmaps), function constants,
// argument buffers (GPU addresses and MTLArgumentEncoder), events, heaps and an offscreen render
// pass. Uses metal-cpp only; the same source builds natively on macOS and in the Linux guest, and
// the two outputs must be identical.
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <vector>

static const char* kSource = R"(
#include <metal_stdlib>
using namespace metal;

kernel void write_tex(texture2d<float, access::write> t [[texture(0)]], uint2 gid [[thread_position_in_grid]]) {
    t.write(float4(float(gid.x) / 63.0, float(gid.y) / 31.0, 0.5, 1.0), gid);
}

kernel void sample_tex(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], device float4* out [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.25) / float2(16, 8);
    out[gid.y * 16 + gid.x] = t.sample(s, uv);
}

constant int  SCALE  [[function_constant(0)]];
constant bool NEGATE [[function_constant(1)]];
constant float BIAS  [[function_constant(2)]];
kernel void constants(device float* x [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    float v = float(i) * float(SCALE) + BIAS;
    x[i] = NEGATE ? -v : v;
}

struct Pointers { device const float* data; uint n; };
kernel void sum_by_address(constant Pointers& p [[buffer(0)]], device float* out [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    if (i == 0) { float s = 0; for (uint k = 0; k < p.n; k++) s += p.data[k]; out[0] = s; }
}

struct Bound { device const float* data [[id(0)]]; texture2d<float> tex [[id(1)]]; };
kernel void read_bound(device Bound& b [[buffer(0)]], device float* out [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    if (i == 0) { out[0] = b.data[3]; out[1] = b.tex.read(uint2(5, 2)).x; }
}

kernel void add_value(device uint* x [[buffer(0)]], constant uint& v [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    x[i] += v;
}
kernel void copy_u(device const uint* a [[buffer(0)]], device uint* b [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    b[i] = a[i];
}

struct VOut { float4 pos [[position]]; float4 color; };
vertex VOut vs(uint vid [[vertex_id]], constant float2* pos [[buffer(0)]]) {
    VOut o;
    o.pos = float4(pos[vid], 0, 1);
    o.color = float4(vid == 0, vid == 1, vid == 2, 1);
    return o;
}
fragment float4 fs(VOut in [[stage_in]]) { return in.color; }
)";

static uint64_t fnv(const void* p, size_t n) {
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t*)p)[i]) * 1099511628211ull;
    return h;
}

static NS::String* str(const char* s) { return NS::String::string(s, NS::UTF8StringEncoding); }

static MTL::ComputePipelineState* pipeline(MTL::Device* dev, MTL::Library* lib, const char* name) {
    NS::Error*     err = nullptr;
    MTL::Function* f = lib->newFunction(str(name));
    if (!f) {
        printf("missing function %s\n", name);
        return nullptr;
    }
    MTL::ComputePipelineState* p = dev->newComputePipelineState(f, &err);
    f->release();
    return p;
}

static void run(MTL::CommandQueue* q, const std::function<void(MTL::CommandBuffer*)>& encode) {
    MTL::CommandBuffer* cb = q->commandBuffer();
    encode(cb);
    cb->commit();
    cb->waitUntilCompleted();
    if (cb->status() != MTL::CommandBufferStatusCompleted) printf("  command buffer failed: status %lu\n", (unsigned long)cb->status());
}

int main() {
    NS::AutoreleasePool* pool = NS::AutoreleasePool::alloc()->init();
    MTL::Device*         dev = MTL::CreateSystemDefaultDevice();
    MTL::CommandQueue*   q = dev->newCommandQueue();
    NS::Error*           err = nullptr;
    MTL::Library*        lib = dev->newLibrary(str(kSource), nullptr, &err);
    if (!lib) {
        printf("library failed: %s\n", err ? err->localizedDescription()->utf8String() : "?");
        return 1;
    }

    // ---- descriptors and textures --------------------------------------------------------------
    MTL::TextureDescriptor* td = MTL::TextureDescriptor::alloc()->init();
    td->setTextureType(MTL::TextureType2D);
    td->setPixelFormat(MTL::PixelFormatRGBA8Unorm);
    td->setWidth(64);
    td->setHeight(32);
    td->setUsage(MTL::TextureUsageShaderRead | MTL::TextureUsageShaderWrite);
    td->setStorageMode(MTL::StorageModeShared);
    printf("texture descriptor: %lu x %lu, format %lu, usage %lu, storage %lu, mipmaps %lu\n", (unsigned long)td->width(),
           (unsigned long)td->height(), (unsigned long)td->pixelFormat(), (unsigned long)td->usage(), (unsigned long)td->storageMode(),
           (unsigned long)td->mipmapLevelCount());
    MTL::Texture* tex = dev->newTexture(td);
    printf("texture: %lu x %lu, format %lu, type %lu, usage %lu\n", (unsigned long)tex->width(), (unsigned long)tex->height(),
           (unsigned long)tex->pixelFormat(), (unsigned long)tex->textureType(), (unsigned long)tex->usage());

    std::vector<uint8_t> up(64 * 32 * 4), down(64 * 32 * 4, 0);
    for (size_t i = 0; i < up.size(); i++) up[i] = (uint8_t)(i * 7 + 3);
    tex->replaceRegion(MTL::Region(0, 0, 64, 32), 0, up.data(), 64 * 4);
    tex->getBytes(down.data(), 64 * 4, MTL::Region(0, 0, 64, 32), 0);
    printf("replaceRegion/getBytes round trip: %s\n", up == down ? "identical" : "DIFFERENT");
    std::vector<uint8_t> part(10 * 5 * 4, 0);
    tex->getBytes(part.data(), 10 * 4, MTL::Region(3, 4, 10, 5), 0);
    printf("sub-region read: first %u, last %u, hash %016llx\n", part[0], part[part.size() - 1], (unsigned long long)fnv(part.data(), part.size()));

    MTL::ComputePipelineState* pWrite = pipeline(dev, lib, "write_tex");
    run(q, [&](MTL::CommandBuffer* cb) {
        MTL::ComputeCommandEncoder* e = cb->computeCommandEncoder();
        e->setComputePipelineState(pWrite);
        e->setTexture(tex, 0);
        e->dispatchThreads(MTL::Size(64, 32, 1), MTL::Size(8, 8, 1));
        e->endEncoding();
    });
    tex->getBytes(down.data(), 64 * 4, MTL::Region(0, 0, 64, 32), 0);
    printf("compute-written texture: pixel (63,31) = %u %u %u %u, hash %016llx\n", down[(31 * 64 + 63) * 4], down[(31 * 64 + 63) * 4 + 1],
           down[(31 * 64 + 63) * 4 + 2], down[(31 * 64 + 63) * 4 + 3], (unsigned long long)fnv(down.data(), down.size()));

    MTL::SamplerDescriptor* sd = MTL::SamplerDescriptor::alloc()->init();
    sd->setMinFilter(MTL::SamplerMinMagFilterLinear);
    sd->setMagFilter(MTL::SamplerMinMagFilterLinear);
    sd->setSAddressMode(MTL::SamplerAddressModeClampToEdge);
    sd->setTAddressMode(MTL::SamplerAddressModeClampToEdge);
    MTL::SamplerState*         sampler = dev->newSamplerState(sd);
    MTL::ComputePipelineState* pSample = pipeline(dev, lib, "sample_tex");
    MTL::Buffer*               samples = dev->newBuffer(16 * 8 * 16, MTL::ResourceStorageModeShared);
    run(q, [&](MTL::CommandBuffer* cb) {
        MTL::ComputeCommandEncoder* e = cb->computeCommandEncoder();
        e->setComputePipelineState(pSample);
        e->setTexture(tex, 0);
        e->setSamplerState(sampler, 0);
        e->setBuffer(samples, 0, 0);
        e->dispatchThreads(MTL::Size(16, 8, 1), MTL::Size(8, 8, 1));
        e->endEncoding();
    });
    const float* sv = (const float*)samples->contents();
    printf("sampled: first %.4f %.4f, hash %016llx\n", sv[0], sv[1], (unsigned long long)fnv(sv, 16 * 8 * 16));

    // ---- blits: texture to buffer, buffer to private texture and back, mipmaps ---------------------
    MTL::Buffer* tb = dev->newBuffer(64 * 32 * 4, MTL::ResourceStorageModeShared);
    MTL::TextureDescriptor* pd = MTL::TextureDescriptor::texture2DDescriptor(MTL::PixelFormatRGBA8Unorm, 64, 32, false);
    pd->setStorageMode(MTL::StorageModePrivate);
    MTL::Texture* priv = dev->newTexture(pd);
    MTL::Buffer*  back = dev->newBuffer(64 * 32 * 4, MTL::ResourceStorageModeShared);
    run(q, [&](MTL::CommandBuffer* cb) {
        MTL::BlitCommandEncoder* b = cb->blitCommandEncoder();
        b->copyFromTexture(tex, 0, 0, MTL::Origin(0, 0, 0), MTL::Size(64, 32, 1), tb, 0, 64 * 4, 64 * 32 * 4);
        b->copyFromBuffer(tb, 0, 64 * 4, 64 * 32 * 4, MTL::Size(64, 32, 1), priv, 0, 0, MTL::Origin(0, 0, 0));
        b->copyFromTexture(priv, 0, 0, MTL::Origin(0, 0, 0), MTL::Size(64, 32, 1), back, 0, 64 * 4, 64 * 32 * 4);
        b->endEncoding();
    });
    printf("blit texture -> buffer matches getBytes: %d; through a private texture and back: %d\n",
           memcmp(tb->contents(), down.data(), down.size()) == 0, memcmp(back->contents(), down.data(), down.size()) == 0);

    MTL::TextureDescriptor* md = MTL::TextureDescriptor::texture2DDescriptor(MTL::PixelFormatRGBA8Unorm, 64, 32, true);
    MTL::Texture*           mip = dev->newTexture(md);
    mip->replaceRegion(MTL::Region(0, 0, 64, 32), 0, down.data(), 64 * 4);
    run(q, [&](MTL::CommandBuffer* cb) {
        MTL::BlitCommandEncoder* b = cb->blitCommandEncoder();
        b->generateMipmaps(mip);
        b->endEncoding();
    });
    std::vector<uint8_t> level2(16 * 8 * 4);
    mip->getBytes(level2.data(), 16 * 4, MTL::Region(0, 0, 16, 8), 2);
    printf("mipmaps: %lu levels, level 2 hash %016llx\n", (unsigned long)mip->mipmapLevelCount(), (unsigned long long)fnv(level2.data(), level2.size()));

    // ---- function constants ----------------------------------------------------------------------
    MTL::FunctionConstantValues* fcv = MTL::FunctionConstantValues::alloc()->init();
    int32_t                      scale = 3;
    bool                         negate = true;
    float                        bias = 0.5f;
    fcv->setConstantValue(&scale, MTL::DataTypeInt, NS::UInteger(0));
    fcv->setConstantValue(&negate, MTL::DataTypeBool, NS::UInteger(1));
    fcv->setConstantValue(&bias, MTL::DataTypeFloat, NS::UInteger(2));
    MTL::Function* fc = lib->newFunction(str("constants"), fcv, &err);
    MTL::ComputePipelineState* pConst = fc ? dev->newComputePipelineState(fc, &err) : nullptr;
    MTL::Buffer*               cbuf = dev->newBuffer(64 * 4, MTL::ResourceStorageModeShared);
    if (pConst) {
        run(q, [&](MTL::CommandBuffer* cb) {
            MTL::ComputeCommandEncoder* e = cb->computeCommandEncoder();
            e->setComputePipelineState(pConst);
            e->setBuffer(cbuf, 0, 0);
            e->dispatchThreads(MTL::Size(64, 1, 1), MTL::Size(64, 1, 1));
            e->endEncoding();
        });
    }
    const float* cv = (const float*)cbuf->contents();
    printf("function constants: function %s, x[0] %.1f, x[10] %.1f, x[63] %.1f\n", fc ? "made" : "null", cv[0], cv[10], cv[63]);
    MTL::Function* missing = lib->newFunction(str("constants"), MTL::FunctionConstantValues::alloc()->init(), &err);
    printf("missing constants: function %s, error %s\n", missing ? "made" : "null", err ? "set" : "none");

    // ---- argument buffers ------------------------------------------------------------------------
    MTL::Buffer* data = dev->newBuffer(16 * 4, MTL::ResourceStorageModeShared);
    for (int i = 0; i < 16; i++) ((float*)data->contents())[i] = (float)(i + 1);
    MTL::Buffer* ptrs = dev->newBuffer(16, MTL::ResourceStorageModeShared);
    uint64_t     addr = data->gpuAddress();
    uint32_t     n = 16;
    memcpy(ptrs->contents(), &addr, 8);
    memcpy((uint8_t*)ptrs->contents() + 8, &n, 4);
    MTL::Buffer*               result = dev->newBuffer(16, MTL::ResourceStorageModeShared);
    MTL::ComputePipelineState* pAddr = pipeline(dev, lib, "sum_by_address");
    run(q, [&](MTL::CommandBuffer* cb) {
        MTL::ComputeCommandEncoder* e = cb->computeCommandEncoder();
        e->setComputePipelineState(pAddr);
        e->setBuffer(ptrs, 0, 0);
        e->setBuffer(result, 0, 1);
        e->useResource(data, MTL::ResourceUsageRead);
        e->dispatchThreads(MTL::Size(1, 1, 1), MTL::Size(1, 1, 1));
        e->endEncoding();
    });
    printf("argument buffer by GPU address: sum %.1f (address nonzero %d)\n", ((float*)result->contents())[0], addr != 0);

    MTL::Function*        fBound = lib->newFunction(str("read_bound"));
    MTL::ArgumentEncoder* ae = fBound->newArgumentEncoder(0);
    MTL::Buffer*          argbuf = dev->newBuffer(ae->encodedLength(), MTL::ResourceStorageModeShared);
    ae->setArgumentBuffer(argbuf, 0);
    ae->setBuffer(data, 0, 0);
    ae->setTexture(tex, 1);
    MTL::ComputePipelineState* pBound = dev->newComputePipelineState(fBound, &err);
    run(q, [&](MTL::CommandBuffer* cb) {
        MTL::ComputeCommandEncoder* e = cb->computeCommandEncoder();
        e->setComputePipelineState(pBound);
        e->setBuffer(argbuf, 0, 0);
        e->setBuffer(result, 0, 1);
        e->useResource(data, MTL::ResourceUsageRead);
        e->useResource(tex, MTL::ResourceUsageRead);
        e->dispatchThreads(MTL::Size(1, 1, 1), MTL::Size(1, 1, 1));
        e->endEncoding();
    });
    printf("argument encoder: encoded length nonzero %d, data[3] %.1f, texel %.4f\n", ae->encodedLength() > 0,
           ((float*)result->contents())[0], ((float*)result->contents())[1]);

    // ---- events ----------------------------------------------------------------------------------
    MTL::ComputePipelineState* pAdd = pipeline(dev, lib, "add_value");
    MTL::ComputePipelineState* pCopy = pipeline(dev, lib, "copy_u");
    MTL::Buffer*               ea = dev->newBuffer(256 * 4, MTL::ResourceStorageModeShared);
    MTL::Buffer*               eb = dev->newBuffer(256 * 4, MTL::ResourceStorageModeShared);
    memset(ea->contents(), 0, 256 * 4);
    memset(eb->contents(), 0, 256 * 4);
    MTL::Event*         event = dev->newEvent();
    MTL::CommandQueue*  q2 = dev->newCommandQueue();
    MTL::CommandBuffer* waiter = q2->commandBuffer();  // reads after the writer, on another queue
    waiter->encodeWait(event, 1);
    MTL::ComputeCommandEncoder* we = waiter->computeCommandEncoder();
    we->setComputePipelineState(pCopy);
    we->setBuffer(ea, 0, 0);
    we->setBuffer(eb, 0, 1);
    we->dispatchThreads(MTL::Size(256, 1, 1), MTL::Size(64, 1, 1));
    we->endEncoding();
    waiter->commit();
    MTL::CommandBuffer* writer = q->commandBuffer();
    uint32_t            v = 41;
    MTL::ComputeCommandEncoder* wr = writer->computeCommandEncoder();
    wr->setComputePipelineState(pAdd);
    wr->setBuffer(ea, 0, 0);
    wr->setBytes(&v, 4, 1);
    wr->dispatchThreads(MTL::Size(256, 1, 1), MTL::Size(64, 1, 1));
    wr->endEncoding();
    writer->encodeSignalEvent(event, 1);
    writer->commit();
    waiter->waitUntilCompleted();
    printf("event across queues: waiter saw %u (writer wrote %u)\n", ((uint32_t*)eb->contents())[255], ((uint32_t*)ea->contents())[255]);

    MTL::SharedEvent*   shared = dev->newSharedEvent();
    MTL::CommandBuffer* gated = q->commandBuffer();
    gated->encodeWait(shared, 5);
    MTL::ComputeCommandEncoder* ge = gated->computeCommandEncoder();
    v = 1;
    ge->setComputePipelineState(pAdd);
    ge->setBuffer(ea, 0, 0);
    ge->setBytes(&v, 4, 1);
    ge->dispatchThreads(MTL::Size(256, 1, 1), MTL::Size(64, 1, 1));
    ge->endEncoding();
    gated->encodeSignalEvent(shared, 6);
    gated->commit();
    printf("shared event before the CPU signals: value %llu, gated status %lu\n", (unsigned long long)shared->signaledValue(),
           (unsigned long)(gated->status() >= MTL::CommandBufferStatusCompleted ? 9 : 0));
    shared->setSignaledValue(5);
    gated->waitUntilCompleted();
    printf("after the CPU signals 5: value %llu, buffer %u, status %lu\n", (unsigned long long)shared->signaledValue(),
           ((uint32_t*)ea->contents())[0], (unsigned long)gated->status());

    // ---- heaps -------------------------------------------------------------------------------------
    MTL::HeapDescriptor* hd = MTL::HeapDescriptor::alloc()->init();
    hd->setSize(1 << 20);
    hd->setStorageMode(MTL::StorageModePrivate);
    MTL::Heap*   heap = dev->newHeap(hd);
    MTL::Buffer* hbuf = heap->newBuffer(4096, MTL::ResourceStorageModePrivate);
    MTL::Buffer* hout = dev->newBuffer(4096, MTL::ResourceStorageModeShared);
    run(q, [&](MTL::CommandBuffer* cb) {
        MTL::BlitCommandEncoder* b = cb->blitCommandEncoder();
        b->fillBuffer(hbuf, NS::Range(0, 4096), 0x3C);
        b->copyFromBuffer(hbuf, 0, hout, 0, 4096);
        b->endEncoding();
    });
    printf("heap: size %lu, buffer from heap %s, heap used > 0: %d, filled %02x %02x\n", (unsigned long)heap->size(),
           hbuf ? "made" : "null", heap->usedSize() > 0, ((uint8_t*)hout->contents())[0], ((uint8_t*)hout->contents())[4095]);

    // ---- offscreen render pass ---------------------------------------------------------------------
    MTL::RenderPipelineDescriptor* rd = MTL::RenderPipelineDescriptor::alloc()->init();
    MTL::Function*                 vs = lib->newFunction(str("vs"));
    MTL::Function*                 fs = lib->newFunction(str("fs"));
    rd->setVertexFunction(vs);
    rd->setFragmentFunction(fs);
    rd->colorAttachments()->object(0)->setPixelFormat(MTL::PixelFormatRGBA8Unorm);
    MTL::RenderPipelineState* rps = dev->newRenderPipelineState(rd, &err);
    MTL::TextureDescriptor*   rtd = MTL::TextureDescriptor::texture2DDescriptor(MTL::PixelFormatRGBA8Unorm, 32, 32, false);
    rtd->setUsage(MTL::TextureUsageRenderTarget | MTL::TextureUsageShaderRead);
    MTL::Texture*              rt = dev->newTexture(rtd);
    MTL::RenderPassDescriptor* rp = MTL::RenderPassDescriptor::renderPassDescriptor();
    rp->colorAttachments()->object(0)->setTexture(rt);
    rp->colorAttachments()->object(0)->setLoadAction(MTL::LoadActionClear);
    rp->colorAttachments()->object(0)->setClearColor(MTL::ClearColor(0.25, 0.5, 0.75, 1.0));
    rp->colorAttachments()->object(0)->setStoreAction(MTL::StoreActionStore);
    const float tri[6] = {-0.8f, -0.8f, 0.8f, -0.8f, 0.0f, 0.8f};
    run(q, [&](MTL::CommandBuffer* cb) {
        MTL::RenderCommandEncoder* r = cb->renderCommandEncoder(rp);
        r->setRenderPipelineState(rps);
        r->setVertexBytes(tri, sizeof tri, 0);
        r->drawPrimitives(MTL::PrimitiveTypeTriangle, NS::UInteger(0), NS::UInteger(3));
        r->endEncoding();
    });
    std::vector<uint8_t> px(32 * 32 * 4);
    rt->getBytes(px.data(), 32 * 4, MTL::Region(0, 0, 32, 32), 0);
    const uint8_t* corner = &px[0];
    const uint8_t* center = &px[(16 * 32 + 16) * 4];
    printf("render: pipeline %s, clear color at (0,0) = %u %u %u %u, center = %u %u %u %u, hash %016llx\n", rps ? "made" : "null",
           corner[0], corner[1], corner[2], corner[3], center[0], center[1], center[2], center[3], (unsigned long long)fnv(px.data(), px.size()));

    // ---- arrays of objects and the value arrays beside them -----------------------------------------
    {
        MTL::Buffer* srcs = dev->newBuffer(64 * 4, MTL::ResourceStorageModeShared);
        MTL::Buffer* dsts = dev->newBuffer(64 * 4, MTL::ResourceStorageModeShared);
        for (int i = 0; i < 64; i++) ((uint32_t*)srcs->contents())[i] = 1000 + i;
        memset(dsts->contents(), 0, 64 * 4);
        const MTL::Buffer* bufs[2] = {srcs, dsts};
        const NS::UInteger offsets[2] = {16, 0};  // the source starts 4 elements in
        const MTL::Resource* used[2] = {srcs, dsts};
        run(q, [&](MTL::CommandBuffer* cb) {
            MTL::ComputeCommandEncoder* e = cb->computeCommandEncoder();
            e->setComputePipelineState(pCopy);
            e->setBuffers(bufs, offsets, NS::Range(0, 2));
            e->useResources(used, 2, MTL::ResourceUsageRead | MTL::ResourceUsageWrite);
            e->dispatchThreads(MTL::Size(32, 1, 1), MTL::Size(32, 1, 1));
            e->endEncoding();
        });
        const NS::Object* objs[2] = {str("a"), str("b")};
        NS::Array*        arr = NS::Array::array(objs, 2);
        printf("arrays: setBuffers with offsets copied %u..%u, NS::Array of %lu\n", ((uint32_t*)dsts->contents())[0],
               ((uint32_t*)dsts->contents())[31], arr ? (unsigned long)arr->count() : 0ul);
        srcs->release();
        dsts->release();
    }

    // ---- newBufferWithBytesNoCopy (pointer identity + custom deallocator) and allocatedSize --------
    {
        void* raw = nullptr;
        const size_t nbytes = 16384;
        if (posix_memalign(&raw, 16384, nbytes) != 0 || !raw) return 1;
        uint32_t* words = (uint32_t*)raw;
        for (size_t i = 0; i < nbytes / 4; i++) words[i] = (uint32_t)(i * 3 + 7);
        __block int    dealloc_called = 0;
        __block void*  dealloc_ptr = nullptr;
        __block size_t dealloc_len = 0;
        MTL::Buffer* ncb = dev->newBuffer(
            raw, nbytes, MTL::ResourceStorageModeShared,
            ^(void* ptr, NS::UInteger len) {
                dealloc_called++;
                dealloc_ptr = ptr;
                dealloc_len = (size_t)len;
            });
        const int same_ptr = ncb && ncb->contents() == raw;
        const unsigned long nc_len = ncb ? (unsigned long)ncb->length() : 0ul;
        const unsigned long nc_alloc = ncb ? (unsigned long)ncb->allocatedSize() : 0ul;
        // Copy through GPU blit into a second buffer and back to verify host sync of caller memory.
        MTL::Buffer* dst = dev->newBuffer(nbytes, MTL::ResourceStorageModeShared);
        memset(dst->contents(), 0, nbytes);
        MTL::CommandBuffer*      cb = q->commandBuffer();
        MTL::BlitCommandEncoder* bl = cb->blitCommandEncoder();
        bl->copyFromBuffer(ncb, 0, dst, 0, nbytes);
        bl->endEncoding();
        cb->commit();
        cb->waitUntilCompleted();
        int bad = 0;
        const uint32_t* out = (const uint32_t*)dst->contents();
        for (size_t i = 0; i < nbytes / 4; i++) bad += out[i] != (uint32_t)(i * 3 + 7);
        dst->release();
        ncb->release();
        printf("bytesNoCopy: same_ptr %d, len %lu, alloc %lu, gpu_copy_wrong %d, dealloc %d (same_ptr %d, len %zu)\n",
               same_ptr, nc_len, nc_alloc, bad, dealloc_called, dealloc_ptr == raw, dealloc_len);
        free(raw);

        MTL::Buffer* b64 = dev->newBuffer(64, MTL::ResourceStorageModeShared);
        MTL::Buffer* b4k = dev->newBuffer(4096, MTL::ResourceStorageModeShared);
        MTL::Buffer* b16k = dev->newBuffer(16384, MTL::ResourceStorageModeShared);
        MTL::Buffer* b20k = dev->newBuffer(20000, MTL::ResourceStorageModeShared);
        printf("allocatedSize: 64->%lu 4096->%lu 16384->%lu 20000->%lu\n",
               (unsigned long)b64->allocatedSize(), (unsigned long)b4k->allocatedSize(),
               (unsigned long)b16k->allocatedSize(), (unsigned long)b20k->allocatedSize());
        b64->release();
        b4k->release();
        b16k->release();
        b20k->release();
    }

    // ---- exported constants and the device list ----------------------------------------------------
    NS::Array* all = MTL::CopyAllDevices();
    printf("CopyAllDevices: %s, count %lu\n", all ? "array" : "null", all ? (unsigned long)all->count() : 0ul);
    if (all) all->release();
    printf("constants: NSCocoaErrorDomain %s, MTLCounterErrorDomain %s, NSLocalizedDescriptionKey %s\n",
           NS::CocoaErrorDomain ? NS::CocoaErrorDomain->utf8String() : "null",
           MTL::CounterErrorDomain ? MTL::CounterErrorDomain->utf8String() : "null",
           NS::LocalizedDescriptionKey ? NS::LocalizedDescriptionKey->utf8String() : "null");
    printf("constant compares equal to the host's: %d, integer constant %ld\n",
           NS::CocoaErrorDomain && NS::CocoaErrorDomain->isEqualToString(str("NSCocoaErrorDomain")),
           (long)NS::ProcessPerformanceProfileSustained);

    pool->release();
    return 0;
}
