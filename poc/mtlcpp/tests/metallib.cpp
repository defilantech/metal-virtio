// metal-cpp conformance program: a library loaded from a precompiled .metallib file (built on a Mac
// by make-metallib.sh), and from a path that does not exist. In the guest the file is read by the
// guest and its bytes go to the host as library data; the host never opens a path. The same source
// builds natively; the two outputs must be identical.
//   metallib <path to lib.metallib>
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <algorithm>
#include <cstdio>
#include <string>
#include <vector>

static NS::String* str(const char* s) { return NS::String::string(s, NS::UTF8StringEncoding); }

int main(int argc, char** argv) {
    if (argc < 2) {
        printf("usage: metallib <lib.metallib>\n");
        return 2;
    }
    NS::AutoreleasePool* pool = NS::AutoreleasePool::alloc()->init();
    MTL::Device*         dev = MTL::CreateSystemDefaultDevice();
    NS::Error*           err = nullptr;
    MTL::Library*        lib = dev->newLibrary(str(argv[1]), &err);
    if (!lib) {
        printf("metallib: not loaded (%s)\n", err ? err->localizedDescription()->utf8String() : "no error");
        return 1;
    }
    std::vector<std::string> names;
    NS::Array*               fns = lib->functionNames();
    for (NS::UInteger i = 0; i < fns->count(); i++) names.push_back(fns->object<NS::String>(i)->utf8String());
    std::sort(names.begin(), names.end());
    printf("metallib: library made, %zu functions:", names.size());
    for (auto& n : names) printf(" %s", n.c_str());
    printf("\n");

    MTL::Function*             f1 = lib->newFunction(str("scale2"));
    MTL::Function*             f2 = lib->newFunction(str("offset"));
    MTL::ComputePipelineState* p1 = dev->newComputePipelineState(f1, &err);
    MTL::ComputePipelineState* p2 = dev->newComputePipelineState(f2, &err);
    MTL::Buffer*               b = dev->newBuffer(256 * sizeof(float), MTL::ResourceStorageModeShared);
    for (int i = 0; i < 256; i++) ((float*)b->contents())[i] = (float)i;
    const float         d = 0.5f;
    MTL::CommandQueue*  q = dev->newCommandQueue();
    MTL::CommandBuffer* cb = q->commandBuffer();
    MTL::ComputeCommandEncoder* e = cb->computeCommandEncoder();
    e->setComputePipelineState(p1);
    e->setBuffer(b, 0, 0);
    e->dispatchThreads(MTL::Size(256, 1, 1), MTL::Size(64, 1, 1));
    e->setComputePipelineState(p2);
    e->setBytes(&d, sizeof d, 1);
    e->dispatchThreads(MTL::Size(256, 1, 1), MTL::Size(64, 1, 1));
    e->endEncoding();
    cb->commit();
    cb->waitUntilCompleted();
    const float* x = (const float*)b->contents();
    printf("kernels from the file: x[1] %.1f, x[255] %.1f, status %lu\n", x[1], x[255], (unsigned long)cb->status());

    NS::Error*    missing_err = nullptr;
    MTL::Library* missing = dev->newLibrary(str("/nonexistent/none.metallib"), &missing_err);
    printf("missing file: library %s, error %s\n", missing ? "made" : "null", missing_err ? "set" : "none");

    // Load it again: buffers and blobs come and go, which also exercises their release.
    for (int i = 0; i < 20; i++) {
        NS::AutoreleasePool* p = NS::AutoreleasePool::alloc()->init();
        MTL::Buffer*         tmp = dev->newBuffer(1 << 20, MTL::ResourceStorageModeShared);
        MTL::Library*        again = dev->newLibrary(str(argv[1]), &err);
        if (!again || !tmp) printf("reload %d failed\n", i);
        if (again) again->release();
        if (tmp) tmp->release();
        p->release();
    }
    printf("reloaded 20 times with 1 MiB buffers made and freed\n");
    pool->release();
    return 0;
}
