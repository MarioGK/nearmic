#include "fe.h"

#include <cpuid.h>
#include <stdlib.h>

_Static_assert(FE_FRAME_SIZE == 320, "the engine catalog gives fastenhancer a 320-sample frame");
_Static_assert(FE_SAMPLE_RATE == 48000, "NearMic runs at 48 kHz");

/* faster-enhancer.c keeps one global engine: fe_init does nothing while one
   is loaded. NearMic opens a replacement engine before it frees the old one
   (swapEngine in src/app.zig), so handles carry a generation number. The
   newest handle owns the global engine and is the only one that frees it.
   A newer handle resets the shared state on its first frame, on the worker
   thread, never while an older handle is still processing. */
typedef struct FeEng {
    unsigned gen;
    int reset_pending;
} FeEng;

static unsigned fe_gen = 0; /* generation of the newest live handle, 0 = none */

/* The library's AVX2 tier needs AVX2, FMA and F16C with YMM state preserved
   by the OS; it is the lowest tier, and there is no scalar fallback. This
   only answers the catalog question, so it is compiled at the baseline ISA
   and never touches the engine. */
int fe_eng_cpu_ok(void) {
    unsigned int a, b, c, d;
    if (!__get_cpuid_count(1, 0, &a, &b, &c, &d)) return 0;
    const int osxsave = (c >> 27) & 1;
    const int avx = (c >> 28) & 1;
    const int fma = (c >> 12) & 1;
    const int f16c = (c >> 29) & 1;
    if (!osxsave || !avx || !fma || !f16c) return 0;
    if (!__get_cpuid_count(7, 0, &a, &b, &c, &d)) return 0;
    return (b >> 5) & 1; /* AVX2 */
}

FeEng *fe_eng_new(const void *weights, int size) {
    if (fe_gen == 0 && fe_init(weights, size) != 0) return NULL;
    FeEng *eng = calloc(1, sizeof(*eng));
    if (!eng) {
        if (fe_gen == 0) fe_free();
        return NULL;
    }
    eng->reset_pending = fe_gen != 0;
    eng->gen = ++fe_gen;
    return eng;
}

void fe_eng_free(FeEng *eng) {
    if (!eng) return;
    if (eng->gen == fe_gen) {
        fe_free();
        fe_gen = 0;
    }
    free(eng);
}

void fe_eng_process(FeEng *eng, const float *in, float *out) {
    if (eng->reset_pending) {
        fe_reset();
        eng->reset_pending = 0;
    }
    fe_run(in, out);
}
