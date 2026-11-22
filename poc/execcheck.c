// execcheck: tests whether guest pages read back correctly when the first touch after the host
// swapped them out is an instruction fetch. Each 4 KiB page holds a tiny function that returns
// its own page number; every interval the checker calls each one without reading it as data
// first. A page that comes back as zeros executes UDF and raises SIGILL; a page that comes back
// wrong returns the wrong number. Either is reported with the page's guest physical address
// (needs root for /proc/self/pagemap) and how much of the page is zero, then the page is rebuilt.
// Linux arm64 only. Usage: execcheck <MiB> [interval_s] [duration_s]
#include <fcntl.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define PAGE 4096
#define WORDS (PAGE / 4)

static sigjmp_buf jb;
static volatile sig_atomic_t last_sig;

static void on_fault(int sig) {
    last_sig = sig;
    siglongjmp(jb, 1);
}

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

static uint32_t filler(size_t pg, size_t k) { return (uint32_t)((pg * WORDS + k) * 0x9E3779B1u) ^ 0xA5A5A5A5u; }

// movz x0, #lo; movk x0, #hi, lsl 16; ret; then filler words that are never executed.
static void build(uint32_t * w, size_t pg) {
    w[0] = 0xD2800000u | ((uint32_t)(pg & 0xFFFF) << 5);
    w[1] = 0xF2A00000u | ((uint32_t)((pg >> 16) & 0xFFFF) << 5);
    w[2] = 0xD65F03C0u;
    for (size_t k = 3; k < WORDS; k++) w[k] = filler(pg, k);
}

int main(int argc, char ** argv) {
    if (argc < 2) { fprintf(stderr, "usage: execcheck <MiB> [interval_s] [duration_s]\n"); return 2; }
    size_t mib = strtoull(argv[1], NULL, 10), pages = (mib << 20) / PAGE;
    int interval = argc > 2 ? atoi(argv[2]) : 60;
    int duration = argc > 3 ? atoi(argv[3]) : 0;
    uint8_t * base = mmap(NULL, pages * PAGE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
    if (base == MAP_FAILED) { perror("mmap"); return 1; }
    for (size_t pg = 0; pg < pages; pg++) build((uint32_t *)(base + pg * PAGE), pg);
    if (mprotect(base, pages * PAGE, PROT_READ | PROT_EXEC) != 0) { perror("mprotect"); return 1; }
    __builtin___clear_cache((char *)base, (char *)base + pages * PAGE);
    if (mlock(base, pages * PAGE) != 0) perror("mlock (continuing)");
    struct sigaction sa = { 0 };
    sa.sa_handler = on_fault;
    sigaction(SIGILL, &sa, NULL);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    int pm = open("/proc/self/pagemap", O_RDONLY);
    double start = now();
    printf("execcheck: %zu MiB, %zu pages, interval %d s, start %.0f\n", mib, pages, interval, start);
    fflush(stdout);
    unsigned long passes = 0, bad_pages = 0;
    for (;;) {
        sleep(interval);
        passes++;
        double t_pass = now();
        unsigned long bad_before = bad_pages;
        for (size_t pg = 0; pg < pages; pg++) {
            uint8_t * p = base + pg * PAGE;
            uint64_t got = 0;
            last_sig = 0;
            if (sigsetjmp(jb, 1) == 0) {
                got = ((uint64_t (*)(void))p)();
                if (got == pg) continue;
            }
            bad_pages++;
            uint64_t ent = 0, pfn = 0;
            if (pm >= 0 && pread(pm, &ent, 8, (off_t)(((uintptr_t)p / PAGE) * 8)) == 8 && (ent >> 63) & 1)
                pfn = ent & ((1ULL << 55) - 1);
            const uint32_t * w = (const uint32_t *)p;
            size_t zero = 0, wrong = 0;
            uint32_t ref[WORDS];
            build(ref, pg);
            for (size_t k = 0; k < WORDS; k++) {
                if (w[k] == 0) zero++;
                if (w[k] != ref[k]) wrong++;
            }
            printf("CORRUPT-EXEC t=%.3f pass=%lu page=%zu gpa=0x%llx signal=%d returned=0x%llx wrong_words=%zu zero_words=%zu first=0x%08x\n",
                   now(), passes, pg, (unsigned long long)(pfn << 12), (int)last_sig, (unsigned long long)got, wrong, zero, w[0]);
            fflush(stdout);
            mprotect(p, PAGE, PROT_READ | PROT_WRITE);
            build((uint32_t *)p, pg);
            mprotect(p, PAGE, PROT_READ | PROT_EXEC);
            __builtin___clear_cache((char *)p, (char *)p + PAGE);
        }
        printf("pass %lu t=%.0f took=%.1fs bad_pages=%lu total=%lu\n", passes, now(), now() - t_pass,
               bad_pages - bad_before, bad_pages);
        fflush(stdout);
        if (duration && now() - start >= duration) break;
    }
    printf("execcheck done: passes=%lu bad_pages=%lu\n", passes, bad_pages);
    return bad_pages ? 3 : 0;
}
