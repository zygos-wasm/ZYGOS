#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static uint64_t now_ns(LARGE_INTEGER freq) {
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    return (uint64_t)(((__int128)t.QuadPart * 1000000000LL) / freq.QuadPart);
}

static int cmp_u64(const void *a, const void *b) {
    uint64_t ua = *(const uint64_t *)a;
    uint64_t ub = *(const uint64_t *)b;
    return (ua > ub) - (ua < ub);
}

__declspec(noinline) static int32_t bench_loop_elided(int32_t n) {
    volatile int32_t sink = 0;
    while (1) {
        n = n - 1;
        if (!n) break;
    }
    sink = n;
    return sink;
}

__declspec(noinline) static int32_t bench_loop_barrier(int32_t n) {
    volatile int32_t sink = 0;
    while (1) {
        n = n - 1;
#if defined(__GNUC__) || defined(__clang__)
        __asm__ volatile("" : "+r"(n));
#endif
        if (!n) break;
    }
    sink = n;
    return sink;
}

static void warmup_50ms(LARGE_INTEGER freq) {
    uint64_t start = now_ns(freq);
    volatile uint64_t dummy = 0;
    while (now_ns(freq) - start < 50000000ULL) {
        dummy = dummy + 1;
    }
}

static void run_suite(const char *label, int32_t (*fn)(int32_t), LARGE_INTEGER freq) {
    enum { RUNS = 15 };
    uint64_t runs[RUNS];
    for (int i = 0; i < RUNS; i++) {
        warmup_50ms(freq);
        uint64_t t0 = now_ns(freq);
        int32_t r = fn(1000000);
        uint64_t t1 = now_ns(freq);
        if (r != 0) exit(1);
        runs[i] = t1 - t0;
        Sleep(100);
    }

    qsort(runs, RUNS, sizeof(uint64_t), cmp_u64);
    int discard = RUNS / 4;
    uint64_t sum = 0;
    int count = RUNS - 2 * discard;
    for (int i = discard; i < RUNS - discard; i++) sum += runs[i];
    double iqm = (double)(sum / count) / 1e6;
    double min_ms = (double)runs[0] / 1e6;
    double med_ms = (double)runs[RUNS / 2] / 1e6;
    double max_ms = (double)runs[RUNS - 1] / 1e6;
    printf("%s | IQM: %.3fms | Min: %.3fms | Med: %.3fms | Max: %.3fms\n",
           label, iqm, min_ms, med_ms, max_ms);
}

int main(void) {
    SetThreadAffinityMask(GetCurrentThread(), 1);
    LARGE_INTEGER freq;
    QueryPerformanceFrequency(&freq);
    run_suite("Native C (zig cc -O3, dead-loop elided)", bench_loop_elided, freq);
    run_suite("Native C (zig cc -O3, 1M reg loop)", bench_loop_barrier, freq);
    return 0;
}
