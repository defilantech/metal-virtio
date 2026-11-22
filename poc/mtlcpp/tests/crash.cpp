// Crash isolation: commits a command buffer with an encoder still open, which Metal treats as a
// fatal error (natively this process aborts). In the guest the executor process for this context
// is what aborts: the next call that waits for the host gets an error, the program carries on, and
// the host keeps serving every other guest. check.sh runs a normal program right after to show it.
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <cstdio>

int main() {
    MTL::Device*        dev = MTL::CreateSystemDefaultDevice();
    MTL::CommandQueue*  q = dev->newCommandQueue();
    MTL::CommandBuffer* cb = q->commandBuffer();
    cb->computeCommandEncoder();  // left open
    printf("committing with an encoder open\n");
    fflush(stdout);
    cb->commit();
    cb->waitUntilCompleted();
    unsigned long n = (unsigned long)dev->maxThreadgroupMemoryLength();  // needs the executor
    printf("after the fatal call: the program is still running; the device answers %lu\n", n);
    return 0;
}
