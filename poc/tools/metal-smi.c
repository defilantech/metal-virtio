/* metal-smi: zero-dependency GPU inspection, health-check, and latency tool for Linux VMs,
 * Apple Containers (--gpus), and Kubernetes pods running on metal-virtio.
 *
 * Build (Linux arm64):
 *   cc -O2 -Wall -Wextra -Werror -I../mtlv metal-smi.c -o metal-smi
 *
 * Usage:
 *   metal-smi                 Human-readable device summary
 *   metal-smi --json          Machine-readable JSON (for K8s probes, LLMKube, CI)
 *   metal-smi --check         Exit 0 if Metal virtio-gpu is healthy, nonzero otherwise
 *   metal-smi --bench         Measure 100 query round trips (min / p50 / p95 / max us)
 *   metal-smi --node <path>   Override render node (default: $MTLV_RENDER_NODE or /dev/dri/renderD128)
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include <drm/drm.h>
#include <drm/virtgpu_drm.h>

#include "mtlv_proto.h"

static double now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1e6 + (double)ts.tv_nsec / 1e3;
}

static int cmp_double(const void* a, const void* b) {
    double x = *(const double*)a, y = *(const double*)b;
    return (x > y) - (x < y);
}

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static bool parse_quota_token(const char* hex, uint8_t out[32]) {
    if (!hex || strlen(hex) != 64) return false;
    bool nonzero = false;
    for (int i = 0; i < 32; i++) {
        int hi = hex_nibble(hex[i * 2]);
        int lo = hex_nibble(hex[i * 2 + 1]);
        if (hi < 0 || lo < 0) return false;
        out[i] = (uint8_t)((hi << 4) | lo);
        if (out[i]) nonzero = true;
    }
    return nonzero;
}

static int64_t getparam(int fd, uint64_t param) {
    int                         val = 0;
    struct drm_virtgpu_getparam gp;
    memset(&gp, 0, sizeof gp);
    gp.param = param;
    gp.value = (uintptr_t)&val;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_GETPARAM, &gp)) return -errno;
    return val;
}

typedef struct {
    uint32_t bo;
    uint32_t res;
    void*    map;
    size_t   size;
} Blob;

static int blob_create(int fd, size_t size, uint64_t blob_id, size_t page_size, Blob* out) {
    memset(out, 0, sizeof *out);
    size_t aligned = ((size ? size : 1) + page_size - 1) / page_size * page_size;
    struct drm_virtgpu_resource_create_blob rc;
    memset(&rc, 0, sizeof rc);
    rc.blob_mem = VIRTGPU_BLOB_MEM_HOST3D;
    rc.blob_flags = VIRTGPU_BLOB_FLAG_USE_MAPPABLE;
    rc.size = aligned;
    rc.blob_id = blob_id;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB, &rc)) return -errno;
    out->bo = rc.bo_handle;
    out->res = rc.res_handle;
    out->size = aligned;

    struct drm_virtgpu_map m;
    memset(&m, 0, sizeof m);
    m.handle = out->bo;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_MAP, &m)) {
        int                  e = errno;
        struct drm_gem_close gc = {out->bo, 0};
        ioctl(fd, DRM_IOCTL_GEM_CLOSE, &gc);
        memset(out, 0, sizeof *out);
        return -e;
    }
    void* p = mmap(NULL, aligned, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)m.offset);
    if (p == MAP_FAILED) {
        int                  e = errno;
        struct drm_gem_close gc = {out->bo, 0};
        ioctl(fd, DRM_IOCTL_GEM_CLOSE, &gc);
        memset(out, 0, sizeof *out);
        return -e;
    }
    out->map = p;
    return 0;
}

static void blob_free(int fd, Blob* b) {
    if (b->map) munmap(b->map, b->size);
    if (b->bo) {
        struct drm_gem_close gc = {b->bo, 0};
        ioctl(fd, DRM_IOCTL_GEM_CLOSE, &gc);
    }
    memset(b, 0, sizeof *b);
}

static int run_query(int fd, const Blob* reply, const void* cmd, uint32_t cmd_len, uint32_t seq, uint8_t* out,
                     size_t out_cap, size_t* out_len) {
    struct drm_virtgpu_execbuffer eb;
    memset(&eb, 0, sizeof eb);
    eb.flags = VIRTGPU_EXECBUF_FENCE_FD_OUT | VIRTGPU_EXECBUF_RING_IDX;
    eb.size = cmd_len;
    eb.command = (uintptr_t)cmd;
    eb.fence_fd = -1;
    eb.ring_idx = MTLV_RING_QUERY;
    while (ioctl(fd, DRM_IOCTL_VIRTGPU_EXECBUFFER, &eb)) {
        if (errno != EINTR && errno != EAGAIN) return -errno;
    }
    struct pollfd p = {eb.fence_fd, POLLIN, 0};
    while (poll(&p, 1, -1) < 0) {
        if (errno != EINTR) {
            close(eb.fence_fd);
            return -errno;
        }
    }
    close(eb.fence_fd);
    const struct mtlv_reply* h = (const struct mtlv_reply*)reply->map;
    if (h->seq != seq) return -EPROTO;
    if (h->err != 0) return -EIO;
    uint32_t n = h->len <= reply->size - sizeof *h ? h->len : 0;
    if (out && out_cap) {
        size_t copy = n < out_cap ? n : out_cap;
        memcpy(out, (const uint8_t*)reply->map + sizeof *h, copy);
        if (out_len) *out_len = copy;
    }
    return 0;
}

static void print_json_escaped(const char* s) {
    putchar('"');
    for (; *s; s++) {
        unsigned char c = (unsigned char)*s;
        if (c == '"' || c == '\\') printf("\\%c", c);
        else if (c < 0x20) printf("\\u%04x", c);
        else putchar(c);
    }
    putchar('"');
}

static void usage(FILE* f) {
    fprintf(f,
            "Usage: metal-smi [--json] [--check] [--bench] [--node <path>]\n"
            "  --json         Emit JSON output (for probes, automation, CI)\n"
            "  --check        Exit 0 if metal-virtio device is healthy, nonzero otherwise\n"
            "  --bench        Run 100 query round trips and report min/p50/p95/max us\n"
            "  --node <path>  Render node path (default: $MTLV_RENDER_NODE or /dev/dri/renderD128)\n");
}

int main(int argc, char** argv) {
    const char* node = getenv("MTLV_RENDER_NODE");
    if (!node || !node[0]) node = "/dev/dri/renderD128";
    bool json = false, check_only = false, bench = false;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--json") == 0) json = true;
        else if (strcmp(argv[i], "--check") == 0) check_only = true;
        else if (strcmp(argv[i], "--bench") == 0) bench = true;
        else if (strcmp(argv[i], "--node") == 0 && i + 1 < argc) node = argv[++i];
        else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            usage(stdout);
            return 0;
        } else {
            fprintf(stderr, "metal-smi: unknown argument '%s'\n", argv[i]);
            usage(stderr);
            return 2;
        }
    }

    int fd = open(node, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        if (!check_only) fprintf(stderr, "metal-smi: cannot open %s: %s\n", node, strerror(errno));
        return 1;
    }

    int64_t has_blob = getparam(fd, VIRTGPU_PARAM_RESOURCE_BLOB);
    int64_t has_ctx = getparam(fd, VIRTGPU_PARAM_CONTEXT_INIT);
    if (has_blob <= 0 || has_ctx <= 0) {
        if (!check_only) {
            fprintf(stderr, "metal-smi: %s lacks required virtio-gpu features (blob=%lld ctx_init=%lld)\n",
                    node, (long long)has_blob, (long long)has_ctx);
        }
        close(fd);
        return 1;
    }

    struct mtlv_caps caps;
    memset(&caps, 0, sizeof caps);
    struct drm_virtgpu_get_caps gc;
    memset(&gc, 0, sizeof gc);
    gc.cap_set_id = MTLV_CAPSET_ID;
    gc.cap_set_ver = MTLV_CAPSET_VERSION;
    gc.addr = (uintptr_t)&caps;
    gc.size = sizeof caps;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_GET_CAPS, &gc) || caps.magic != MTLV_MAGIC || caps.version != MTLV_CAPSET_VERSION) {
        if (!check_only) {
            fprintf(stderr, "metal-smi: GET_CAPS failed or unexpected magic/version (0x%08x v%u)\n",
                    caps.magic, caps.version);
        }
        close(fd);
        return 1;
    }
    caps.name[sizeof(caps.name) - 1] = '\0';

    struct drm_virtgpu_context_set_param params[2];
    memset(params, 0, sizeof params);
    params[0].param = VIRTGPU_CONTEXT_PARAM_CAPSET_ID;
    params[0].value = MTLV_CAPSET_ID;
    params[1].param = VIRTGPU_CONTEXT_PARAM_NUM_RINGS;
    params[1].value = 2;
    struct drm_virtgpu_context_init ci;
    memset(&ci, 0, sizeof ci);
    ci.num_params = 2;
    ci.ctx_set_params = (uintptr_t)params;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_CONTEXT_INIT, &ci)) {
        if (!check_only) {
            fprintf(stderr, "metal-smi: CONTEXT_INIT(capset %u) failed: %s\n", MTLV_CAPSET_ID, strerror(errno));
        }
        close(fd);
        return 1;
    }

    size_t page_size = caps.host_page_size ? caps.host_page_size : 16384u;
    Blob   reply, status;
    if (blob_create(fd, page_size, 1, page_size, &reply) != 0) {
        if (!check_only) fprintf(stderr, "metal-smi: failed to allocate reply blob\n");
        close(fd);
        return 1;
    }
    if (blob_create(fd, (size_t)MTLV_STATUS_SLOTS * MTLV_STATUS_SLOT_SIZE, 2, page_size, &status) != 0) {
        if (!check_only) fprintf(stderr, "metal-smi: failed to allocate status blob\n");
        blob_free(fd, &reply);
        close(fd);
        return 1;
    }

    uint32_t seq = 1;
    uint32_t setup_cmd[5] = {MTLV_OP_SETUP, 20, seq++, reply.res, status.res};
    if (run_query(fd, &reply, setup_cmd, sizeof setup_cmd, setup_cmd[2], NULL, 0, NULL) != 0) {
        if (!check_only) fprintf(stderr, "metal-smi: MTLV_OP_SETUP failed\n");
        blob_free(fd, &reply);
        blob_free(fd, &status);
        close(fd);
        return 1;
    }

    /* Attach to a host-enforced Kubernetes pod quota grant when METAL_VIRTIO_QUOTA_TOKEN is set. */
    bool     quota_attached = false;
    uint64_t quota_limits[2] = {0, 0};
    const char* tok_hex = getenv("METAL_VIRTIO_QUOTA_TOKEN");
    if (tok_hex && tok_hex[0]) {
        uint8_t tok[32];
        if (!parse_quota_token(tok_hex, tok)) {
            if (!check_only) fprintf(stderr, "metal-smi: invalid METAL_VIRTIO_QUOTA_TOKEN (expected 64 hex chars)\n");
            blob_free(fd, &reply);
            blob_free(fd, &status);
            close(fd);
            return 1;
        }
        uint8_t  attach_cmd[44];
        uint32_t hdr[3] = {MTLV_OP_QUOTA_ATTACH, sizeof attach_cmd, seq++};
        memcpy(attach_cmd, hdr, sizeof hdr);
        memcpy(attach_cmd + sizeof hdr, tok, sizeof tok);
        size_t got = 0;
        if (run_query(fd, &reply, attach_cmd, sizeof attach_cmd, hdr[2], (uint8_t*)quota_limits, sizeof quota_limits,
                      &got) != 0) {
            if (!check_only) fprintf(stderr, "metal-smi: MTLV_OP_QUOTA_ATTACH refused\n");
            blob_free(fd, &reply);
            blob_free(fd, &status);
            close(fd);
            return 1;
        }
        quota_attached = true;
    }

    int     samples = bench ? 100 : 5;
    double* rtts = malloc(sizeof(double) * (size_t)samples);
    if (!rtts) {
        blob_free(fd, &reply);
        blob_free(fd, &status);
        close(fd);
        return 1;
    }
    uint64_t mem_info[2] = {0, caps.recommended_max_working_set_size};
    int      rc = 0;
    for (int i = 0; i < samples; i++) {
        uint32_t cur_seq = seq++;
        uint32_t mem_cmd[3] = {MTLV_OP_MEMORY_INFO, 12, cur_seq};
        size_t   got = 0;
        double   t0 = now_us();
        rc = run_query(fd, &reply, mem_cmd, sizeof mem_cmd, cur_seq, (uint8_t*)mem_info, sizeof mem_info, &got);
        double   dt = now_us() - t0;
        if (rc != 0 || got < 16) {
            if (rc == 0) rc = -EPROTO;
            break;
        }
        rtts[i] = dt;
    }

    blob_free(fd, &reply);
    blob_free(fd, &status);
    close(fd);

    if (rc != 0) {
        if (!check_only) fprintf(stderr, "metal-smi: MTLV_OP_MEMORY_INFO failed (%d)\n", rc);
        free(rtts);
        return 1;
    }
    if (check_only) {
        free(rtts);
        return 0;
    }

    qsort(rtts, (size_t)samples, sizeof(double), cmp_double);
    double rtt_min = rtts[0];
    double rtt_p50 = rtts[samples / 2];
    double rtt_p95 = rtts[(samples * 95) / 100];
    double rtt_max = rtts[samples - 1];
    free(rtts);

    int  max_apple = 0;
    bool has_metal3 = false, has_metal4 = false;
    for (uint32_t i = 0; i < caps.n_families && i < MTLV_MAX_FAMILIES; i++) {
        int f = caps.families[i];
        if (f >= 1001 && f <= 1020 && (f - 1000) > max_apple) max_apple = f - 1000;
        if (f == 5001) has_metal3 = true;
        if (f == 5002) has_metal4 = true;
    }

    if (json) {
        printf("{\n");
        printf("  \"status\": \"ok\",\n");
        printf("  \"render_node\": ");
        print_json_escaped(node);
        printf(",\n");
        printf("  \"capset_id\": %u,\n", MTLV_CAPSET_ID);
        printf("  \"protocol_version\": %u,\n", caps.version);
        printf("  \"device_name\": ");
        print_json_escaped(caps.name);
        printf(",\n");
        printf("  \"unified_memory\": %s,\n", caps.has_unified_memory ? "true" : "false");
        printf("  \"apple_gpu_family\": %d,\n", max_apple);
        printf("  \"metal3\": %s,\n", has_metal3 ? "true" : "false");
        printf("  \"metal4\": %s,\n", has_metal4 ? "true" : "false");
        printf("  \"shm_window_bytes\": %llu,\n", (unsigned long long)caps.shm_size);
        printf("  \"host_page_size\": %u,\n", caps.host_page_size);
        printf("  \"max_buffer_bytes\": %llu,\n", (unsigned long long)caps.max_buffer_length);
        printf("  \"max_threadgroup_memory_bytes\": %llu,\n", (unsigned long long)caps.max_threadgroup_memory_length);
        printf("  \"allocated_bytes\": %llu,\n", (unsigned long long)mem_info[0]);
        printf("  \"recommended_working_set_bytes\": %llu,\n", (unsigned long long)mem_info[1]);
        if (quota_attached) {
            printf("  \"quota_attached\": true,\n");
            printf("  \"quota_memory_bytes\": %llu,\n", (unsigned long long)quota_limits[0]);
            printf("  \"quota_aperture_bytes\": %llu,\n", (unsigned long long)quota_limits[1]);
        }
        printf("  \"query_rtt_us\": {\"min\": %.1f, \"p50\": %.1f, \"p95\": %.1f, \"max\": %.1f}\n",
               rtt_min, rtt_p50, rtt_p95, rtt_max);
        printf("}\n");
        return 0;
    }

    printf("+---------------------------------------------------------------------------+\n");
    printf("| metal-virtio (virtio-gpu capset %u, protocol v%u)                          |\n",
           MTLV_CAPSET_ID, caps.version);
    printf("+---------------------------------------------------------------------------+\n");
    printf("| Device:         %-57s |\n", caps.name);
    printf("| Capabilities:   Apple%-2d | Metal 3: %-3s | Metal 4: %-3s | Unified Mem: %-3s  |\n",
           max_apple, has_metal3 ? "yes" : "no", has_metal4 ? "yes" : "no",
           caps.has_unified_memory ? "yes" : "no");
    printf("| Render Node:    %-57s |\n", node);
    printf("| SHM Window:     %llu MiB (host page %u KiB, max buffer %llu GiB)\n",
           (unsigned long long)(caps.shm_size >> 20), caps.host_page_size >> 10,
           (unsigned long long)(caps.max_buffer_length >> 30));
    printf("| GPU Memory:     %llu MiB allocated / %llu MiB recommended working set\n",
           (unsigned long long)(mem_info[0] >> 20), (unsigned long long)(mem_info[1] >> 20));
    if (quota_attached) {
        printf("| Pod Quota:      %llu MiB memory / %llu MiB aperture\n",
               (unsigned long long)(quota_limits[0] >> 20), (unsigned long long)(quota_limits[1] >> 20));
    }
    if (bench) {
        printf("| Query RTT (%d): min %.1f us | p50 %.1f us | p95 %.1f us | max %.1f us\n",
               samples, rtt_min, rtt_p50, rtt_p95, rtt_max);
    } else {
        printf("| Query RTT:      %.1f us (p50 over %d queries)\n", rtt_p50, samples);
    }
    printf("| Status:         OK (Metal compute ready)                                  |\n");
    printf("+---------------------------------------------------------------------------+\n");
    return 0;
}
