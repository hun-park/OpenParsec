#pragma once

#include <stdint.h>
#include <stdbool.h>

struct audio;

void audio_speaker(bool enabled);
void audio_reactivate(void);
void audio_hold_for_disconnect(void);
unsigned audio_underruns(void);
unsigned audio_depth_ms(void);
unsigned audio_missing_frames(void);
unsigned audio_adjusted_frames(void);
unsigned audio_prime_ms(void);
unsigned audio_silence_frames(void);
unsigned audio_drops(void);
unsigned audio_errors(void);
unsigned audio_peak_ms(void);
void audio_init(struct audio **ctx_out);
void audio_destroy(struct audio **ctx_out);
void audio_clear(struct audio **ctx_out);
void audio_cb(const int16_t *pcm, uint32_t frames, void *opaque);
void audio_mute(bool muted, const void *opaque);
void audio_hold(bool held, const void *opaque);


uint64_t stream_footprint(void);
double stream_cpu_seconds(void);
