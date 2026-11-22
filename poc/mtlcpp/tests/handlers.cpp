// metal-cpp conformance program for blocks: completion and scheduled handlers, asynchronous
// library and pipeline compilation, and shared-event notifications. The same source builds
// natively on macOS and in the Linux guest, and the two outputs must be identical.
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <thread>

static const char* kSource = R"(
#include <metal_stdlib>
using namespace metal;
kernel void add1(device uint* x [[buffer(0)]], uint i [[thread_position_in_grid]]) { x[i] += 1u; }
)";

static NS::String* str(const char* s) { return NS::String::string(s, NS::UTF8StringEncoding); }

// Waits for a handler to signal, with a timeout so a lost callback fails instead of hanging.
struct Signal {
    std::mutex              mu;
    std::condition_variable cv;
    bool                    done = false;
    void                    set() {
        std::lock_guard<std::mutex> g(mu);
        done = true;
        cv.notify_all();
    }
    bool wait() {
        std::unique_lock<std::mutex> g(mu);
        return cv.wait_for(g, std::chrono::seconds(10), [&] { return done; });
    }
};

int main() {
    NS::AutoreleasePool* pool = NS::AutoreleasePool::alloc()->init();
    MTL::Device*         dev = MTL::CreateSystemDefaultDevice();
    MTL::CommandQueue*   q = dev->newCommandQueue();
    NS::Error*           err = nullptr;
    MTL::Library*        lib = dev->newLibrary(str(kSource), nullptr, &err);
    MTL::Function*       fn = lib->newFunction(str("add1"));
    MTL::ComputePipelineState* pso = dev->newComputePipelineState(fn, &err);
    MTL::Buffer*               buf = dev->newBuffer(1024 * sizeof(uint32_t), MTL::ResourceStorageModeShared);
    memset(buf->contents(), 0, 1024 * sizeof(uint32_t));

    {  // completed and scheduled handlers run by the time waitUntilCompleted returns
        MTL::CommandBuffer*         cb = q->commandBuffer();
        std::atomic<int>            scheduled{0}, completed{0};
        std::atomic<unsigned long>  status_in_handler{99};
        std::atomic<bool>           same_cb{false};
        MTL::ComputeCommandEncoder* enc = cb->computeCommandEncoder();
        enc->setComputePipelineState(pso);
        enc->setBuffer(buf, 0, 0);
        enc->dispatchThreads(MTL::Size(1024, 1, 1), MTL::Size(64, 1, 1));
        enc->endEncoding();
        cb->addScheduledHandler([&](MTL::CommandBuffer*) { scheduled++; });
        cb->addCompletedHandler([&](MTL::CommandBuffer* c) {
            status_in_handler = (unsigned long)c->status();
            same_cb = c == cb;
            completed++;
        });
        cb->commit();
        cb->waitUntilCompleted();
        printf("scheduled handler ran: %d, completed handler ran: %d\n", scheduled.load(), completed.load());
        printf("status seen in the handler: %lu, handler got the same command buffer: %d\n", status_in_handler.load(),
               (int)same_cb.load());
        printf("kernel result: %u\n", ((uint32_t*)buf->contents())[1023]);
    }
    {  // many command buffers, one handler each
        const int        N = 50;
        std::atomic<int> count{0};
        for (int i = 0; i < N; i++) {
            NS::AutoreleasePool*        p = NS::AutoreleasePool::alloc()->init();
            MTL::CommandBuffer*         cb = q->commandBuffer();
            MTL::ComputeCommandEncoder* enc = cb->computeCommandEncoder();
            enc->setComputePipelineState(pso);
            enc->setBuffer(buf, 0, 0);
            enc->dispatchThreads(MTL::Size(1024, 1, 1), MTL::Size(64, 1, 1));
            enc->endEncoding();
            cb->addCompletedHandler([&](MTL::CommandBuffer*) { count++; });
            cb->commit();
            if (i == N - 1) cb->waitUntilCompleted();
            p->release();
        }
        // Handlers of earlier command buffers can still be in flight; wait for them by time.
        for (int t = 0; t < 1000 && count.load() < N; t++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
        printf("%d command buffers, completed handlers: %d, kernel result: %u\n", N, count.load(), ((uint32_t*)buf->contents())[0]);
    }
    {  // asynchronous library compile: the handler gets the library and keeps it
        Signal        s;
        MTL::Library* got = nullptr;
        bool          had_error = true;
        dev->newLibrary(str(kSource), nullptr, [&](MTL::Library* l, NS::Error* e) {
            if (l) got = l->retain();
            had_error = e != nullptr;
            s.set();
        });
        bool ok = s.wait();
        printf("async library: handler ran %d, library %s, error %s", (int)ok, got ? "made" : "null", had_error ? "set" : "none");
        if (got) {
            MTL::Function* f = got->newFunction(str("add1"));
            printf(", function %s", f ? f->name()->utf8String() : "missing");
            if (f) f->release();
            got->release();
        }
        printf("\n");
    }
    {  // asynchronous compile that fails: no library, an error with a code
        Signal s;
        bool   made = true;
        long   code = 0;
        dev->newLibrary(str("kernel void broken( {"), nullptr, [&](MTL::Library* l, NS::Error* e) {
            made = l != nullptr;
            code = e ? (long)e->code() : 0;
            s.set();
        });
        bool ok = s.wait();
        printf("async bad library: handler ran %d, library %s, error code %ld\n", (int)ok, made ? "made" : "null", code);
    }
    {  // asynchronous pipeline
        Signal                     s;
        MTL::ComputePipelineState* got = nullptr;
        dev->newComputePipelineState(fn, [&](MTL::ComputePipelineState* p, NS::Error*) {
            if (p) got = p->retain();
            s.set();
        });
        bool ok = s.wait();
        printf("async pipeline: handler ran %d, pipeline %s, execution width %lu\n", (int)ok, got ? "made" : "null",
               got ? (unsigned long)got->threadExecutionWidth() : 0ul);
        if (got) got->release();
    }
    {  // shared event notification
        Signal                    s;
        uint64_t                  value = 0;
        MTL::SharedEvent*         ev = dev->newSharedEvent();
        MTL::SharedEventListener* listener = MTL::SharedEventListener::alloc()->init();
        ev->notifyListener(listener, 7, [&](MTL::SharedEvent* e, uint64_t v) {
            value = v;
            (void)e;
            s.set();
        });
        MTL::CommandBuffer* cb = q->commandBuffer();
        cb->encodeSignalEvent(ev, 7);
        cb->commit();
        bool ok = s.wait();
        printf("shared event: handler ran %d, value %llu, signaled value %llu\n", (int)ok, (unsigned long long)value,
               (unsigned long long)ev->signaledValue());
        listener->release();
        ev->release();
    }
    pool->release();
    return 0;
}
