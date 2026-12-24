#pragma once
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// One SDK producer, one AudioQueue consumer. The power-of-two storage also
// keeps the offset continuous across unsigned counter wraparound.
typedef struct {
    uint8_t bytes[131072];
    atomic_uint written, read, underruns;
    unsigned bytesPerMs;
    atomic_uint primeMs, adjustedFrames, missingFrames;
    unsigned cleanMs, highMs, reserveMs;
    bool priming;
} PlaybackBuffer;

static inline void ResetPlayback(PlaybackBuffer *buffer, unsigned bytesPerMs) {
    atomic_store(&buffer->written, 0);
    atomic_store(&buffer->read, 0);
    atomic_store(&buffer->underruns, 0);
    buffer->bytesPerMs = bytesPerMs;
    buffer->primeMs = 20;
    buffer->adjustedFrames = buffer->missingFrames = 0;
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
        memset(out, 0, size);
        return;
    }
    buffer->priming = false;
    // For 48k stereo, gently drain a sustained backlog or stretch a thin
    // reserve. Keep normal packets bit exact. Never change output duration.
    if (buffer->bytesPerMs == 192 && size == 1920) {
        unsigned ms = available / 192;
        // Retain headroom while late bursts recur; decay after 30s of stability.
        if (ms < 20 || (ms < 30 && buffer->primeMs >= 40)) buffer->reserveMs = 30000;
        else if (buffer->reserveMs) buffer->reserveMs -= 10;
        buffer->highMs = ms >= (buffer->reserveMs ? 100u : 70u) ? buffer->highMs + 10 : 0;
        int delta = buffer->highMs >= 100 ? (ms >= 96 ? 6 : 2) :
                    (ms >= 10 && ms < (buffer->reserveMs ? 40u : 20u) ? -2 : 0);
        if (delta) {
            unsigned frames = 480 + delta;
            int16_t src[486 * 2];
            unsigned offset = read % sizeof(buffer->bytes);
            unsigned n = frames * 4, first = sizeof(buffer->bytes) - offset;
            if (first > n) first = n;
            memcpy(src, buffer->bytes + offset, first);
            memcpy((uint8_t *)src + first, buffer->bytes, n - first);
            for (unsigned j = 0; j < 480; ++j) {
                unsigned pos = j * (frames - 1), index = pos / 479;
                int fraction = (int)(pos % 479);
                for (unsigned ch = 0; ch < 2; ++ch) {
                    int a = src[2 * index + ch];
                    int b = fraction ? src[2 * (index + 1) + ch] : a;
                    int16_t sample = (int16_t)(a + (b - a) * fraction / 479);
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
        buffer->primeMs = speaker ? 60 : (next > 60 ? 60 : next);
        buffer->cleanMs = 0;
        atomic_fetch_add_explicit(&buffer->missingFrames, (size - count) / 4, memory_order_relaxed);
    } else if (buffer->cleanMs < 15000) {
        buffer->cleanMs += size / buffer->bytesPerMs;
    }
}
