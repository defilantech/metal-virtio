// memcheck: fill guest memory with an address-derived pattern, re-verify it on an interval, and
// report every page that changed with its guest physical address (needs root for the PFN).
// One line per verification pass. Usage: memcheck <MiB> [interval_s] [duration_s]
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static uint64_t pat(size_t i) { return (i * 0x9E3779B97F4A7C15ULL) ^ 0xA5A5A5A5A5A5A5A5ULL; }

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

int main(int argc, char ** argv) {
    if (argc < 2) { fprintf(stderr, "usage: memcheck <MiB> [interval_s] [duration_s]\n"); return 2; }
    size_t mib = strtoull(argv[1], NULL, 10);
    int interval = argc > 2 ? atoi(argv[2]) : 5;
    int duration = argc > 3 ? atoi(argv[3]) : 0;
    size_t n = mib << 20, words = n / 8, page_words = 4096 / 8, pages = n / 4096;
    uint64_t * p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
    if (p == MAP_FAILED) { perror("mmap"); return 1; }
    if (mlock(p, n) != 0) perror("mlock (continuing)");
    for (size_t i = 0; i < words; i++) p[i] = pat(i);
    int pm = open("/proc/self/pagemap", O_RDONLY);
    double start = now();
    printf("memcheck: %zu MiB, %zu pages, interval %d s, start %.0f\n", mib, pages, interval, start);
    fflush(stdout);
    unsigned long passes = 0, bad_pages = 0;
    for (;;) {
        sleep(interval);
        passes++;
        double t_pass = now();
        unsigned long bad_before = bad_pages;
        for (size_t pg = 0; pg < pages; pg++) {
            uint64_t * w = p + pg * page_words;
            size_t base = pg * page_words, bad = 0, zero = 0, first = page_words;
            for (size_t k = 0; k < page_words; k++) {
                if (w[k] != pat(base + k)) {
                    bad++;
                    if (w[k] == 0) zero++;
                    if (first == page_words) first = k;
                }
            }
            if (!bad) continue;
            bad_pages++;
            uint64_t ent = 0, pfn = 0;
            if (pm >= 0 && pread(pm, &ent, 8, (off_t)(((uintptr_t)w / 4096) * 8)) == 8 && (ent >> 63) & 1)
                pfn = ent & ((1ULL << 55) - 1);
            printf("CORRUPT t=%.3f pass=%lu page=%zu gpa=0x%llx bad_words=%zu zero_words=%zu first_word=%zu got=0x%016llx want=0x%016llx\n",
                   now(), passes, pg, (unsigned long long)(pfn << 12), bad, zero, first,
                   (unsigned long long)w[first], (unsigned long long)pat(base + first));
            fflush(stdout);
            for (size_t k = 0; k < page_words; k++) w[k] = pat(base + k);
        }
        printf("pass %lu t=%.0f took=%.1fs bad_pages=%lu total=%lu\n", passes, now(), now() - t_pass,
               bad_pages - bad_before, bad_pages);
        fflush(stdout);
        if (duration && now() - start >= duration) break;
    }
    printf("memcheck done: passes=%lu bad_pages=%lu\n", passes, bad_pages);
    return bad_pages ? 3 : 0;
}
