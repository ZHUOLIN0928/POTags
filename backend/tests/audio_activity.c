// From backend/: cc -std=c11 -O2 -Wall -Wextra -Werror tests/audio_activity.c -o /tmp/pcm && /tmp/pcm
// Optional fixture (scripts/video-regression): ffmpeg -v error -i cuts.mp4 -t 5.7 -ac 1 -ar 16000 -f s16le - | /tmp/pcm cuts
// 3da79fe: the EOF path skipped the 200 ms tail and closed exact 1 s at 1.5 s.
// Only tests PCM windows; AVFoundation and Apple Speech must be checked on a Mac.
#include "../src/video_audio.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static void check_windows(void) {
    uint64_t pairs[4] = {0};
    POTagsAudioWindows w = { .pairs = pairs, .capacity = 2 };
    uint8_t raw[32001];
    uint8_t *pcm = raw + 1;
    memset(pcm, 0, 32000);
    potags_audio_push(&w, 0, pcm, 16000);
    potags_audio_finish(&w);
    assert(w.count == 0); // full silence

    memset(pcm, 0x20, 32000);
    potags_audio_push(&w, 16000, pcm, 1023);
    potags_audio_push(&w, 17023, pcm, 14977);
    potags_audio_push(&w, 88000, pcm, 3200);
    potags_audio_finish(&w);
    assert(w.count == 2);
    assert(pairs[0] == 1000 && pairs[1] == 2000); // exact window end, not 2500
    assert(pairs[2] == 5500 && pairs[3] == 5700); // PTS gap + 200ms tail
    potags_audio_push(&w, 98000, pcm, 16000);
    potags_audio_finish(&w);
    assert(w.count == 2); // cap

    w = (POTagsAudioWindows){ .pairs = pairs, .capacity = 2 };
    potags_audio_push(&w, -128, pcm, 1728);
    potags_audio_push(&w, 800, pcm, 2400); // overlap is not extra duration
    potags_audio_finish(&w);
    assert(w.count == 1 && pairs[0] == 0 && pairs[1] == 200);

    w = (POTagsAudioWindows){ .pairs = pairs, .capacity = 2 };
    for (size_t i = 0; i < 16000; i++) {
        pcm[2*i] = i < 8000 ? 163 : 164; // threshold ~163.84
        pcm[2*i + 1] = 0;
    }
    potags_audio_push(&w, 0, pcm, 16000);
    memset(pcm, 0, 32000);
    potags_audio_push(&w, 16000, pcm, 3200);
    potags_audio_finish(&w);
    assert(w.count == 1 && pairs[0] == 500 && pairs[1] == 1000);
}

static void check_cuts(void) {
    uint64_t pairs[8] = {0};
    POTagsAudioWindows w = { .pairs = pairs, .capacity = 4 };
    uint8_t buf[2048];
    size_t n;
    int64_t tick = 0;
    while ((n = fread(buf, 2, sizeof(buf) / 2, stdin)) > 0) {
        potags_audio_push(&w, tick, buf, n);
        tick += (int64_t)n;
    }
    assert(!ferror(stdin) && tick == 91200);
    assert(w.count == 1); // tail pending
    potags_audio_finish(&w);
    assert(w.count == 2 && pairs[0] == 1000 && pairs[1] == 2000);
    assert(pairs[2] == 5500 && pairs[3] == 5700);
    puts("cuts.mp4: [1000,2000), [5500,5700) ms");
}

static void check_long_track(void) {
    uint64_t pairs[2];
    POTagsAudioWindows w = { .pairs = pairs, .capacity = 1 };
    uint8_t pcm[32000];
    // Synthetic full-scale negative signal stress-tests integer accumulation.
    for (size_t i = 0; i < 16000; i++) {
        pcm[2*i] = 0;
        pcm[2*i + 1] = 128;
    }
    const clock_t start = clock();
    for (int i = 0; i < 3600; i++) potags_audio_push(&w, i * 16000, pcm, 16000);
    potags_audio_finish(&w);
    assert(w.count == 1 && pairs[0] == 0 && pairs[1] == 3600000);
    printf("1 h synthetic PCM energy only: %.2f ms CPU (no decode/ASR)\n",
           1000.0 * (clock() - start) / CLOCKS_PER_SEC);
}

int main(int argc, char **argv) {
    check_windows();
    check_long_track();
    if (argc == 2 && strcmp(argv[1], "cuts") == 0) check_cuts();
    return 0;
}
