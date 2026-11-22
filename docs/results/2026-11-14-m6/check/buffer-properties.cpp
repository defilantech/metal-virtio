#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>
#include <cstdio>
int main() {
    MTL::Device* dev = MTL::CreateSystemDefaultDevice();
    for (unsigned long n : {1ul, 100ul, 4096ul, 16384ul, 16385ul, 100000ul, 1048576ul, 3000000ul}) {
        for (auto opt : {MTL::ResourceStorageModeShared, MTL::ResourceStorageModePrivate}) {
            MTL::Buffer* b = dev->newBuffer(n, opt);
            printf("%-8lu %-7s length %-8lu allocatedSize %-8lu heap %d\n", n, opt == MTL::ResourceStorageModeShared ? "shared" : "private",
                   (unsigned long)b->length(), (unsigned long)b->allocatedSize(), b->heap() != nullptr);
            b->release();
        }
    }
}
