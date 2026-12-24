#include "audio.h"
#include "PlaybackBuffer.h"
#include <AudioToolbox/AudioToolbox.h>
#include <os/lock.h>
#include <stdlib.h>

// Parsec supplies 48 kHz stereo S16 PCM. Each output buffer has one owner
// until AudioQueue returns it. Keep control operations off the output thread.
enum { bytesPerMs = 192, chunk = 10 * bytesPerMs, outputCount = 3 };
struct audio {
    AudioQueueRef queue;
    AudioQueueBufferRef output[outputCount];
    PlaybackBuffer pcm;
    os_unfair_lock control;
    atomic_bool running;
    bool muted, held;
};

static atomic_bool speaker;
static atomic_uint drops, errors, peak;
static struct audio *current;

unsigned audio_underruns(void) { return current ? atomic_load(&current->pcm.underruns) : 0; }
unsigned audio_depth_ms(void) {
    if (!current) return 0;
    unsigned r = atomic_load(&current->pcm.read);
    unsigned depth = atomic_load(&current->pcm.written) - r;
    return depth > 120 * bytesPerMs ? 0 : depth / bytesPerMs;
}
unsigned audio_missing_frames(void) { return current ? atomic_load(&current->pcm.missingFrames) : 0; }
unsigned audio_adjusted_frames(void) { return current ? atomic_load(&current->pcm.adjustedFrames) : 0; }
unsigned audio_silence_frames(void) { return current ? atomic_load(&current->pcm.silenceFrames) : 0; }
unsigned audio_prime_ms(void) { return current ? atomic_load(&current->pcm.primeMs) : 0; }
unsigned audio_drops(void) { return atomic_load(&drops); }
unsigned audio_errors(void) { return atomic_load(&errors); }
unsigned audio_peak_ms(void) { return atomic_load(&peak) / bytesPerMs; }
void audio_speaker(bool enabled) { atomic_store(&speaker, enabled); }

static void fill(void *opaque, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    struct audio *ctx = opaque;
    if (!atomic_load(&ctx->running)) return;
    PullPlayback(&ctx->pcm, buffer->mAudioData, chunk, atomic_load(&speaker));
    buffer->mAudioDataByteSize = chunk;
    if (AudioQueueEnqueueBuffer(queue, buffer, 0, NULL) != noErr)
        atomic_fetch_add(&errors, 1);
}

static void stop(struct audio *ctx) {
    if (atomic_exchange(&ctx->running, false)) AudioQueueStop(ctx->queue, true);
    ResetPlayback(&ctx->pcm, bytesPerMs);
}

void audio_init(struct audio **out) {
    struct audio *ctx = *out = calloc(1, sizeof(*ctx));
    if (!ctx) return;
    current = ctx;
    ResetPlayback(&ctx->pcm, bytesPerMs);
    AudioStreamBasicDescription format = {
        .mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
        .mChannelsPerFrame = 2, .mBitsPerChannel = 16
    };
    if (AudioQueueNewOutput(&format, fill, ctx, NULL, NULL, 0, &ctx->queue) != noErr) {
        atomic_fetch_add(&errors, 1);
        return;
    }
    for (int i = 0; i < outputCount; i++) {
        if (AudioQueueAllocateBuffer(ctx->queue, chunk, &ctx->output[i]) != noErr) {
            AudioQueueDispose(ctx->queue, true);
            ctx->queue = NULL;
            atomic_fetch_add(&errors, 1);
            return;
        }
    }
}

void audio_clear(struct audio **out) {
    if (!out || !*out) return;
    struct audio *ctx = *out;
    os_unfair_lock_lock(&ctx->control);
    stop(ctx);
    ctx->held = false;
    atomic_store(&speaker, false);
    atomic_store(&drops, 0);
    atomic_store(&errors, 0);
    atomic_store(&peak, 0);
    os_unfair_lock_unlock(&ctx->control);
}

void audio_destroy(struct audio **out) {
    if (!out || !*out) return;
    struct audio *ctx = *out;
    current = NULL;
    audio_clear(out);
    if (ctx->queue) AudioQueueDispose(ctx->queue, true);
    free(ctx);
    *out = NULL;
}

void audio_cb(const int16_t *pcm, uint32_t frames, void *opaque) {
    struct audio *ctx = opaque;
    if (!ctx || !ctx->queue || !pcm || !frames) return;
    os_unfair_lock_lock(&ctx->control);
    if (!ctx->muted && !ctx->held) {
        unsigned depth = frames > 3840 ? 0 : PushPlayback(&ctx->pcm, pcm, frames * 4);
        if (!depth) atomic_fetch_add(&drops, 1);
        if (depth > atomic_load(&peak)) atomic_store(&peak, depth);
        if (!atomic_load(&ctx->running) && depth >= (outputCount + 2) * chunk) {
            atomic_store(&ctx->running, true);
            for (int i = 0; i < outputCount; i++) fill(ctx, ctx->queue, ctx->output[i]);
            if (AudioQueueStart(ctx->queue, NULL) != noErr) {
                atomic_fetch_add(&errors, 1);
                stop(ctx);
            }
        }
    }
    os_unfair_lock_unlock(&ctx->control);
}

void audio_reactivate(void) {
    struct audio *ctx = current;
    if (!ctx) return;
    os_unfair_lock_lock(&ctx->control);
    if (atomic_load(&ctx->running) && AudioQueueStart(ctx->queue, NULL) != noErr) {
        atomic_fetch_add(&errors, 1);
        stop(ctx);
    }
    os_unfair_lock_unlock(&ctx->control);
}

static void changeFlag(struct audio *ctx, bool muteFlag, bool value) {
    if (!ctx) return;
    os_unfair_lock_lock(&ctx->control);
    bool *flag = muteFlag ? &ctx->muted : &ctx->held;
    if (*flag != value && value) stop(ctx);
    *flag = value;
    os_unfair_lock_unlock(&ctx->control);
}

void audio_hold_for_disconnect(void) { changeFlag(current, false, true); }
void audio_mute(bool muted, const void *opaque) { changeFlag((struct audio *)opaque, true, muted); }
void audio_hold(bool held, const void *opaque) { changeFlag((struct audio *)opaque, false, held); }

#include <mach/mach.h>
#include <sys/resource.h>

uint64_t stream_footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS ||
        count < TASK_VM_INFO_REV1_COUNT) return 0;
    return info.phys_footprint;
}

double stream_cpu_seconds(void) {
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage)) return 0;
    return usage.ru_utime.tv_sec + usage.ru_stime.tv_sec +
           (usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6;
}
