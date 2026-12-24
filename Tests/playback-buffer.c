#include "PlaybackBuffer.h"
#include <assert.h>
#include <limits.h>
#include <stdio.h>

static PlaybackBuffer buffer;

static void exercise(unsigned channels, unsigned packetMs) {
    unsigned rate = 48 * 2 * channels;
    unsigned size = packetMs * rate;
    uint8_t packet[7680], output[7680], silence[7680] = {0};
    unsigned prefill = 20 / packetMs;
    ResetPlayback(&buffer, rate);
    atomic_store(&buffer.read, UINT_MAX - 100);
    atomic_store(&buffer.written, UINT_MAX - 100);
    for (unsigned i = 0; i < 5000; i++) {
        memset(packet, i + 1, size);
        assert(PushPlayback(&buffer, packet, size));
        PullPlayback(&buffer, output, size, false);
        if (i + 1 < prefill) {
            assert(memcmp(output, silence, size) == 0);
        } else {
            memset(packet, i + 2 - prefill, size);
            assert(memcmp(output, packet, size) == 0);
        }
    }
    assert(!atomic_load(&buffer.underruns));
    for (unsigned i = 0; i < prefill; i++) PullPlayback(&buffer, output, size, true);
    assert(atomic_load(&buffer.underruns) == 1);
    memset(packet, 42, size);
    for (unsigned ms = packetMs; ms < 60; ms += packetMs) {
        assert(PushPlayback(&buffer, packet, size));
        PullPlayback(&buffer, output, size, true);
        assert(memcmp(output, silence, size) == 0);
    }
    assert(PushPlayback(&buffer, packet, size));
    PullPlayback(&buffer, output, size, true);
    assert(memcmp(output, packet, size) == 0);
    assert(atomic_load(&buffer.underruns) == 1);
    ResetPlayback(&buffer, rate);
    for (unsigned ms = 0; ms < 120; ms += packetMs) assert(PushPlayback(&buffer, packet, size));
    assert(!PushPlayback(&buffer, packet, size));
    assert(!atomic_load(&buffer.underruns));
}

static void jitter(void) {
    int16_t in[960], out[960];
    for (int i = 0; i < 960; ++i) in[i] = i % 2 ? -11000 : 22000;
    unsigned drops = 0;
    ResetPlayback(&buffer, 192);
    // Increasing 20-80ms delivery gaps with catch-up bursts; same total PCM.
    for (int tick = 0; tick < 6000; ++tick) {
        int phase = (tick + 10) % 100;
        int gap = 2 + ((tick + 10) / 100) % 7;
        int packets = phase < gap ? 0 : phase == gap ? gap + 1 : 1;
        while (packets--) if (!PushPlayback(&buffer, in, sizeof(in))) drops++;
        PullPlayback(&buffer, (uint8_t *)out, sizeof(out), false);
        for (int j = 0; j < 960; j += 2)
            assert((out[j] == 0 && out[j+1] == 0) || (out[j] == 22000 && out[j+1] == -11000));
    }
    printf("burst simulation: underruns=%u drops=%u\n", atomic_load(&buffer.underruns), drops);
#ifndef BASELINE
    fflush(stdout);
    assert(atomic_load(&buffer.underruns) <= 7 && !drops);
    ResetPlayback(&buffer, 192);
    for (unsigned i = 0; i < 10; ++i) assert(PushPlayback(&buffer, in, sizeof(in)));
    for (unsigned i = 0; i < 1000; ++i) {
        PullPlayback(&buffer, (uint8_t *)out, sizeof(out), false);
        assert(PushPlayback(&buffer, in, sizeof(in)));
    }
    assert(atomic_load(&buffer.adjustedFrames) > 0);
    assert(atomic_load(&buffer.written) - atomic_load(&buffer.read) < 70 * 192);
#endif
}

