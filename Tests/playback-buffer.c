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

int main(void) {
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
