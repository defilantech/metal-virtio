// Controlled A/B experiment for metal-virtio#6:
// Compares Metal compute read latency/bandwidth over a 16 GiB buffer under host memory pressure:
//   unpinned: shm_open + mmap + newBufferWithBytesNoCopy (current mvgpu-host weight blob path)
//   mlock:    shm_open + mmap + mlock + newBufferWithBytesNoCopy
//   native:   newBufferWithLength:options:MTLResourceStorageModeShared
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <mach/vm_statistics.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

typedef struct {
    uint64_t compressions, decompressions, swapins, swapouts, wired;
} VMStats;

static VMStats get_vm_stats(void) {
    vm_statistics64_data_t st;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    VMStats out = {0};
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&st, &cnt) == KERN_SUCCESS) {
        out.compressions = st.compressions;
        out.decompressions = st.decompressions;
        out.swapins = st.swapins;
        out.swapouts = st.swapouts;
        out.wired = st.wire_count;
    }
    return out;
}

static const char* kShader =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void sum_weights(device const uint4* w [[buffer(0)]],\n"
    "                        device uint* out [[buffer(1)]],\n"
    "                        constant uint& stride [[buffer(2)]],\n"
    "                        uint gid [[thread_position_in_grid]]) {\n"
    "    uint4 acc = uint4(0);\n"
    "    uint base = gid * stride;\n"
    "    for (uint i = 0; i < stride; i++) acc ^= w[base + i];\n"
    "    out[gid] = acc.x ^ acc.y ^ acc.z ^ acc.w;\n"
    "}\n";

int main(int argc, char** argv) {
    @autoreleasepool {
        if (argc < 4) {
            fprintf(stderr, "usage: %s <unpinned|mlock|native> <weight_gib> <hog_gib>\n", argv[0]);
            return 2;
        }
        const char* mode = argv[1];
        size_t weight_gib = strtoull(argv[2], NULL, 10);
        size_t hog_gib = strtoull(argv[3], NULL, 10);
        size_t bytes = weight_gib << 30;

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        NSError* err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:@(kShader) options:nil error:&err];
        id<MTLFunction> fn = [lib newFunctionWithName:@"sum_weights"];
        id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
        id<MTLCommandQueue> q = [dev newCommandQueue];

        uint32_t threads = 1u << 18; // 262,144 threads
        uint32_t stride = (uint32_t)((bytes / 16) / threads);
        id<MTLBuffer> outBuf = [dev newBufferWithLength:threads * 4 options:MTLResourceStorageModeShared];

        int fd = -1;
        void* raw = NULL;
        id<MTLBuffer> wBuf = nil;

        if (strcmp(mode, "native") == 0) {
            wBuf = [dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
            raw = wBuf.contents;
        } else {
            char name[64];
            snprintf(name, sizeof name, "/mvgpu_exp_%d", getpid());
            fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
            shm_unlink(name);
            if (fd < 0 || ftruncate(fd, (off_t)bytes) != 0) { perror("shm"); return 1; }
            raw = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
            if (raw == MAP_FAILED) { perror("mmap"); return 1; }
            if (strcmp(mode, "mlock") == 0) {
                if (mlock(raw, bytes) != 0) { perror("mlock"); return 1; }
            }
            wBuf = [dev newBufferWithBytesNoCopy:raw length:bytes options:MTLResourceStorageModeShared deallocator:nil];
        }
        if (!wBuf) { fprintf(stderr, "buffer alloc failed\n"); return 1; }

        // Fill with incompressible data (like quantized LLM weights)
        uint64_t* p64 = (uint64_t*)raw;
        uint64_t x = 0x9E3779B97F4A7C15ULL;
        for (size_t i = 0; i < bytes / 8; i++) {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17;
            p64[i] = x;
        }

        double (^run_pass)(void) = ^double(void) {
            double t0 = now_ms();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            [enc setComputePipelineState:pso];
            [enc setBuffer:wBuf offset:0 atIndex:0];
            [enc setBuffer:outBuf offset:0 atIndex:1];
            [enc setBytes:&stride length:sizeof stride atIndex:2];
            [enc dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return now_ms() - t0;
        };

        // Warmup + idle baseline
        (void)run_pass();
        double idle_ms = run_pass();
        double idle_gbs = (double)bytes / (idle_ms * 1e6);

        // Apply memory pressure with /tmp/hog
        VMStats vm0 = get_vm_stats();
        pid_t hog = fork();
        if (hog == 0) {
            char gbuf[32];
            snprintf(gbuf, sizeof gbuf, "%zu", hog_gib);
            execl("/tmp/hog", "hog", gbuf, "25", (char*)NULL);
            _exit(127);
        }
        // Wait for hog to finish filling + 1 pass (~8s for 90GiB)
        sleep(12);

        VMStats vm_pre = get_vm_stats();
        double pass_ms[5];
        for (int i = 0; i < 5; i++) {
            pass_ms[i] = run_pass();
            usleep(500000); // 0.5s between passes while hog keeps pressing
        }
        VMStats vm_post = get_vm_stats();

        kill(hog, SIGTERM);
        waitpid(hog, NULL, 0);

        printf("mode=%-8s idle=%.1fms (%.1f GB/s) | under_pressure: %.1f %.1f %.1f %.1f %.1f ms (pass0=%.1f GB/s, best=%.1f GB/s) | hog_comp=%llu pass_decomp=%llu pass_swapin=%llu\n",
               mode, idle_ms, idle_gbs,
               pass_ms[0], pass_ms[1], pass_ms[2], pass_ms[3], pass_ms[4],
               (double)bytes / (pass_ms[0] * 1e6),
               (double)bytes / (fmin(pass_ms[0], fmin(pass_ms[1], fmin(pass_ms[2], fmin(pass_ms[3], pass_ms[4])))) * 1e6),
               (unsigned long long)(vm_pre.compressions - vm0.compressions),
               (unsigned long long)(vm_post.decompressions - vm_pre.decompressions),
               (unsigned long long)(vm_post.swapins - vm_pre.swapins));

        wBuf = nil;
        if (fd >= 0) {
            if (strcmp(mode, "mlock") == 0) munlock(raw, bytes);
            munmap(raw, bytes);
            close(fd);
        }
    }
    return 0;
}
