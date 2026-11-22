// metal-cpp conformance program for threads: one thread blocked in a host call (a shared-event wait,
// waitUntilCompleted) while another thread, or a completion handler, does what releases it; and
// several threads encoding at once. The same source builds natively and in the guest; the two
// outputs must be identical. (Before each guest thread had its own channel, the first three cases
// deadlocked until their timeouts.)
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <memory>
#include <thread>
#include <vector>

using Clock = std::chrono::steady_clock;

static const char* kSource = R"(
#include <metal_stdlib>
using namespace metal;
kernel void add1(device uint* x [[buffer(0)]], uint i [[thread_position_in_grid]]) { x[i] += 1u; }
)";

static NS::String* str(const char* s) { return NS::String::string(s, NS::UTF8StringEncoding); }

static double seconds_since(Clock::time_point t0) { return std::chrono::duration<double>(Clock::now() - t0).count(); }

int main() {
    NS::AutoreleasePool*       pool = NS::AutoreleasePool::alloc()->init();
    MTL::Device*               dev = MTL::CreateSystemDefaultDevice();
    NS::Error*                 err = nullptr;
    MTL::Library*              lib = dev->newLibrary(str(kSource), nullptr, &err);
    MTL::Function*             fn = lib->newFunction(str("add1"));
    MTL::ComputePipelineState* pso = dev->newComputePipelineState(fn, &err);
    MTL::CommandQueue*         q = dev->newCommandQueue();

    {  // a wait on a shared event, released by another thread's CPU signal
        MTL::SharedEvent* ev = dev->newSharedEvent();
        bool              signaled = false;
        double            waited = 0;
        std::thread       waiter([&] {
            auto t0 = Clock::now();
            signaled = ev->waitUntilSignaledValue(1, 10000);
            waited = seconds_since(t0);
        });
        std::this_thread::sleep_for(std::chrono::milliseconds(200));
        ev->setSignaledValue(1);
        waiter.join();
        printf("event wait released by another thread: %d, before the 10 s timeout: %d\n", (int)signaled, (int)(waited < 5));
        ev->release();
    }
    {  // waitUntilCompleted on a command buffer gated by a shared event another thread signals
        MTL::SharedEvent* gate = dev->newSharedEvent();
        MTL::Buffer*      buf = dev->newBuffer(256 * 4, MTL::ResourceStorageModeShared);
        memset(buf->contents(), 0, 256 * 4);
        unsigned long status = 0;
        double        waited = 0;
        std::thread   waiter([&] {
            NS::AutoreleasePool*        p = NS::AutoreleasePool::alloc()->init();
            MTL::CommandBuffer*         cb = q->commandBuffer();
            cb->encodeWait(gate, 5);
            MTL::ComputeCommandEncoder* e = cb->computeCommandEncoder();
            e->setComputePipelineState(pso);
            e->setBuffer(buf, 0, 0);
            e->dispatchThreads(MTL::Size(256, 1, 1), MTL::Size(64, 1, 1));
            e->endEncoding();
            auto t0 = Clock::now();
            cb->commit();
            cb->waitUntilCompleted();
            waited = seconds_since(t0);
            status = (unsigned long)cb->status();
            p->release();
        });
        std::this_thread::sleep_for(std::chrono::milliseconds(200));
        gate->setSignaledValue(5);
        waiter.join();
        printf("waitUntilCompleted released by another thread's signal: status %lu, result %u, waited under 5 s: %d\n", status,
               ((uint32_t*)buf->contents())[255], (int)(waited < 5));
        buf->release();
        gate->release();
    }
    {  // the main thread waits on an event that a completion handler signals
        MTL::SharedEvent*   ev = dev->newSharedEvent();
        MTL::CommandBuffer* cb = q->commandBuffer();
        cb->addCompletedHandler([ev](MTL::CommandBuffer*) { ev->setSignaledValue(1); });
        cb->commit();
        auto t0 = Clock::now();
        bool signaled = ev->waitUntilSignaledValue(1, 10000);
        printf("event signaled from a completion handler: %d, before the timeout: %d\n", (int)signaled, (int)(seconds_since(t0) < 5));
        ev->release();
    }
    {  // handlers whose captured state calls into Metal when it is freed (MLX's do: they hold its
       // buffers), while this thread keeps adding handlers. The guest once freed a finished
       // handler while holding the lock that adding one takes, and deadlocked about once in 30 MLX runs.
        struct Holder {
            MTL::Buffer* b;
            explicit Holder(MTL::Buffer* buf) : b(buf) {}
            Holder(const Holder&) = delete;
            ~Holder() { b->release(); }
        };
        const int         N = 2000;
        std::atomic<int>  ran{0};
        MTL::SharedEvent* last = dev->newSharedEvent();
        for (int i = 0; i < N; i++) {
            NS::AutoreleasePool* p = NS::AutoreleasePool::alloc()->init();
            auto                 h = std::make_shared<Holder>(dev->newBuffer(64, MTL::ResourceStorageModeShared));
            MTL::CommandBuffer*  cb = q->commandBuffer();
            cb->addCompletedHandler([h, &ran](MTL::CommandBuffer*) { ran++; });  // the block holds the last reference
            if (i == N - 1) cb->encodeSignalEvent(last, 1);
            cb->commit();
            p->release();
        }
        bool finished = last->waitUntilSignaledValue(1, 30000);
        for (int k = 0; k < 300 && ran.load() < N; k++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
        printf("%d handlers that free Metal objects, added while others finish: all finished %d, all ran %d\n", N,
               (int)finished, (int)(ran.load() == N));
        last->release();
    }
    {  // a handler that captures a retaining pointer: copying the handler retains (a Metal call), and
       // freeing it releases. The guest once copied handlers while holding its own lock.
        MTL::Buffer*               buf = dev->newBuffer(64, MTL::ResourceStorageModeShared);
        NS::SharedPtr<MTL::Buffer> held = NS::RetainPtr(buf);
        std::atomic<unsigned long> seen{0};
        MTL::CommandBuffer*        cb = q->commandBuffer();
        cb->addCompletedHandler([held, &seen](MTL::CommandBuffer*) { seen = held->length(); });
        cb->commit();
        cb->waitUntilCompleted();
        held.reset();
        printf("handler holding an NS::SharedPtr ran: length %lu\n", seen.load());
        buf->release();
    }
    {  // four threads, each with its own queue and buffer, 50 command buffers each, at once
        const int                  T = 4, N = 50;
        std::vector<MTL::Buffer*>  bufs;
        for (int t = 0; t < T; t++) {
            bufs.push_back(dev->newBuffer(1024 * 4, MTL::ResourceStorageModeShared));
            memset(bufs.back()->contents(), 0, 1024 * 4);
        }
        std::atomic<int>         failed{0};
        std::vector<std::thread> threads;
        for (int t = 0; t < T; t++) {
            threads.emplace_back([&, t] {
                MTL::CommandQueue* tq = dev->newCommandQueue();
                for (int i = 0; i < N; i++) {
                    NS::AutoreleasePool*        p = NS::AutoreleasePool::alloc()->init();
                    MTL::CommandBuffer*         cb = tq->commandBuffer();
                    MTL::ComputeCommandEncoder* e = cb->computeCommandEncoder();
                    e->setComputePipelineState(pso);
                    e->setBuffer(bufs[t], 0, 0);
                    e->dispatchThreads(MTL::Size(1024, 1, 1), MTL::Size(64, 1, 1));
                    e->endEncoding();
                    cb->commit();
                    cb->waitUntilCompleted();
                    if (cb->status() != MTL::CommandBufferStatusCompleted) failed++;
                    p->release();
                }
                tq->release();
            });
        }
        for (auto& th : threads) th.join();
        printf("%d threads x %d command buffers: failed %d, results", T, N, failed.load());
        for (int t = 0; t < T; t++) printf(" %u", ((uint32_t*)bufs[t]->contents())[1023]);
        printf("\n");
        for (auto* b : bufs) b->release();
    }
    pool->release();
    return 0;
}