// Deterministic burst schedule, three minutes of stereo at each cadence.
// AudioQueue consumes three chunks on startup, then one every 10 ms.
static void stress(unsigned ms, unsigned gap) {
    ResetPlayback(&buffer, 192);
    uint8_t pcm[3840] = {0}, dst[1920];
    unsigned drops = 0, pending = 0, rng = 73;
    int stop = -1;
    bool started = false;
#ifdef LEGACY_START
    unsigned start = 30;
#else
    unsigned start = 50;
#endif
    for (int i = 0; i < 180000; i++) {
        if (!(i % ms)) pending++;
        rng = rng * 1664525u + 1013904223u;
        if (gap && i > stop && rng % 773 == 0) stop = i + ((rng >> 16) % gap);
        while (i >= stop && pending) {
            pending--;
            unsigned depth = PushPlayback(&buffer, pcm, ms * 192);
            if (!depth) drops++;
            if (!started && depth >= start * 192) {
                started = true;
                for (int j = 0; j < 3; j++) PullPlayback(&buffer, dst, 1920, false);
            }
        }
        if (started && i % 10 == 9) PullPlayback(&buffer, dst, 1920, false);
    }
    unsigned shortages = atomic_load(&buffer.underruns);
    printf("%u ms packets, jitter below %u ms: shortages=%u drops=%u\n", ms, gap, shortages, drops);
#ifndef BASELINE
    assert(started && shortages <= (gap == 0 ? 0u : 5u) && drops == 0);
#endif
}

// SDL on iPad: no three-buffer AudioQueue startup, 5 or 10 ms callbacks.
static void tablet(unsigned step, unsigned gap) {
    uint8_t pcm[1920] = {0}, dst[1920];
    unsigned drops = 0, pending = 0, rng = 73;
    int stop = -1;
    ResetPlayback(&buffer, 192);
    for (int i = 0; i < 180000; i++) {
        if (!(i % step)) pending++;
        rng = rng * 1664525u + 1013904223u;
        if (gap && i > stop && rng % 773 == 0) stop = i + ((rng >> 16) % gap);
        while (i >= stop && pending) {
            pending--;
            if (!PushPlayback(&buffer, pcm, step * 192)) drops++;
        }
        if (i % step == step - 1) PullPlayback(&buffer, dst, step * 192, false);
    }
    unsigned shortages = atomic_load(&buffer.underruns);
    printf("tablet %u ms, jitter below %u: shortages=%u drops=%u\n", step, gap, shortages, drops);
#ifndef BASELINE
    assert(!drops && shortages <= (gap ? 8u : 0u));
    if (!gap) assert(!atomic_load(&buffer.adjustedFrames));
#endif
}

static void recovery(unsigned frames) {
    ResetPlayback(&buffer, 192);
    uint8_t pcm[4096] = {0}, dst[4096];
    while (atomic_load(&buffer.written) < 60 * 192) assert(PushPlayback(&buffer, pcm, frames * 4));
    for (unsigned i = 0; i < 48000 * 25; i += frames) {
        PullPlayback(&buffer, dst, frames * 4, false);
        assert(PushPlayback(&buffer, pcm, frames * 4));
    }
    unsigned ms = (atomic_load(&buffer.written) - atomic_load(&buffer.read)) / 192;
    printf("recovery %u frames: final queue %u ms\n", frames, ms);
#ifndef BASELINE
    assert(!atomic_load(&buffer.underruns) && ms <= 25 + (frames + 47) / 48);
#endif
}

int main(void) {
    for (unsigned step = 5; step <= 10; step += 5)
        for (unsigned gap = 0; gap <= 100; gap += 20) tablet(step, gap);
    unsigned sizes[] = {120, 240, 256, 480, 512, 960, 1024};
    for (unsigned i = 0; i < 7; i++) recovery(sizes[i]);
    for (unsigned ms = 10; ms <= 20; ms += 10)
        for (unsigned gap = 0; gap <= 100; gap += 20) stress(ms, gap);
    jitter();
#ifdef BASELINE
    return 0;
#endif
    for (unsigned ms = 5; ms <= 10; ms += 5) {
        exercise(2, ms);
        exercise(6, ms);
        exercise(8, ms);
    }
    puts("iPad buffer: startup, continuity, wraparound, underrun, recovery and overflow passed");
    return 0;
}
