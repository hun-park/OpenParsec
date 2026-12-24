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
    for (unsigned ms = packetMs; ms < 40; ms += packetMs) {
        assert(PushPlayback(&buffer, packet, size));
        PullPlayback(&buffer, output, size, true);
        assert(memcmp(output, silence, size) == 0);
    }
    assert(PushPlayback(&buffer, packet, size));
    PullPlayback(&buffer, output, size, true);
    assert(memcmp(output, packet, size) == 0);
    assert(atomic_load(&buffer.underruns) == 1);
    ResetPlayback(&buffer, rate);
    for (unsigned ms = 0; ms < 80; ms += packetMs) assert(PushPlayback(&buffer, packet, size));
    assert(!PushPlayback(&buffer, packet, size));
    assert(!atomic_load(&buffer.underruns));
}

int main(void) {
    for (unsigned ms = 5; ms <= 10; ms += 5) {
        exercise(2, ms);
        exercise(6, ms);
        exercise(8, ms);
    }
    puts("iPad buffer: startup, continuity, wraparound, underrun, recovery and overflow passed");
    return 0;
}
