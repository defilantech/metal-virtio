// metal-cpp conformance program for texture data: compressed pixel formats (BC, ETC2/EAC, ASTC at
// several block sizes, with edges that are not whole blocks) uploaded with replaceRegion, read back
// with getBytes and decoded by a kernel; and uncompressed textures too large for one reply (8 and
// 16 MiB). The same source builds natively and in the guest; the two outputs must be identical.
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

static const char* kSource = R"(
#include <metal_stdlib>
using namespace metal;
kernel void decode(texture2d<float, access::read> t [[texture(0)]], device float4* out [[buffer(0)]],
                   uint2 p [[thread_position_in_grid]]) {
    if (p.x < t.get_width() && p.y < t.get_height()) out[p.y * t.get_width() + p.x] = t.read(p);
}
)";

static NS::String* str(const char* s) { return NS::String::string(s, NS::UTF8StringEncoding); }

static uint64_t fnv(const void* p, size_t n) {
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t*)p)[i]) * 1099511628211ull;
    return h;
}

static void fill(std::vector<uint8_t>& v, uint32_t seed) {
    for (auto& b : v) {
        seed = seed * 1664525u + 1013904223u;
        b = (uint8_t)(seed >> 24);
    }
}

struct Format {
    const char*       name;
    MTL::PixelFormat  format;
    unsigned          bw, bh, block_bytes;
};

