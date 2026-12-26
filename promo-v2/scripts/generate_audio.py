#!/usr/bin/env python3
"""Punchy 126 BPM Apple-Keynote-style soundtrack + frame-synced SFX for POTags promo-v2."""

from __future__ import annotations

import argparse
import json
import math
import shutil
import subprocess
import wave
from pathlib import Path

import numpy as np

FPS = 60
BPM = 126.0
BEAT = 60.0 / BPM


def beat_time(beat: float) -> float:
    return (beat - 1.0) * BEAT


def env_exp(n: int, sr: int, attack: float, decay: float) -> np.ndarray:
    t = np.arange(n) / sr
    a = np.clip(t / max(attack, 1e-4), 0, 1)
    d = np.exp(-np.maximum(t - attack, 0) / max(decay, 1e-4))
    return a * d


def place(buf: np.ndarray, sig: np.ndarray, start: int) -> None:
    if start >= len(buf) or start + len(sig) <= 0:
        return
    s = max(start, 0)
    e = min(len(buf), start + len(sig))
    buf[s:e] += sig[s - start : e - start]


def midi(n: float) -> float:
    return 440.0 * (2.0 ** ((n - 69.0) / 12.0))


def kick(sr: int) -> np.ndarray:
    n = int(0.38 * sr)
    t = np.arange(n) / sr
    freq = 148 * np.exp(-t * 18) + 38
    phase = 2 * np.pi * np.cumsum(freq) / sr
    body = np.sin(phase) * np.exp(-t * 7.2)
    click = np.sin(2 * np.pi * 1800 * t) * np.exp(-t * 90) * 0.35
    sub = np.sin(2 * np.pi * 42 * t) * np.exp(-t * 5.5) * 0.55
    return (body + click + sub) * 0.95


def snare(sr: int) -> np.ndarray:
    n = int(0.22 * sr)
    t = np.arange(n) / sr
    noise = np.random.randn(n) * np.exp(-t * 18)
    tone = np.sin(2 * np.pi * 196 * t) * np.exp(-t * 14)
    return (0.62 * noise + 0.38 * tone) * 0.55


def clap(sr: int) -> np.ndarray:
    n = int(0.24 * sr)
    out = np.zeros(n)
    for delay, amp in ((0.0, 1.0), (0.012, 0.7), (0.023, 0.45)):
        s = int(delay * sr)
        burst = np.random.randn(n - s) * np.exp(-np.arange(n - s) / sr * 22)
        out[s:] += burst * amp
    return out * 0.28


def hat(sr: int, open_: bool = False) -> np.ndarray:
    n = int((0.16 if open_ else 0.045) * sr)
    t = np.arange(n) / sr
    noise = np.random.randn(n)
    # crude highpass
    noise = np.diff(noise, prepend=noise[0])
    decay = 14 if open_ else 55
    return noise * np.exp(-t * decay) * (0.12 if open_ else 0.09)


def rim(sr: int) -> np.ndarray:
    n = int(0.06 * sr)
    t = np.arange(n) / sr
    return (np.sin(2 * np.pi * 820 * t) + 0.4 * np.random.randn(n)) * np.exp(-t * 70) * 0.18


def bass_note(sr: int, freq: float, dur: float) -> np.ndarray:
    n = int(dur * sr)
    t = np.arange(n) / sr
    wave_ = 0.7 * np.sin(2 * np.pi * freq * t) + 0.25 * np.sin(2 * np.pi * freq * 2 * t)
    wave_ += 0.08 * np.tanh(2.2 * np.sin(2 * np.pi * freq * t))
    return wave_ * env_exp(n, sr, 0.008, dur * 0.55) * 0.42


def pluck(sr: int, freq: float, dur: float = 0.22) -> np.ndarray:
    n = int(dur * sr)
    t = np.arange(n) / sr
    sig = np.sin(2 * np.pi * freq * t) + 0.35 * np.sin(2 * np.pi * freq * 2 * t)
    sig += 0.12 * np.sin(2 * np.pi * freq * 3 * t)
    return sig * np.exp(-t * 14) * 0.16


