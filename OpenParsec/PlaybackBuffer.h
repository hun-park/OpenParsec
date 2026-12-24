#pragma once
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// One producer, one output callback. The power-of-two storage also
// keeps the offset continuous across unsigned counter wraparound.
typedef struct {
    uint8_t bytes[131072];
    atomic_uint written, read, underruns;
    unsigned bytesPerMs;
    atomic_uint primeMs, adjustedFrames, missingFrames, silenceFrames;
    unsigned cleanMs, highMs, reserveMs;
    bool priming;
} PlaybackBuffer;

static inline void ResetPlayback(PlaybackBuffer *buffer, unsigned bytesPerMs) {
    atomic_store(&buffer->written, 0);
    atomic_store(&buffer->read, 0);
    atomic_store(&buffer->underruns, 0);
    buffer->bytesPerMs = bytesPerMs;
    buffer->primeMs = 20;
    buffer->adjustedFrames = buffer->missingFrames = buffer->silenceFrames = 0;
    buffer->cleanMs = buffer->highMs = 0;
    buffer->reserveMs = 0;
    buffer->priming = true;
}

// Return the resulting depth, or zero when playback has stalled and the
// next packet would exceed the latency budget.
static inline unsigned PushPlayback(PlaybackBuffer *buffer, const void *data, unsigned count) {
    unsigned written = atomic_load_explicit(&buffer->written, memory_order_relaxed);
    unsigned used = written - atomic_load_explicit(&buffer->read, memory_order_acquire);
    if (count > sizeof(buffer->bytes) - used || used + count > 120 * buffer->bytesPerMs) return 0;
    unsigned offset = written % sizeof(buffer->bytes);
    unsigned first = sizeof(buffer->bytes) - offset;
    if (first > count) first = count;
    memcpy(buffer->bytes + offset, data, first);
    memcpy(buffer->bytes, (const uint8_t *)data + first, count - first);
    atomic_store_explicit(&buffer->written, written + count, memory_order_release);
    return used + count;
}

// The real-time output callback must never sleep, allocate or take a lock.
static inline void PullPlayback(PlaybackBuffer *buffer, uint8_t *out, unsigned size, bool speaker) {
    unsigned read = atomic_load_explicit(&buffer->read, memory_order_relaxed);
    unsigned available = atomic_load_explicit(&buffer->written, memory_order_acquire) - read;
    if (buffer->priming && available < buffer->primeMs * buffer->bytesPerMs) {
        if (buffer->bytesPerMs == 192)
            atomic_fetch_add_explicit(&buffer->silenceFrames, size / 4, memory_order_relaxed);
        memset(out, 0, size);
        return;
    }
    buffer->priming = false;
    // For 48k stereo, gently drain a sustained backlog or stretch a thin
    // reserve. Keep normal packets bit exact. Never change output duration.
    if (buffer->bytesPerMs == 192 && size >= 480 && size <= 4096 && size % 4 == 0) {
        unsigned ms = available / 192, output = size / 4;
        unsigned step = (output + 47) / 48;
        // Keep normal 20 ms tablet playback untouched. Reserve extra time
        // only on late packets, then gradually return to low latency.
        if (ms < step + 10 || (ms < 30 && buffer->primeMs >= 40))
            buffer->reserveMs = 30000;
        else buffer->reserveMs = buffer->reserveMs > step ? buffer->reserveMs - step : 0;
        unsigned target = buffer->reserveMs ? 100u : (speaker ? 65u : step + 25u);
        buffer->highMs = ms >= target ? buffer->highMs + step : 0;
        int adjust = (int)((output + 120) / 240);
        int delta = buffer->highMs >= 100 ? (ms >= 96 ? 3 * adjust : adjust) :
                    (buffer->reserveMs && ms < 40 && available >= size ? -(adjust + 1) : 0);
        if (delta) {
            unsigned frames = (unsigned)((int)output + delta);
            int16_t src[(1024 + 12) * 2];
            unsigned offset = read % sizeof(buffer->bytes);
            unsigned n = frames * 4, first = sizeof(buffer->bytes) - offset;
            if (first > n) first = n;
            memcpy(src, buffer->bytes + offset, first);
            memcpy((uint8_t *)src + first, buffer->bytes, n - first);
            for (unsigned j = 0; j < output; ++j) {
                unsigned pos = j * (frames - 1), index = pos / (output - 1);
                int fraction = (int)(pos % (output - 1));
                for (unsigned ch = 0; ch < 2; ++ch) {
                    int a = src[2 * index + ch];
                    int b = fraction ? src[2 * (index + 1) + ch] : a;
                    int16_t sample = (int16_t)(a + (b - a) * fraction / (int)(output - 1));
                    memcpy(out + 4 * j + 2 * ch, &sample, 2);
                }
            }
            atomic_fetch_add_explicit(&buffer->adjustedFrames, delta < 0 ? -delta : delta, memory_order_relaxed);
            atomic_store_explicit(&buffer->read, read + n, memory_order_release);
            return;
        }
    }
    unsigned count = available < size ? available : size;
    unsigned offset = read % sizeof(buffer->bytes);
    unsigned first = sizeof(buffer->bytes) - offset;
    if (first > count) first = count;
    memcpy(out, buffer->bytes + offset, first);
    memcpy(out + first, buffer->bytes, count - first);
    atomic_store_explicit(&buffer->read, read + count, memory_order_release);
    if (count < size) {
        memset(out + count, 0, size - count);
        atomic_fetch_add_explicit(&buffer->underruns, 1, memory_order_relaxed);
        buffer->priming = true;
        unsigned next = buffer->cleanMs >= 15000 ? 40 : buffer->primeMs + 10;
        if (next < 40) next = 40;
        buffer->primeMs = speaker ? 60 : (next > 70 ? 70 : next);
        buffer->cleanMs = 0;
        if (buffer->bytesPerMs == 192) {
            atomic_fetch_add_explicit(&buffer->missingFrames, (size - count) / 4, memory_order_relaxed);
            atomic_fetch_add_explicit(&buffer->silenceFrames, (size - count) / 4, memory_order_relaxed);
        }
    } else if (buffer->cleanMs < 15000) {
        buffer->cleanMs += size / buffer->bytesPerMs;
    }
}