int main() {
    NS::AutoreleasePool*       pool = NS::AutoreleasePool::alloc()->init();
    MTL::Device*               dev = MTL::CreateSystemDefaultDevice();
    NS::Error*                 err = nullptr;
    MTL::Library*              lib = dev->newLibrary(str(kSource), nullptr, &err);
    MTL::Function*             fn = lib->newFunction(str("decode"));
    MTL::ComputePipelineState* pso = dev->newComputePipelineState(fn, &err);
    MTL::CommandQueue*         q = dev->newCommandQueue();
    printf("BC formats supported: %d\n", (int)dev->supportsBCTextureCompression());

    const Format formats[] = {
        {"BC1", MTL::PixelFormatBC1_RGBA, 4, 4, 8},
        {"BC3", MTL::PixelFormatBC3_RGBA, 4, 4, 16},
        {"BC4", MTL::PixelFormatBC4_RUnorm, 4, 4, 8},
        {"BC7", MTL::PixelFormatBC7_RGBAUnorm, 4, 4, 16},
        {"ETC2 RGB8", MTL::PixelFormatETC2_RGB8, 4, 4, 8},
        {"EAC R11", MTL::PixelFormatEAC_R11Unorm, 4, 4, 8},
        {"EAC RGBA8", MTL::PixelFormatEAC_RGBA8, 4, 4, 16},
        {"ASTC 4x4", MTL::PixelFormatASTC_4x4_LDR, 4, 4, 16},
        {"ASTC 6x5", MTL::PixelFormatASTC_6x5_LDR, 6, 5, 16},
        {"ASTC 8x8 sRGB", MTL::PixelFormatASTC_8x8_sRGB, 8, 8, 16},
        {"ASTC 12x12 HDR", MTL::PixelFormatASTC_12x12_HDR, 12, 12, 16},
    };
    const unsigned W = 30, H = 18;  // not a whole number of blocks for any of them
    for (const Format& f : formats) {
        NS::AutoreleasePool*    p = NS::AutoreleasePool::alloc()->init();
        MTL::TextureDescriptor* td = MTL::TextureDescriptor::texture2DDescriptor(f.format, W, H, false);
        td->setStorageMode(MTL::StorageModeShared);
        td->setUsage(MTL::TextureUsageShaderRead);
        MTL::Texture* t = dev->newTexture(td);
        if (!t) {
            printf("%-15s not available\n", f.name);
            p->release();
            continue;
        }
        const unsigned       cols = (W + f.bw - 1) / f.bw, rows = (H + f.bh - 1) / f.bh;
        const unsigned       bpr = cols * f.block_bytes;
        std::vector<uint8_t> in(bpr * rows), back(bpr * rows, 0);
        fill(in, (uint32_t)f.format);
        t->replaceRegion(MTL::Region(0, 0, W, H), 0, in.data(), bpr);
        t->getBytes(back.data(), bpr, MTL::Region(0, 0, W, H), 0);
        // The last block by itself: partial at both edges, so its region is not a whole block.
        std::vector<uint8_t> part(f.block_bytes, 0);
        const unsigned       x0 = (cols - 1) * f.bw, y0 = (rows - 1) * f.bh;
        t->getBytes(part.data(), f.block_bytes, MTL::Region(x0, y0, W - x0, H - y0), 0);
        const bool part_ok = !memcmp(part.data(), &in[(rows - 1) * bpr + (cols - 1) * f.block_bytes], part.size());

        MTL::Buffer* out = dev->newBuffer(W * H * 16, MTL::ResourceStorageModeShared);
        memset(out->contents(), 0, W * H * 16);
        MTL::CommandBuffer*         cb = q->commandBuffer();
        MTL::ComputeCommandEncoder* e = cb->computeCommandEncoder();
        e->setComputePipelineState(pso);
        e->setTexture(t, 0);
        e->setBuffer(out, 0, 0);
        e->dispatchThreads(MTL::Size(W, H, 1), MTL::Size(8, 8, 1));
        e->endEncoding();
        cb->commit();
        cb->waitUntilCompleted();
        printf("%-15s round trip identical %d, edge block identical %d, decoded %016llx (status %lu)\n", f.name,
               (int)(in == back), (int)part_ok, (unsigned long long)fnv(out->contents(), W * H * 16),
               (unsigned long)cb->status());
        out->release();
        t->release();
        p->release();
    }

    // Uncompressed textures bigger than a reply: 8 MiB (RGBA8) and 16 MiB (RGBA32Float), and a 3D one.
    struct Big {
        const char*      name;
        MTL::PixelFormat format;
        unsigned         w, h, d, px;
    } bigs[] = {
        {"RGBA8 2048x1024", MTL::PixelFormatRGBA8Unorm, 2048, 1024, 1, 4},
        {"RGBA32F 1024x1024", MTL::PixelFormatRGBA32Float, 1024, 1024, 1, 16},
        {"R32F 256x256x64 (3D)", MTL::PixelFormatR32Float, 256, 256, 64, 4},
    };
    for (const Big& b : bigs) {
        NS::AutoreleasePool*    p = NS::AutoreleasePool::alloc()->init();
        MTL::TextureDescriptor* td = MTL::TextureDescriptor::alloc()->init();
        td->setTextureType(b.d > 1 ? MTL::TextureType3D : MTL::TextureType2D);
        td->setPixelFormat(b.format);
        td->setWidth(b.w);
        td->setHeight(b.h);
        td->setDepth(b.d);
        td->setStorageMode(MTL::StorageModeShared);
        MTL::Texture*        t = dev->newTexture(td);
        const size_t         bpr = (size_t)b.w * b.px, bpi = bpr * b.h, n = bpi * b.d;
        std::vector<uint8_t> in(n), back(n, 0);
        fill(in, b.w ^ b.h ^ b.d);
        const MTL::Region region(0, 0, 0, b.w, b.h, b.d);
        if (b.d > 1) {
            t->replaceRegion(region, 0, 0, in.data(), bpr, bpi);
            t->getBytes(back.data(), bpr, bpi, region, 0, 0);
        } else {
            t->replaceRegion(region, 0, in.data(), bpr);
            t->getBytes(back.data(), bpr, region, 0);
        }
        printf("%-20s %zu MiB: read back identical %d, %016llx\n", b.name, n >> 20, (int)(in == back),
               (unsigned long long)fnv(back.data(), n));
        t->release();
        td->release();
        p->release();
    }
    q->release();
    pso->release();
    fn->release();
    lib->release();
    pool->release();
    return 0;
}