def riser(sr: int, dur: float) -> np.ndarray:
    n = int(dur * sr)
    t = np.arange(n) / sr
    noise = np.random.randn(n)
    # rising band emphasis via amplitude + simple resonant sweep
    sweep = np.sin(2 * np.pi * (180 + 2400 * (t / dur) ** 1.6) * t)
    env = (t / dur) ** 1.8
    return (0.55 * noise * env + 0.45 * sweep * env) * 0.22


def whoosh(sr: int, dur: float = 0.28, reverse: bool = False) -> np.ndarray:
    n = int(dur * sr)
    t = np.arange(n) / sr
    noise = np.diff(np.random.randn(n), prepend=0)
    env = np.sin(np.pi * np.clip(t / dur, 0, 1)) ** 1.4
    sig = noise * env * 0.22
    return sig[::-1] if reverse else sig


def slam(sr: int) -> np.ndarray:
    n = int(0.18 * sr)
    t = np.arange(n) / sr
    body = np.sin(2 * np.pi * 90 * t) * np.exp(-t * 16)
    air = np.diff(np.random.randn(n), prepend=0) * np.exp(-t * 28)
    return (0.7 * body + 0.3 * air) * 0.45


def keystroke(sr: int) -> np.ndarray:
    n = int(0.045 * sr)
    t = np.arange(n) / sr
    click = np.sin(2 * np.pi * 2400 * t) * np.exp(-t * 140)
    thud = np.sin(2 * np.pi * 180 * t) * np.exp(-t * 70)
    noise = np.random.randn(n) * np.exp(-t * 90) * 0.25
    return (0.55 * click + 0.35 * thud + noise) * 0.28


def glass_pop(sr: int) -> np.ndarray:
    n = int(0.16 * sr)
    t = np.arange(n) / sr
    sig = np.sin(2 * np.pi * 1480 * t) * np.exp(-t * 22)
    sig += 0.4 * np.sin(2 * np.pi * 2220 * t) * np.exp(-t * 28)
    return sig * 0.18


def snap(sr: int) -> np.ndarray:
    n = int(0.08 * sr)
    t = np.arange(n) / sr
    return (np.random.randn(n) * np.exp(-t * 80) + np.sin(2 * np.pi * 640 * t) * np.exp(-t * 50)) * 0.22


def bell(sr: int) -> np.ndarray:
    n = int(1.8 * sr)
    t = np.arange(n) / sr
    sig = np.sin(2 * np.pi * 523.25 * t) * np.exp(-t * 1.6)
    sig += 0.45 * np.sin(2 * np.pi * 784.0 * t) * np.exp(-t * 2.1)
    sig += 0.2 * np.sin(2 * np.pi * 1046.5 * t) * np.exp(-t * 2.8)
    return sig * 0.22


def sidechain(signal: np.ndarray, kicks_at: list[int], sr: int, amount: float = 0.62) -> np.ndarray:
    env = np.ones_like(signal)
    length = int(0.22 * sr)
    duck = 1.0 - amount * np.exp(-np.arange(length) / sr * 14)
    for k in kicks_at:
        e = min(len(env), k + length)
        if k < len(env):
            env[k:e] *= duck[: e - k]
    return signal * env


def integrated_lufs(stereo: np.ndarray, sr: int) -> float:
    """Fast K-weighting approximation via FFT high-shelf + highpass."""
    mono = 0.5 * (stereo[:, 0] + stereo[:, 1])
    n = len(mono)
    spec = np.fft.rfft(mono)
    freqs = np.fft.rfftfreq(n, 1.0 / sr)
    # highpass ~38 Hz and gentle high shelf above 1.5 kHz
    hp = freqs / np.sqrt(freqs**2 + 38.0**2)
    shelf = 1.0 + 0.55 * (freqs / (freqs + 1500.0))
    weighted = np.fft.irfft(spec * hp * shelf, n=n)
    ms = float(np.mean(weighted**2) + 1e-12)
    return -0.691 + 10 * math.log10(ms)


