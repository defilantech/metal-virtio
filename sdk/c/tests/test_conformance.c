/*
 * test_conformance.c - On-device guest conformance test for libmetal_virtio
 *
 * Run inside a Linux VM/container with /dev/dri/renderD128 attached:
 *   ./test_conformance [--metallib /path/to/kernels.metallib]
 */
#include "metal_virtio.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK_OK(expr) do { \
    mv_status _st = (expr); \
    if (_st != MV_OK) { \
        fprintf(stderr, "FAIL %s:%d: %s -> %s (%s)\n", __FILE__, __LINE__, #expr, \
                mv_status_string(_st), mv_last_error()); \
        return 1; \
    } \
} while (0)

#define CHECK(cond, ...) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
        fprintf(stderr, __VA_ARGS__); \
        fprintf(stderr, "\n"); \
        return 1; \
    } \
} while (0)

static const char kTestMSL[] =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "constant int SCALE [[function_constant(0)]];\n"
    "kernel void vadd_scale(device const float* a [[buffer(0)]],\n"
    "                       device const float* b [[buffer(1)]],\n"
    "                       device float* out [[buffer(2)]],\n"
    "                       constant uint& n [[buffer(3)]],\n"
    "                       threadgroup float* scratch [[threadgroup(0)]],\n"
    "                       uint gid [[thread_position_in_grid]],\n"
    "                       uint lid [[thread_position_in_threadgroup]]) {\n"
    "    if (gid < n) {\n"
    "        scratch[lid] = (a[gid] + b[gid]) * float(SCALE);\n"
    "        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "        out[gid] = scratch[lid];\n"
    "    }\n"
    "}\n";

static int test_optional_metallib(mv_device* dev, const char* path) {
    FILE* f = fopen(path, "rb");
    CHECK(f != NULL, "cannot open metallib %s", path);
    CHECK(fseek(f, 0, SEEK_END) == 0, "fseek failed");
    long sz = ftell(f);
    CHECK(sz > 0, "empty metallib %s", path);
    rewind(f);
    uint8_t* buf = (uint8_t*)malloc((size_t)sz);
    CHECK(buf != NULL, "malloc failed");
    CHECK(fread(buf, 1, (size_t)sz, f) == (size_t)sz, "fread failed");
    fclose(f);

    mv_library* lib = NULL;
    CHECK_OK(mv_library_new_with_data(dev, buf, (size_t)sz, &lib));
    free(buf);

    size_t names_len = 0;
    CHECK_OK(mv_library_get_function_names(lib, NULL, 0, &names_len));
    CHECK(names_len > 0, "metallib reported zero function names");
    char* names = (char*)calloc(1, names_len + 1u);
    CHECK(names != NULL, "calloc failed");
    CHECK_OK(mv_library_get_function_names(lib, names, names_len, &names_len));
    printf("AOT metallib loaded (%s): first function '%s' (%zu bytes of names)\n",
           path, names, names_len);
    free(names);
    mv_library_release(lib);
    return 0;
}

