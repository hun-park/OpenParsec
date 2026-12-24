#pragma once
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// One Opus producer, one SDL consumer. The power-of-two storage also
// keeps the offset continuous across unsigned counter wraparound.
typedef struct {
    uint8_t bytes[131072];
    atomic_uint written, read, underruns;
    unsigned bytesPerMs;
    unsigned primeMs;
    bool priming;
} PlaybackBuffer;

static inline void ResetPlayback(PlaybackBuffer *buffer, unsigned bytesPerMs) {
    atomic_store(&buffer->written, 0);
    atomic_store(&buffer->read, 0);
    atomic_store(&buffer->underruns, 0);
    buffer->bytesPerMs = bytesPerMs;
    buffer->primeMs = 20;
    buffer->priming = true;
}

// Return the resulting depth, or zero when playback has stalled and the
// next packet would exceed the latency budget.
static inline unsigned PushPlayback(PlaybackBuffer *buffer, const void *data, unsigned count) {
    unsigned written = atomic_load_explicit(&buffer->written, memory_order_relaxed);
    unsigned used = written - atomic_load_explicit(&buffer->read, memory_order_acquire);
    if (count > sizeof(buffer->bytes) - used || used + count > 80 * buffer->bytesPerMs) return 0;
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
        buffer->primeMs = speaker ? 40 : 20;
    }
}