def brickwall(stereo: np.ndarray, ceiling: float = 0.79) -> np.ndarray:
    peak = np.max(np.abs(stereo)) + 1e-12
    if peak > ceiling:
        stereo = stereo * (ceiling / peak)
    # Gentle soft clip, then a hard sample ceiling so inter-sample peaks stay in range.
    clipped = np.tanh(stereo * 1.02) / math.tanh(1.02)
    peak = np.max(np.abs(clipped)) + 1e-12
    if peak > ceiling:
        clipped = clipped * (ceiling / peak)
    return clipped


def chord_for_act(beat: int) -> list[int]:
    # MIDI roots / color tones per act
    if beat < 13:
        return [45, 52, 57, 60]  # A minor
    if beat < 32:
        return [41, 48, 53, 57]  # F
    if beat < 59:
        return [43, 50, 55, 59]  # G
    if beat < 83:
        return [40, 47, 52, 55]  # E
    if beat < 101:
        return [45, 52, 57, 64]  # A
    return [38, 45, 50, 57]  # D


def synthesize(duration: float, sr: int, bpm: float) -> tuple[np.ndarray, list[dict]]:
    np.random.seed(26)
    n = int(duration * sr)
    drums = np.zeros(n)
    music = np.zeros(n)
    sfx = np.zeros(n)
    events: list[dict] = []
    beat_dur = 60.0 / bpm
    total_beats = int(duration / beat_dur) + 2
    hard_cut = beat_time(109)
    hard_cut_i = int(hard_cut * sr)
    kick_times: list[int] = []

    kick_s = kick(sr)
    snare_s = snare(sr)
    clap_s = clap(sr)
    rim_s = rim(sr)

    for b in range(1, total_beats + 1):
        t0 = beat_time(b)
        if t0 >= hard_cut:
            break
        i0 = int(t0 * sr)
        # four on the floor
        place(drums, kick_s, i0)
        kick_times.append(i0)
        # snare/clap on 2 and 4
        if b % 2 == 0:
            place(drums, snare_s, i0)
            place(drums, clap_s, i0 + int(0.004 * sr))
        if b % 4 == 3:
            place(drums, rim_s, i0 + int(0.5 * beat_dur * sr))
        # 16th hats
        for k in range(4):
            ht = t0 + k * (beat_dur / 4)
            if ht >= hard_cut:
                break
            open_ = k == 3 and b % 2 == 0
            vel = 1.0 if k == 0 else (0.55 if k == 2 else 0.38)
            if 32 <= b < 59:
                vel *= 1.15
            place(drums, hat(sr, open_) * vel, int(ht * sr))

        chord = chord_for_act(b)
        root = midi(chord[0] - 12)
        fifth = midi(chord[0] - 5)
        note = root if b % 2 == 1 else fifth
        if b >= 44 and b < 59:
            note = midi(chord[(b // 1) % len(chord)] - 12)
        place(music, bass_note(sr, note, beat_dur * 0.92), i0)

        # arps in act 3 and 6
        if 32 <= b < 59 or 101 <= b < 109:
            for k, deg in enumerate(chord):
                pt = t0 + k * (beat_dur / 4)
                if pt < hard_cut:
                    place(music, pluck(sr, midi(deg + 12), 0.18), int(pt * sr))

    music = sidechain(music, kick_times, sr, 0.68)
    drums = drums  # keep punch

    def add_sfx(name: str, beat: float, sig: np.ndarray, pan: float = 0.0) -> None:
        t = beat_time(beat)
        events.append(
            {
                "name": name,
                "beat": beat,
                "frame": int(round(t * FPS)),
                "time": round(t, 4),
            }
        )
        place(sfx, sig, int(t * sr))

    add_sfx("slam-memories", 1, slam(sr))
    add_sfx("whoosh-zero", 3, whoosh(sr, 0.26))
    add_sfx("whoosh-recall", 5, whoosh(sr, 0.24, reverse=True))
    add_sfx("slice-a", 7, whoosh(sr, 0.12))
    add_sfx("slice-b", 7.5, snap(sr))
    add_sfx("slice-c", 8, whoosh(sr, 0.12, reverse=True))
    add_sfx("meet-sweep", 9, whoosh(sr, 0.4))
    add_sfx("riser-hero", 11, riser(sr, beat_dur * 2))
    add_sfx("hero-impact", 13, slam(sr) * 1.2)
    add_sfx("hero-whoosh", 13, whoosh(sr, 0.45))

    add_sfx("riser-search", 30, riser(sr, beat_dur * 2))
    for i, ch in enumerate("neon"):
        add_sfx(f"key-neon-{ch}", 32 + i * 0.18, keystroke(sr))
    add_sfx("slice-neon", 33.1, whoosh(sr, 0.3))
    add_sfx("card-pop-1", 33.4, glass_pop(sr))
    add_sfx("card-pop-2", 33.7, glass_pop(sr))
    add_sfx("card-pop-3", 34.0, glass_pop(sr))

    add_sfx("whip-mountain", 38, whoosh(sr, 0.32, reverse=True))
    for i, ch in enumerate("mountain"):
        add_sfx(f"key-mtn-{ch}", 38.15 + i * 0.12, keystroke(sr))
    add_sfx("slice-mountain", 39.2, whoosh(sr, 0.28, reverse=True))

    add_sfx("split-coffee", 44, snap(sr))
    for i, ch in enumerate("coffee"):
        add_sfx(f"key-coffee-{ch}", 44.1 + i * 0.1, keystroke(sr))
    add_sfx("split-cat", 46, snap(sr))
    for i, ch in enumerate("cat"):
        add_sfx(f"key-cat-{ch}", 46.1 + i * 0.1, keystroke(sr))
    add_sfx("tri-1", 50, snap(sr))
    add_sfx("tri-2", 51, snap(sr))
    add_sfx("tri-3", 52, snap(sr))
    add_sfx("search-punch", 54, slam(sr))

    add_sfx("riser-ai", 57, riser(sr, beat_dur * 2))
    add_sfx("dolly-ai", 59, whoosh(sr, 0.4))
    for i, beat in enumerate((61, 62, 63, 64, 65)):
        add_sfx(f"tag-pop-{i}", beat, glass_pop(sr))
    add_sfx("flip-video", 70, whoosh(sr, 0.36, reverse=True))

    add_sfx("riser-arch", 81, riser(sr, beat_dur * 2))
    for i, beat in enumerate((83, 84, 85, 86, 87)):
        add_sfx(f"spec-snap-{i}", beat, snap(sr))
    add_sfx("fan-out", 90, whoosh(sr, 0.42))
    add_sfx("data-beam", 91, glass_pop(sr))

    for beat in range(101, 109):
        add_sfx(f"gallery-{beat}", beat, whoosh(sr, 0.16, reverse=beat % 2 == 0))
    add_sfx("riser-drop", 107, riser(sr, beat_dur * 2))
    add_sfx("hard-drop", 109, slam(sr) * 1.4)
    add_sfx("end-bell", 109.15, bell(sr))

    mix = drums * 0.95 + music * 0.9 + sfx * 1.05
    # mute groove after hard cut, keep bell/tail
    fade = np.ones(n)
    cut = hard_cut_i
    fade[cut:] = 0.0
    mix = mix * fade
    # end slate tail
    tail = np.zeros(n)
    place(tail, bell(sr), int((hard_cut + 0.04) * sr))
    mix = mix + tail * 0.9

    # stereo
    delay = int(0.012 * sr)
    left = mix.copy()
    right = mix.copy()
    right[delay:] = 0.86 * mix[delay:] + 0.14 * mix[:-delay]
    left[:-delay] = 0.86 * mix[:-delay] + 0.14 * mix[delay:]
    stereo = np.stack([left, right], axis=1)

    # normalize toward -14 LUFS
    for _ in range(4):
        lufs = integrated_lufs(stereo, sr)
        gain = 10 ** ((-14.0 - lufs) / 20.0)
        stereo *= gain
        stereo = brickwall(stereo, 0.79)
    return stereo.astype(np.float32), events


def write_wav(path: Path, stereo: np.ndarray, sr: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    pcm = np.clip(stereo, -1, 1)
    pcm_i16 = (pcm * 32767.0).astype(np.int16)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(pcm_i16.tobytes())


def master_with_ffmpeg(path: Path) -> None:
    """Two-pass EBU R128 master to -14 LUFS with a -1.5 dBTP ceiling."""
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        return
    probe = subprocess.run(
        [
            ffmpeg,
            "-hide_banner",
            "-i",
            str(path),
            "-af",
            "loudnorm=I=-14:TP=-1.5:LRA=11:print_format=json",
            "-f",
            "null",
            "-",
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    stderr = probe.stderr
    start = stderr.rfind("{")
    end = stderr.rfind("}")
    if start < 0 or end < 0:
        raise RuntimeError("ffmpeg loudnorm did not return measurement JSON")
    measured = json.loads(stderr[start : end + 1])
    tmp = path.with_suffix(".loudnorm.wav")
    filt = (
        "loudnorm=I=-14:TP=-1.5:LRA=11:"
        f"measured_I={measured['input_i']}:"
        f"measured_TP={measured['input_tp']}:"
        f"measured_LRA={measured['input_lra']}:"
        f"measured_thresh={measured['input_thresh']}:"
        f"offset={measured['target_offset']}:"
        "linear=true:print_format=summary"
    )
    subprocess.run(
        [
            ffmpeg,
            "-y",
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            str(path),
            "-af",
            filt,
            "-ar",
            "48000",
            "-c:a",
            "pcm_s16le",
            str(tmp),
        ],
        check=True,
    )
    tmp.replace(path)


def main() -> None:
    parser = argparse.ArgumentParser()
    root = Path(__file__).resolve().parents[1]
    parser.add_argument("--out", default=str(root / "public" / "audio" / "soundtrack.wav"))
    parser.add_argument("--duration", type=float, default=54.0)
    parser.add_argument("--bpm", type=float, default=126.0)
    parser.add_argument("--sr", type=int, default=48000)
    args = parser.parse_args()

    stereo, events = synthesize(args.duration, args.sr, args.bpm)
    out = Path(args.out)
    write_wav(out, stereo, args.sr)
    master_with_ffmpeg(out)
    with wave.open(str(out), "rb") as wf:
        mastered = np.frombuffer(wf.readframes(wf.getnframes()), dtype=np.int16).astype(np.float32)
        mastered = mastered.reshape(-1, wf.getnchannels()) / 32768.0
    peak = float(np.max(np.abs(mastered)))
    lufs = integrated_lufs(mastered, args.sr)
    meta = {
        "path": str(out),
        "duration": args.duration,
        "sampleRate": args.sr,
        "channels": 2,
        "peak": peak,
        "lufs": lufs,
        "events": events,
    }
    map_path = out.with_name("sfx-map.json")
    map_path.write_text(json.dumps(meta, indent=2))
    print(json.dumps({k: meta[k] for k in ("path", "duration", "sampleRate", "peak", "lufs")}, indent=2))
    print(f"sfx events: {len(events)} -> {map_path}")


if __name__ == "__main__":
    main()
