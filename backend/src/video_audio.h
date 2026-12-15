// Portable energy detector shared by AVAssetReader and the synthetic PCM tests.
// Input: mono signed 16-bit little-endian PCM. PTS is in 16 kHz sample ticks.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { POTAGS_AUDIO_HZ = 16000, POTAGS_WINDOW = POTAGS_AUDIO_HZ / 2 };

typedef struct {
    uint64_t *pairs; // caller owns 2 * capacity slots
    size_t capacity, count;
    uint64_t next, start, energy;
    size_t pending;
    bool active;
} POTagsAudioWindows;

static inline void potags_audio_close(POTagsAudioWindows *w, uint64_t end) {
    if (w->active && w->count < w->capacity) {
        w->pairs[2 * w->count] = w->start / 16;
        w->pairs[2 * w->count + 1] = (end + 15) / 16;
        w->count++;
    }
    w->active = false;
}

static inline void potags_audio_classify(POTagsAudioWindows *w) {
    if (!w->pending) return;
    // RMS >= 0.005 (1/200), with at most 8000 * 32768² * 40000 < 2^59.
    uint64_t start = w->next - w->pending;
    if (w->energy * 40000 >= UINT64_C(32768) * 32768 * w->pending) {
        if (!w->active) w->start = start;
        w->active = true;
    } else {
        potags_audio_close(w, start);
    }
    w->energy = 0;
    w->pending = 0;
}

static inline void potags_audio_finish(POTagsAudioWindows *w) {
    potags_audio_classify(w);
    potags_audio_close(w, w->next);
}

static inline void potags_audio_push(POTagsAudioWindows *w, int64_t pts,
                                     const uint8_t *pcm, size_t samples) {
    // Trim negative priming samples and avoid counting overlapping packets twice.
    if (pts < 0) {
        uint64_t skip = (uint64_t)(-(pts + 1)) + 1;
        if (skip >= samples) return;
        pcm += 2 * skip;
        samples -= skip;
        pts = 0;
    }
    uint64_t tick = (uint64_t)pts;
    // Ignore single-tick timestamp rounding on consecutive packets.
    if (w->next && (tick + 1 == w->next || tick == w->next + 1)) tick = w->next;
    if (tick < w->next) {
        uint64_t skip = w->next - tick;
        if (skip >= samples) return;
        pcm += 2 * skip;
        samples -= skip;
    } else if (tick > w->next) {
        potags_audio_finish(w);
        w->next = tick;
    }
    while (samples && w->count < w->capacity) {
        size_t n = POTAGS_WINDOW - w->pending;
        if (n > samples) n = samples;
        uint64_t energy = 0;
        for (size_t i = 0; i < n; i++) {
            // Do not assume the block's pointer is aligned for int16_t.
            int32_t s = (int16_t)(pcm[2*i] | (pcm[2*i + 1] << 8));
            energy += (uint64_t)(s * s);
        }
        w->energy += energy;
        w->pending += n;
        w->next += n;
        pcm += 2 * n;
        samples -= n;
        if (w->pending == POTAGS_WINDOW) potags_audio_classify(w);
    }
}
