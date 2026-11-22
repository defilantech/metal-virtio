// hog: hold <GiB> of incompressible memory and keep touching every page, for <seconds>.
// Puts the host under memory pressure so other processes' cold pages are compressed and swapped.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char ** argv) {
    if (argc < 3) { fprintf(stderr, "usage: hog <GiB> <seconds>\n"); return 2; }
    size_t n = strtoull(argv[1], NULL, 10) << 30, page = 16384;
    int secs = atoi(argv[2]);
    uint64_t * p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) { perror("mmap"); return 1; }
    uint64_t x = 0x9E3779B97F4A7C15ULL;
    time_t start = time(NULL);
    for (size_t i = 0; i < n / 8; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; p[i] = x; }
    printf("hog: %s GiB filled in %ld s\n", argv[1], (long)(time(NULL) - start));
    fflush(stdout);
    unsigned long pass = 0;
    while (time(NULL) - start < secs) {
        for (size_t off = 0; off < n; off += page) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; p[off / 8] = x; }
        if (++pass % 50 == 0) { printf("hog: pass %lu t=%ld\n", pass, (long)(time(NULL) - start)); fflush(stdout); }
        usleep(200000);
    }
    printf("hog: done, %lu passes\n", pass);
    return 0;
}