int main(int argc, char** argv) {
    const char* metallib_path = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--metallib") == 0 && i + 1 < argc) {
            metallib_path = argv[++i];
        }
    }

    mv_device* dev = NULL;
    CHECK_OK(mv_device_open(NULL, &dev));

    mv_device_caps caps;
    CHECK_OK(mv_device_get_caps(dev, &caps));
    printf("device: %s | proto v%u | page=%u | shm=%llu MiB | maxbuf=%llu GiB | metal3=%u metal4=%u\n",
           caps.name, caps.protocol_version, caps.host_page_size,
           (unsigned long long)(caps.shm_size >> 20),
           (unsigned long long)(caps.max_buffer_length >> 30),
           caps.supports_metal3, caps.supports_metal4);

    if (metallib_path) {
        if (test_optional_metallib(dev, metallib_path) != 0) {
            mv_device_close(dev);
            return 1;
        }
    }

    /* Compile MSL library + specialize function constant */
    mv_library* lib = NULL;
    CHECK_OK(mv_library_new_with_source(dev, kTestMSL, strlen(kTestMSL), NULL, &lib));

    mv_function_constant fc = { 0u, MV_CONST_INT, 3u };
    mv_function* fn = NULL;
    CHECK_OK(mv_function_new(lib, "vadd_scale", &fc, 1u, &fn));

    mv_pipeline* pipe = NULL;
    CHECK_OK(mv_pipeline_new(dev, fn, &pipe));
    mv_pipeline_info pinfo;
    CHECK_OK(mv_pipeline_get_info(pipe, &pinfo));
    printf("pipeline vadd_scale: max_threads=%u exec_width=%u\n",
           pinfo.max_total_threads_per_threadgroup, pinfo.thread_execution_width);

    /* Allocate Tier-1 shared input A, Tier-2 private input B and Tier-2 private output C */
    const uint32_t n = 1u << 18; /* 262,144 floats = 1 MiB */
    const uint64_t bytes = (uint64_t)n * sizeof(float);

    mv_buffer* buf_a = NULL;
    mv_buffer* buf_b = NULL;
    mv_buffer* buf_c = NULL;
    CHECK_OK(mv_buffer_new(dev, bytes, MV_BUFFER_TIER1_SHARED, &buf_a));
    CHECK_OK(mv_buffer_new(dev, bytes, MV_BUFFER_TIER2_PRIVATE, &buf_b));
    CHECK_OK(mv_buffer_new(dev, bytes, MV_BUFFER_TIER2_PRIVATE, &buf_c));
    CHECK(mv_buffer_contents(buf_a) != NULL, "Tier-1 buffer should have CPU mapping");
    CHECK(mv_buffer_contents(buf_b) == NULL, "Tier-2 buffer must not map into PCI BAR");

    float* host_b = (float*)malloc((size_t)bytes);
    float* host_c = (float*)calloc(1, (size_t)bytes);
    CHECK(host_b && host_c, "host malloc failed");
    float* mapped_a = (float*)mv_buffer_contents(buf_a);
    for (uint32_t i = 0; i < n; i++) {
        mapped_a[i] = (float)i;
        host_b[i] = 2.5f;
    }
    /* Stream input B into Tier-2 private buffer via staging ring */
    CHECK_OK(mv_buffer_write(buf_b, 0, host_b, bytes));

    mv_command_queue* q = NULL;
    mv_shared_event* ev = NULL;
    CHECK_OK(mv_command_queue_new(dev, &q));
    CHECK_OK(mv_shared_event_new(dev, &ev));

    /* Compute dispatch reading Tier-1 A + Tier-2 B and writing Tier-2 C, plus shared event signal */
    mv_command_buffer* cb = NULL;
    CHECK_OK(mv_command_buffer_new(q, &cb));
    mv_compute_encoder* enc = NULL;
    CHECK_OK(mv_compute_encoder_new(cb, MV_DISPATCH_SERIAL, &enc));
    CHECK_OK(mv_compute_encoder_set_pipeline(enc, pipe));
    CHECK_OK(mv_compute_encoder_set_buffer(enc, buf_a, 0, 0));
    CHECK_OK(mv_compute_encoder_set_buffer(enc, buf_b, 0, 1));
    CHECK_OK(mv_compute_encoder_set_buffer(enc, buf_c, 0, 2));
    CHECK_OK(mv_compute_encoder_set_bytes(enc, &n, sizeof n, 3));
    CHECK_OK(mv_compute_encoder_set_threadgroup_memory_length(enc, 256u * sizeof(float), 0));
    mv_size tg = { n / 256u, 1u, 1u };
    mv_size tptg = { 256u, 1u, 1u };
    CHECK_OK(mv_compute_encoder_dispatch_threadgroups(enc, tg, tptg));
    CHECK_OK(mv_compute_encoder_memory_barrier_buffers(enc));
    CHECK_OK(mv_compute_encoder_end(enc));
    mv_compute_encoder_release(enc);

    CHECK_OK(mv_command_buffer_encode_signal_event(cb, ev, 42u));
    CHECK_OK(mv_command_buffer_commit(cb));
    CHECK_OK(mv_command_buffer_wait_until_completed(cb));
    CHECK_OK(mv_shared_event_wait(ev, 42u, 2000u));
    mv_command_buffer_release(cb);

    /* Stream output C back from Tier-2 private buffer and verify bit-exact results */
    CHECK_OK(mv_buffer_read(buf_c, 0, host_c, bytes));
    for (uint32_t i = 0; i < n; i++) {
        float expected = ((float)i + 2.5f) * 3.0f;
        CHECK(host_c[i] == expected, "mismatch at %u: got %f expected %f", i, host_c[i], expected);
    }

    /* Error path check: invalid MSL returns MV_ERR_COMPILE with diagnostic message */
    mv_library* bad_lib = NULL;
    mv_status bad_st = mv_library_new_with_source(dev, "kernel void broken( { }", 23, NULL, &bad_lib);
    CHECK(bad_st == MV_ERR_COMPILE && bad_lib == NULL, "expected MV_ERR_COMPILE for broken MSL");
    CHECK(mv_last_error()[0] != '\0', "expected non-empty mv_last_error()");

    free(host_b);
    free(host_c);
    mv_shared_event_release(ev);
    mv_command_queue_release(q);
    mv_buffer_release(buf_a);
    mv_buffer_release(buf_b);
    mv_buffer_release(buf_c);
    mv_pipeline_release(pipe);
    mv_function_release(fn);
    mv_library_release(lib);
    mv_device_close(dev);

    printf("test_conformance: ALL CHECKS PASSED\n");
    return 0;
}
