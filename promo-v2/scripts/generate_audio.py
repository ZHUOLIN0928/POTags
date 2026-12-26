#!/usr/bin/env python3
"""POTags promo-v2 soundtrack + frame-synced SFX synthesizer.

Timing is law (see promo-v2/CONTRACT.md and src/lib/timing.ts):
  54.000 s, 126 BPM, 60 fps, 3240 frames
  Beat N frame = round((N-1) * 3600 / 126)
  Hard cut Beat 109 = frame 3086
"""

from __future__ import annotations

import argparse
import json
import math
import wave
from collections import deque
from pathlib import Path

import numpy as np

FPS = 60
DEFAULT_DURATION = 54.0
DEFAULT_BPM = 126.0
DEFAULT_SR = 48000
HARD_CUT_BEAT = 109
TARGET_LUFS = -14.0
TRUE_PEAK_CEILING_DB = -1.0

# ITU-R BS.1770-4 K-weighting coefficients at 48 kHz.
K_SHELF_B = (1.53512485958697, -2.69169618940638, 1.19839281085285)
K_SHELF_A = (1.0, -1.69065929318241, 0.73248077421585)
K_HP_B = (1.0, -2.0, 1.0)
K_HP_A = (1.0, -1.99004745483398, 0.99007225036621)


def beat_frame(beat: float, bpm: float = DEFAULT_BPM, fps: int = FPS) -> int:
    return int(round(((beat - 1.0) * 60.0 * fps) / bpm))


def midi_hz(note: float) -> float:
    return 440.0 * (2.0 ** ((note - 69.0) / 12.0))


def db_to_lin(db: float) -> float:
    return 10.0 ** (db / 20.0)


def lin_to_db(x: float) -> float:
    return 20.0 * math.log10(max(x, 1e-12))


def env_exp(n: int, sr: int, tau: float) -> np.ndarray:
    t = np.arange(n, dtype=np.float64) / sr
    return np.exp(-t / max(tau, 1e-6))


def fade_out(x: np.ndarray, n_fade: int) -> np.ndarray:
    if n_fade <= 1 or len(x) == 0:
        return x
    n_fade = min(n_fade, len(x))
    y = x.copy()
    y[-n_fade:] *= np.linspace(1.0, 0.0, n_fade)
    return y


def one_pole_lp(x: np.ndarray, cutoff: float, sr: int) -> np.ndarray:
    if len(x) == 0:
        return x
    a = math.exp(-2.0 * math.pi * cutoff / sr)
    y = np.empty_like(x)
    acc = 0.0
    b = 1.0 - a
    for i, sample in enumerate(x):
        acc = b * sample + a * acc
        y[i] = acc
    return y


def one_pole_hp(x: np.ndarray, cutoff: float, sr: int) -> np.ndarray:
    return x - one_pole_lp(x, cutoff, sr)


def biquad(x: np.ndarray, b: tuple[float, float, float], a: tuple[float, float, float]) -> np.ndarray:
    b0, b1, b2 = b
    _, a1, a2 = a
    y = np.empty_like(x)
    x1 = x2 = y1 = y2 = 0.0
    for i, xn in enumerate(x):
        yn = b0 * xn + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        y[i] = yn
        x2 = x1
        x1 = xn
        y2 = y1
        y1 = yn
    return y


def butter_lp_biquad(cutoff: float, sr: int, q: float = 0.707) -> tuple[tuple[float, float, float], tuple[float, float, float]]:
    w0 = 2.0 * math.pi * cutoff / sr
    cos_w = math.cos(w0)
    sin_w = math.sin(w0)
    alpha = sin_w / (2.0 * q)
    b0 = (1.0 - cos_w) / 2.0
    b1 = 1.0 - cos_w
    b2 = (1.0 - cos_w) / 2.0
    a0 = 1.0 + alpha
    a1 = -2.0 * cos_w
    a2 = 1.0 - alpha
    return (b0 / a0, b1 / a0, b2 / a0), (1.0, a1 / a0, a2 / a0)


def butter_hp_biquad(cutoff: float, sr: int, q: float = 0.707) -> tuple[tuple[float, float, float], tuple[float, float, float]]:
    w0 = 2.0 * math.pi * cutoff / sr
    cos_w = math.cos(w0)
    sin_w = math.sin(w0)
    alpha = sin_w / (2.0 * q)
    b0 = (1.0 + cos_w) / 2.0
    b1 = -(1.0 + cos_w)
    b2 = (1.0 + cos_w) / 2.0
    a0 = 1.0 + alpha
    a1 = -2.0 * cos_w
    a2 = 1.0 - alpha
    return (b0 / a0, b1 / a0, b2 / a0), (1.0, a1 / a0, a2 / a0)


def bandpass_noise(n: int, sr: int, lo: float, hi: float, rng: np.random.Generator) -> np.ndarray:
    noise = rng.standard_normal(n)
    hp_b, hp_a = butter_hp_biquad(lo, sr)
    lp_b, lp_a = butter_lp_biquad(min(hi, sr * 0.45), sr)
    return biquad(biquad(noise, hp_b, hp_a), lp_b, lp_a)


def pan_gains(pan: float) -> tuple[float, float]:
    pan = float(np.clip(pan, -1.0, 1.0))
    angle = (pan + 1.0) * 0.25 * math.pi
    return math.cos(angle), math.sin(angle)


def place_mono(bus: np.ndarray, sig: np.ndarray, start: int, gain: float = 1.0, pan: float = 0.0) -> None:
    if start >= len(bus) or len(sig) == 0:
        return
    if start < 0:
        sig = sig[-start:]
        start = 0
    end = min(len(bus), start + len(sig))
    sl = sig[: end - start] * gain
    gl, gr = pan_gains(pan)
    bus[start:end, 0] += sl * gl
    bus[start:end, 1] += sl * gr


def place_stereo(bus: np.ndarray, left: np.ndarray, right: np.ndarray, start: int, gain: float = 1.0) -> None:
    if start >= len(bus):
        return
    n = min(len(left), len(right), len(bus) - max(start, 0))
    if start < 0:
        left = left[-start:]
        right = right[-start:]
        n = min(len(left), len(right), len(bus))
        start = 0
    if n <= 0:
        return
    bus[start : start + n, 0] += left[:n] * gain
    bus[start : start + n, 1] += right[:n] * gain


def soft_clip(x: np.ndarray, drive: float = 1.0) -> np.ndarray:
    return np.tanh(x * drive)


# ---------------------------------------------------------------------------
# Drum / instrument one-shots
# ---------------------------------------------------------------------------

def synth_kick(sr: int, rng: np.random.Generator) -> np.ndarray:
    dur = 0.32
    n = int(dur * sr)
    t = np.arange(n, dtype=np.float64) / sr
    freq = 48.0 + 132.0 * np.exp(-t / 0.028)
    phase = 2.0 * np.pi * np.cumsum(freq) / sr
    body = np.sin(phase) * np.exp(-t / 0.16)
    sub = np.sin(2.0 * np.pi * 46.0 * t) * np.exp(-t / 0.22)
    click_tone = np.sin(2.0 * np.pi * 2100.0 * t) * np.exp(-t / 0.0035)
    click_noise = rng.standard_normal(n) * np.exp(-t / 0.0028)
    click_noise = one_pole_hp(click_noise, 2500.0, sr)
    kick = 0.82 * body + 0.34 * sub + 0.22 * click_tone + 0.12 * click_noise
    kick = soft_clip(kick, 1.20)
    return fade_out(kick, int(0.012 * sr))


def synth_snare(sr: int, rng: np.random.Generator) -> np.ndarray:
    n = int(0.22 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    tone = np.sin(2.0 * np.pi * 186.0 * t) * np.exp(-t / 0.07)
    tone += 0.45 * np.sin(2.0 * np.pi * 332.0 * t) * np.exp(-t / 0.045)
    noise = bandpass_noise(n, sr, 1200.0, 9000.0, rng) * np.exp(-t / 0.055)
    snap = rng.standard_normal(n) * np.exp(-t / 0.008)
    snap = one_pole_hp(snap, 4000.0, sr)
    snare = 0.55 * tone + 0.72 * noise + 0.22 * snap
    return fade_out(soft_clip(snare, 1.2), int(0.01 * sr))


def synth_clap(sr: int, rng: np.random.Generator) -> np.ndarray:
    n = int(0.24 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    clap = np.zeros(n, dtype=np.float64)
    for delay_ms, amp in ((0.0, 1.0), (11.0, 0.72), (21.0, 0.5), (32.0, 0.28)):
        d = int(delay_ms * 0.001 * sr)
        burst_n = n - d
        burst = bandpass_noise(burst_n, sr, 900.0, 7000.0, rng)
        env = np.exp(-np.arange(burst_n) / sr / 0.028)
        clap[d:] += amp * burst * env
    body = bandpass_noise(n, sr, 400.0, 2500.0, rng) * np.exp(-t / 0.08) * 0.25
    return fade_out(soft_clip(clap + body, 1.15), int(0.012 * sr))


def synth_rim(sr: int, rng: np.random.Generator) -> np.ndarray:
    n = int(0.07 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    ping = np.sin(2.0 * np.pi * 980.0 * t) * np.exp(-t / 0.012)
    ping += 0.5 * np.sin(2.0 * np.pi * 1680.0 * t) * np.exp(-t / 0.008)
    noise = one_pole_hp(rng.standard_normal(n), 3500.0, sr) * np.exp(-t / 0.006)
    return fade_out(0.7 * ping + 0.35 * noise, int(0.004 * sr))


def synth_hat(sr: int, rng: np.random.Generator, open_hat: bool = False) -> np.ndarray:
    dur = 0.18 if open_hat else 0.045
    tau = 0.07 if open_hat else 0.016
    n = int(dur * sr)
    t = np.arange(n, dtype=np.float64) / sr
    noise = rng.standard_normal(n)
    noise = one_pole_hp(noise, 7000.0, sr)
    noise = one_pole_hp(noise, 8500.0, sr)
    metal = (
        np.sin(2.0 * np.pi * 7840.0 * t)
        + 0.6 * np.sin(2.0 * np.pi * 10420.0 * t)
        + 0.4 * np.sin(2.0 * np.pi * 12480.0 * t)
    )
    hat = (0.78 * noise + 0.22 * metal) * np.exp(-t / tau)
    return fade_out(hat, int(0.004 * sr))


def synth_shaker(sr: int, rng: np.random.Generator) -> np.ndarray:
    n = int(0.06 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    noise = bandpass_noise(n, sr, 5000.0, 12000.0, rng)
    return fade_out(noise * np.exp(-t / 0.02), int(0.004 * sr))


def synth_bass_note(sr: int, freq: float, dur: float) -> np.ndarray:
    n = int(dur * sr)
    t = np.arange(n, dtype=np.float64) / sr
    saw = 2.0 * ((t * freq) % 1.0) - 1.0
    square = np.sign(np.sin(2.0 * np.pi * freq * t))
    sub = np.sin(2.0 * np.pi * freq * t)
    raw = 0.42 * saw + 0.18 * square + 0.70 * sub
    filtered = one_pole_lp(raw, min(420.0, freq * 6.0), sr)
    filtered = one_pole_lp(filtered, min(680.0, freq * 8.0), sr)
    attack = np.minimum(1.0, t / 0.008)
    release = np.exp(-np.maximum(t - (dur - 0.04), 0.0) / 0.03)
    body = np.exp(-t / (dur * 0.85))
    note = soft_clip(filtered * attack * release * (0.55 + 0.45 * body), 1.25)
    return fade_out(note, int(0.01 * sr))


def synth_chord_stab(sr: int, freqs: list[float], dur: float) -> tuple[np.ndarray, np.ndarray]:
    n = int(dur * sr)
    t = np.arange(n, dtype=np.float64) / sr
    left = np.zeros(n, dtype=np.float64)
    right = np.zeros(n, dtype=np.float64)
    for i, f in enumerate(freqs):
        det_l = f * (1.0 - 0.004)
        det_r = f * (1.0 + 0.004)
        saw_l = 2.0 * ((t * det_l) % 1.0) - 1.0
        saw_r = 2.0 * ((t * det_r) % 1.0) - 1.0
        sine = np.sin(2.0 * np.pi * f * t)
        amp = 0.22 / (1.0 + 0.15 * i)
        left += amp * (0.62 * saw_l + 0.38 * sine)
        right += amp * (0.62 * saw_r + 0.38 * sine)
    left = one_pole_lp(left, 2200.0, sr)
    right = one_pole_lp(right, 2280.0, sr)
    attack = np.minimum(1.0, t / 0.012)
    decay = np.exp(-t / (dur * 0.55))
    env = attack * decay
    return fade_out(left * env, int(0.02 * sr)), fade_out(right * env, int(0.02 * sr))


def synth_pluck(sr: int, freq: float, dur: float = 0.18) -> np.ndarray:
    n = int(dur * sr)
    t = np.arange(n, dtype=np.float64) / sr
    saw = 2.0 * ((t * freq) % 1.0) - 1.0
    pulse = np.sign(np.sin(2.0 * np.pi * freq * t))
    raw = 0.7 * saw + 0.3 * pulse
    # Fast filter close.
    y = np.empty(n, dtype=np.float64)
    acc = 0.0
    for i in range(n):
        cutoff = 400.0 + 4200.0 * math.exp(-t[i] / 0.035)
        a = math.exp(-2.0 * math.pi * cutoff / sr)
        acc = (1.0 - a) * raw[i] + a * acc
        y[i] = acc
    env = np.minimum(1.0, t / 0.003) * np.exp(-t / 0.07)
    return fade_out(y * env, int(0.008 * sr))


def synth_riser(sr: int, dur: float, rng: np.random.Generator) -> np.ndarray:
    n = int(dur * sr)
    t = np.arange(n, dtype=np.float64) / sr
    noise = rng.standard_normal(n)
    y = np.empty(n, dtype=np.float64)
    acc_hp = 0.0
    acc_lp = 0.0
    for i in range(n):
        frac = t[i] / dur
        hp_cut = 200.0 + 3800.0 * frac * frac
        lp_cut = 1200.0 + 9000.0 * frac
        a_hp = math.exp(-2.0 * math.pi * hp_cut / sr)
        a_lp = math.exp(-2.0 * math.pi * lp_cut / sr)
        acc_lp = (1.0 - a_lp) * noise[i] + a_lp * acc_lp
        hp = acc_lp - acc_hp
        acc_hp = (1.0 - a_hp) * acc_lp + a_hp * acc_hp
        y[i] = hp
    sweep = np.sin(2.0 * np.pi * np.cumsum(180.0 + 1400.0 * (t / dur) ** 2) / sr)
    env = (t / dur) ** 1.6
    riser = (0.78 * y + 0.22 * sweep) * env
    return fade_out(riser, int(0.004 * sr))


def synth_piano_bell(sr: int) -> np.ndarray:
    n = int(2.4 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    # Soft C5 piano-ish + bell partials.
    partials = (
        (523.25, 1.00, 0.55),
        (1046.5, 0.42, 0.38),
        (1569.8, 0.18, 0.28),
        (2093.0, 0.10, 0.22),
        (659.25, 0.35, 0.50),
        (783.99, 0.28, 0.48),
        (1318.5, 0.16, 0.32),
        (2093.0 * 1.01, 0.08, 0.36),
    )
    sig = np.zeros(n, dtype=np.float64)
    for freq, amp, tau in partials:
        sig += amp * np.sin(2.0 * np.pi * freq * t) * np.exp(-t / tau)
    hammer = np.sin(2.0 * np.pi * 2400.0 * t) * np.exp(-t / 0.012) * 0.08
    sig = (sig + hammer) * np.minimum(1.0, t / 0.004)
    return fade_out(sig, int(0.05 * sr))


def schroeder_reverb(x: np.ndarray, sr: int, mix: float = 0.28) -> np.ndarray:
    delays = [int(sr * d) for d in (0.0297, 0.0371, 0.0411, 0.0437)]
    gains = (0.78, 0.76, 0.74, 0.72)
    wet = np.zeros_like(x)
    for delay, g in zip(delays, gains):
        buf = np.zeros(delay, dtype=np.float64)
        idx = 0
        out = np.empty_like(x)
        for i, sample in enumerate(x):
            z = buf[idx]
            buf[idx] = sample + z * g
            out[i] = z
            idx += 1
            if idx >= delay:
                idx = 0
        wet += out
    wet *= 0.25
    # Two short allpasses.
    for delay, g in ((int(0.005 * sr), 0.7), (int(0.0017 * sr), 0.7)):
        buf = np.zeros(max(delay, 1), dtype=np.float64)
        idx = 0
        out = np.empty_like(wet)
        for i, sample in enumerate(wet):
            z = buf[idx]
            y = -g * sample + z
            buf[idx] = sample + g * y
            out[i] = y
            idx += 1
            if idx >= len(buf):
                idx = 0
        wet = out
    return (1.0 - mix) * x + mix * wet


# ---------------------------------------------------------------------------
# SFX one-shots
# ---------------------------------------------------------------------------

def sfx_whoosh(sr: int, rng: np.random.Generator, dur: float = 0.22, reverse: bool = False, bright: float = 1.0) -> np.ndarray:
    n = int(dur * sr)
    t = np.arange(n, dtype=np.float64) / sr
    noise = rng.standard_normal(n)
    y = np.empty(n, dtype=np.float64)
    acc = 0.0
    for i in range(n):
        frac = t[i] / dur
        if reverse:
            frac = 1.0 - frac
        cutoff = (600.0 + 7000.0 * frac) * bright
        a = math.exp(-2.0 * math.pi * min(cutoff, sr * 0.45) / sr)
        acc = (1.0 - a) * noise[i] + a * acc
        y[i] = noise[i] - acc
    env = np.sin(np.pi * np.clip(t / dur, 0.0, 1.0)) ** 1.2
    whoosh = y * env
    if reverse:
        whoosh = whoosh[::-1].copy()
    return fade_out(whoosh, int(0.006 * sr))


def sfx_slam(sr: int, rng: np.random.Generator) -> np.ndarray:
    n = int(0.18 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    thud = np.sin(2.0 * np.pi * (90.0 + 70.0 * np.exp(-t / 0.02)) * t) * np.exp(-t / 0.07)
    noise = one_pole_hp(rng.standard_normal(n), 1500.0, sr) * np.exp(-t / 0.025)
    return fade_out(0.85 * thud + 0.28 * noise, int(0.008 * sr))


def sfx_impact(sr: int, rng: np.random.Generator) -> np.ndarray:
    n = int(0.45 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    freq = 38.0 + 50.0 * np.exp(-t / 0.04)
    phase = 2.0 * np.pi * np.cumsum(freq) / sr
    body = np.sin(phase) * np.exp(-t / 0.18)
    click = one_pole_hp(rng.standard_normal(n), 2000.0, sr) * np.exp(-t / 0.01)
    return fade_out(soft_clip(body + 0.18 * click, 1.3), int(0.02 * sr))


def sfx_keystroke(sr: int, rng: np.random.Generator) -> np.ndarray:
    n = int(0.045 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    click = np.sin(2.0 * np.pi * 1850.0 * t) * np.exp(-t / 0.006)
    click += 0.45 * np.sin(2.0 * np.pi * 3200.0 * t) * np.exp(-t / 0.004)
    noise = one_pole_hp(rng.standard_normal(n), 2500.0, sr) * np.exp(-t / 0.005)
    thud = np.sin(2.0 * np.pi * 220.0 * t) * np.exp(-t / 0.012) * 0.25
    return fade_out(0.55 * click + 0.35 * noise + thud, int(0.003 * sr))


def sfx_pop(sr: int, freq: float = 980.0) -> np.ndarray:
    n = int(0.09 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    f = freq * (1.0 + 0.35 * np.exp(-t / 0.012))
    phase = 2.0 * np.pi * np.cumsum(f) / sr
    sig = np.sin(phase) * np.exp(-t / 0.035)
    sig += 0.25 * np.sin(2.0 * phase) * np.exp(-t / 0.02)
    return fade_out(sig, int(0.004 * sr))


def sfx_glass(sr: int, freq: float = 1760.0) -> np.ndarray:
    n = int(0.16 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    sig = np.sin(2.0 * np.pi * freq * t) * np.exp(-t / 0.07)
    sig += 0.4 * np.sin(2.0 * np.pi * freq * 2.01 * t) * np.exp(-t / 0.045)
    sig += 0.18 * np.sin(2.0 * np.pi * freq * 2.99 * t) * np.exp(-t / 0.03)
    attack = np.minimum(1.0, t / 0.002)
    return fade_out(sig * attack, int(0.006 * sr))


def sfx_snap(sr: int, rng: np.random.Generator) -> np.ndarray:
    n = int(0.06 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    noise = one_pole_hp(rng.standard_normal(n), 1800.0, sr) * np.exp(-t / 0.008)
    tick = np.sin(2.0 * np.pi * 1400.0 * t) * np.exp(-t / 0.01)
    return fade_out(0.7 * noise + 0.45 * tick, int(0.003 * sr))


def sfx_sub_drop(sr: int) -> np.ndarray:
    n = int(0.72 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    freq = 28.0 + 52.0 * np.exp(-t / 0.14)
    phase = 2.0 * np.pi * np.cumsum(freq) / sr
    body = np.sin(phase) * np.exp(-t / 0.22)
    return fade_out(soft_clip(body, 1.2), int(0.04 * sr))


def sfx_beam(sr: int) -> np.ndarray:
    n = int(0.28 * sr)
    t = np.arange(n, dtype=np.float64) / sr
    freq = 420.0 + 980.0 * (t / 0.28)
    phase = 2.0 * np.pi * np.cumsum(freq) / sr
    sig = np.sin(phase) * np.sin(np.pi * t / 0.28)
    sig += 0.3 * np.sin(2.0 * phase) * np.exp(-t / 0.12)
    return fade_out(sig, int(0.01 * sr))


# ---------------------------------------------------------------------------
# Harmony
# ---------------------------------------------------------------------------

# MIDI roots and chord tones per act. One chord every 4 beats.
ACT_PROGRESSIONS = {
    1: [  # cold open — Am / F / C
        (45, [57, 60, 64]),
        (41, [53, 57, 60]),
        (48, [55, 60, 64]),
    ],
    2: [  # hero — C / G / Am / F
        (48, [55, 60, 64]),
        (43, [55, 59, 62]),
        (45, [57, 60, 64]),
        (41, [53, 57, 60]),
        (48, [55, 60, 64]),
    ],
    3: [  # search — Dm / Bb / F / C
        (50, [57, 62, 65]),
        (46, [53, 58, 62]),
        (41, [53, 57, 60]),
        (48, [55, 60, 64]),
        (50, [57, 62, 65]),
        (46, [53, 58, 62]),
        (41, [53, 57, 60]),
    ],
    4: [  # AI — F / C / Dm / Bb
        (41, [53, 57, 60, 64]),
        (48, [55, 60, 64]),
        (50, [57, 62, 65]),
        (46, [53, 58, 62]),
        (41, [53, 57, 60, 64]),
        (48, [55, 60, 64]),
    ],
    5: [  # architecture — Am / Em / F / C
        (45, [57, 60, 64]),
        (40, [52, 55, 59]),
        (41, [53, 57, 60]),
        (48, [55, 60, 64]),
        (45, [57, 60, 64]),
    ],
    6: [  # climax — C / G
        (48, [55, 60, 64, 67]),
        (43, [55, 59, 62, 67]),
    ],
}


def act_for_beat(beat: int) -> int:
    if beat < 13:
        return 1
    if beat < 32:
        return 2
    if beat < 59:
        return 3
    if beat < 83:
        return 4
    if beat < 101:
        return 5
    return 6


def chord_for_beat(beat: int) -> tuple[int, list[int]]:
    act = act_for_beat(beat)
    prog = ACT_PROGRESSIONS[act]
    act_start = {1: 1, 2: 13, 3: 32, 4: 59, 5: 83, 6: 101}[act]
    bar = max(0, (beat - act_start) // 4)
    return prog[bar % len(prog)]


# ---------------------------------------------------------------------------
# Arrangement
# ---------------------------------------------------------------------------

class CueLog:
    def __init__(self, bpm: float, fps: int, sr: int) -> None:
        self.bpm = bpm
        self.fps = fps
        self.sr = sr
        self.events: list[dict] = []

    def add(self, name: str, beat: float, extra_frames: int = 0) -> int:
        frame = beat_frame(beat, self.bpm, self.fps) + extra_frames
        time_sec = frame / self.fps
        sample = int(round(time_sec * self.sr))
        self.events.append(
            {
                "name": name,
                "beat": beat,
                "frame": frame,
                "time": round(time_sec, 6),
                "sample": sample,
            }
        )
        return sample


def samples_at_frame(frame: int, sr: int, fps: int = FPS) -> int:
    return int(round(frame * sr / fps))


def build_sidechain(n: int, sr: int, kick_samples: list[int], depth: float = 0.62) -> np.ndarray:
    env = np.ones(n, dtype=np.float64)
    attack = int(0.004 * sr)
    release = int(0.11 * sr)
    for start in kick_samples:
        a_end = min(n, start + attack)
        r_end = min(n, start + attack + release)
        if start >= n:
            continue
        if a_end > start:
            env[start:a_end] = np.minimum(env[start:a_end], np.linspace(1.0, 1.0 - depth, a_end - start))
        if r_end > a_end:
            env[a_end:r_end] = np.minimum(
                env[a_end:r_end],
                np.linspace(1.0 - depth, 1.0, r_end - a_end),
            )
    return env


def render_music(
    n: int,
    sr: int,
    bpm: float,
    rng: np.random.Generator,
    hard_cut_sample: int,
) -> tuple[np.ndarray, list[int]]:
    drums = np.zeros((n, 2), dtype=np.float64)
    bass = np.zeros((n, 2), dtype=np.float64)
    chords = np.zeros((n, 2), dtype=np.float64)
    arp = np.zeros((n, 2), dtype=np.float64)
    risers = np.zeros((n, 2), dtype=np.float64)

    kick = synth_kick(sr, rng)
    snare = synth_snare(sr, rng)
    clap = synth_clap(sr, rng)
    rim = synth_rim(sr, rng)
    hat_c = synth_hat(sr, rng, open_hat=False)
    hat_o = synth_hat(sr, rng, open_hat=True)
    shaker = synth_shaker(sr, rng)

    kick_samples: list[int] = []
    beat = 1
    while True:
        frame = beat_frame(beat, bpm)
        start = samples_at_frame(frame, sr)
        if start >= hard_cut_sample:
            break
        act = act_for_beat(beat)
        beat_in_bar = ((beat - 1) % 4) + 1

        # Four-on-the-floor kick.
        kick_gain = 0.78 if act == 1 and beat < 5 else 0.86
        place_mono(drums, kick, start, gain=kick_gain, pan=0.0)
        kick_samples.append(start)

        # Snare / clap on 2 and 4.
        if beat_in_bar in (2, 4) and not (act == 1 and beat < 4):
            place_mono(drums, snare, start, gain=0.92, pan=0.08)
            place_mono(drums, clap, start, gain=0.74, pan=-0.10)

        # Rimshots on off-beat 16ths in later acts.
        if act >= 2:
            rim_frame = beat_frame(beat + 0.75, bpm)
            rim_at = samples_at_frame(rim_frame, sr)
            if rim_at < hard_cut_sample and beat_in_bar in (1, 3):
                place_mono(drums, rim, rim_at, gain=0.36, pan=0.32)

        # 16th hats with velocity groove.
        hat_vel = (1.00, 0.42, 0.68, 0.38)
        for sub in range(4):
            hat_beat = beat + sub / 4.0
            hat_frame = beat_frame(hat_beat, bpm)
            hat_at = samples_at_frame(hat_frame, sr)
            if hat_at >= hard_cut_sample:
                break
            if act == 1 and beat < 3 and sub != 0:
                continue
            vel = hat_vel[sub]
            pan = -0.48 if sub % 2 == 0 else 0.50
            open_hat = sub == 2 and beat_in_bar in (2, 4) and act >= 2
            hat = hat_o if open_hat else hat_c
            hat_gain = (0.52 if open_hat else 0.46) * vel
            if act == 1:
                hat_gain *= 0.80
            place_mono(drums, hat, hat_at, gain=hat_gain, pan=pan)
            if sub in (1, 3) and act >= 3:
                place_mono(drums, shaker, hat_at, gain=0.14 * vel, pan=-pan)

        # Bass on every beat, root of current chord, octave bounce.
        root, tones = chord_for_beat(beat)
        bass_note = root if beat_in_bar != 4 else root + 7
        if act == 1 and beat < 5:
            bass_gain = 0.0
        elif act == 1:
            bass_gain = 0.34
        else:
            bass_gain = 0.44
        if bass_gain > 0:
            dur = (60.0 / bpm) * 0.92
            note = synth_bass_note(sr, midi_hz(bass_note), dur)
            place_mono(bass, note, start, gain=bass_gain, pan=0.0)

        # Chord stabs on each beat, stronger on downbeats.
        if not (act == 1 and beat < 5):
            stab_dur = (60.0 / bpm) * (1.6 if beat_in_bar == 1 else 0.85)
            freqs = [midi_hz(t) for t in tones]
            left, right = synth_chord_stab(sr, freqs, stab_dur)
            stab_gain = 0.30 if act == 1 else 0.40
            if beat_in_bar == 1:
                stab_gain *= 1.15
            # Haas delay for tasteful width.
            delay = int(0.012 * sr)
            right_d = np.zeros_like(right)
            right_d[delay:] = right[:-delay]
            place_stereo(chords, left, right_d, start, gain=stab_gain)

        # Arps in Act 3 (32-58) and Act 6 (101-108).
        if (32 <= beat <= 58) or (101 <= beat <= 108):
            arp_tones = tones + [tones[0] + 12]
            for sub in range(4):
                arp_beat = beat + sub / 4.0
                arp_at = samples_at_frame(beat_frame(arp_beat, bpm), sr)
                if arp_at >= hard_cut_sample:
                    break
                freq = midi_hz(arp_tones[sub % len(arp_tones)] + 12)
                pluck = synth_pluck(sr, freq, dur=0.16)
                pan = -0.55 + 1.10 * (sub / 3.0)
                gain = 0.28 if beat < 101 else 0.32
                place_mono(arp, pluck, arp_at, gain=gain, pan=pan)

        beat += 1

    # Risers into 13, 32, 59, 83, 109.
    for target in (13, 32, 59, 83, 109):
        target_sample = samples_at_frame(beat_frame(target, bpm), sr)
        riser_beats = 4.0 if target != 109 else 6.0
        riser_dur = riser_beats * 60.0 / bpm
        riser = synth_riser(sr, riser_dur, rng)
        start = max(0, target_sample - len(riser))
        gain = 0.26 if target != 109 else 0.34
        place_mono(risers, riser, start, gain=gain, pan=-0.28)
        place_mono(risers, riser * 0.92, start, gain=gain, pan=0.28)

    sc = build_sidechain(n, sr, kick_samples, depth=0.58)
    bass *= sc[:, None]
    chords *= sc[:, None]
    arp *= (0.35 + 0.65 * sc)[:, None]

    music = drums * 1.00 + bass * 0.78 + chords * 0.95 + arp * 0.92 + risers
    # Hard-cut the music bed at beat 109.
    if 0 < hard_cut_sample < n:
        fade = min(int(0.004 * sr), hard_cut_sample)
        music[hard_cut_sample - fade : hard_cut_sample] *= np.linspace(1.0, 0.0, fade)[:, None]
        music[hard_cut_sample:] = 0.0
    return music, kick_samples


def render_sfx(
    n: int,
    sr: int,
    bpm: float,
    rng: np.random.Generator,
    cues: CueLog,
) -> np.ndarray:
    bus = np.zeros((n, 2), dtype=np.float64)
    whoosh = sfx_whoosh(sr, rng, dur=0.20)
    whoosh_long = sfx_whoosh(sr, rng, dur=0.34)
    whoosh_rev = sfx_whoosh(sr, rng, dur=0.22, reverse=True)
    slam = sfx_slam(sr, rng)
    impact = sfx_impact(sr, rng)
    snap = sfx_snap(sr, rng)
    key = sfx_keystroke(sr, rng)

    def at_beat(beat: float, extra_frames: int = 0) -> int:
        return samples_at_frame(beat_frame(beat, bpm) + extra_frames, sr)

    # Beat 1/3/5/9 title slams.
    for beat, name in ((1, "title_slam_memories"), (3, "title_slam_zero_cloud"), (5, "title_slam_instant_recall"), (9, "title_slam_meet")):
        start = cues.add(name, beat)
        place_mono(bus, slam, start, gain=0.55, pan=0.0)
        place_mono(bus, whoosh, start, gain=0.32, pan=-0.15 if beat % 2 else 0.15)

    # Beat 7-8 rapid flash-slice whooshes.
    slice_i = 0
    for beat in (7.0, 7.25, 7.5, 7.75, 8.0, 8.25, 8.5, 8.75):
        start = cues.add(f"flash_slice_{slice_i}", beat)
        pan = -0.7 + 1.4 * ((slice_i % 4) / 3.0)
        place_mono(bus, sfx_whoosh(sr, rng, dur=0.12, bright=1.2), start, gain=0.38, pan=pan)
        slice_i += 1

    # Beat 13 hero window.
    start = cues.add("hero_window_whoosh", 13)
    place_mono(bus, whoosh_long, start, gain=0.55, pan=-0.2)
    cues.add("hero_low_impact", 13)
    place_mono(bus, impact, start, gain=0.70, pan=0.0)

    # Beat 32 type "neon" (4 keys), diagonal slice, card pops.
    start32 = at_beat(32)
    key_spacing = int(0.072 * sr)
    for i, _ch in enumerate("neon"):
        start = cues.add(f"type_neon_{i}", 32, extra_frames=int(round(i * 0.072 * FPS)))
        place_mono(bus, key, start32 + i * key_spacing, gain=0.42, pan=-0.08 + 0.05 * i)
    slice_at = cues.add("diagonal_slice_neon", 32, extra_frames=int(round(0.34 * FPS)))
    place_mono(bus, whoosh, slice_at, gain=0.48, pan=0.45)
    for i in range(4):
        pop_at = cues.add(f"card_pop_neon_{i}", 32, extra_frames=int(round((0.40 + i * 0.06) * FPS)))
        place_mono(bus, sfx_pop(sr, 860.0 + 90.0 * i), pop_at, gain=0.34, pan=-0.4 + 0.25 * i)

    # Beat 38 whip-pan, type "mountain", reverse slice.
    start = cues.add("whip_pan_whoosh", 38)
    place_mono(bus, whoosh_long, start, gain=0.52, pan=-0.65)
    start38 = at_beat(38)
    for i, _ch in enumerate("mountain"):
        cues.add(f"type_mountain_{i}", 38, extra_frames=int(round((0.10 + i * 0.055) * FPS)))
        place_mono(bus, key, start38 + int((0.10 + i * 0.055) * sr), gain=0.40, pan=0.1)
    rev_at = cues.add("reverse_slice_mountain", 38, extra_frames=int(round(0.62 * FPS)))
    place_mono(bus, whoosh_rev, rev_at, gain=0.46, pan=0.55)

    # Beat 44 type coffee/cat, split-screen snaps.
    start44 = at_beat(44)
    t = 0.0
    for word in ("coffee", "cat"):
        for i, _ch in enumerate(word):
            cues.add(f"type_{word}_{i}", 44, extra_frames=int(round(t * FPS)))
            place_mono(bus, key, start44 + int(t * sr), gain=0.40, pan=-0.2 if word == "coffee" else 0.25)
            t += 0.052
        t += 0.06
    for i, pan in enumerate((-0.5, 0.5)):
        snap_at = cues.add(f"split_snap_{i}", 44, extra_frames=int(round((0.55 + i * 0.05) * FPS)))
        place_mono(bus, snap, snap_at, gain=0.50, pan=pan)

    # Beat 50 tri-split cascade snaps on consecutive beats.
    for i, beat in enumerate((50, 51, 52)):
        start = cues.add(f"tri_split_snap_{i}", beat)
        place_mono(bus, snap, start, gain=0.52, pan=-0.55 + 0.55 * i)
        place_mono(bus, sfx_pop(sr, 740.0 + 80.0 * i), start, gain=0.22, pan=-0.55 + 0.55 * i)

    # Beat 54 punch (timing.ts searchPunch).
    start = cues.add("search_punch", 54)
    place_mono(bus, slam, start, gain=0.40, pan=0.0)
    place_mono(bus, whoosh, start, gain=0.28, pan=0.2)

    # Beat 59 dolly whoosh.
    start = cues.add("dolly_whoosh", 59)
    place_mono(bus, whoosh_long, start, gain=0.58, pan=0.0)
    place_mono(bus, impact, start, gain=0.40, pan=0.0)

    # AI tag pills: glassy pops on successive beats after 59.
    glass_freqs = (1568.0, 1760.0, 1975.5, 2093.0, 2349.3, 2637.0, 2793.8)
    for i, freq in enumerate(glass_freqs):
        beat = 60 + i
        start = cues.add(f"ai_tag_pill_{i}", beat)
        place_mono(bus, sfx_glass(sr, freq), start, gain=0.30, pan=-0.45 + 0.15 * i)

    # Beat 70 3D flip whoosh.
    start = cues.add("flip_3d_whoosh", 70)
    place_mono(bus, whoosh_long, start, gain=0.50, pan=-0.3)
    place_mono(bus, whoosh_rev, start + int(0.08 * sr), gain=0.36, pan=0.35)

    # Beat 83 spec-card snaps.
    for i in range(6):
        start = cues.add(f"spec_card_snap_{i}", 83, extra_frames=int(round(i * 0.07 * FPS)))
        place_mono(bus, snap, start, gain=0.46, pan=-0.6 + 0.24 * i)

    # Beat 90 dual-window fan-out + data-beam pulse.
    start = cues.add("dual_window_fan_l", 90)
    place_mono(bus, whoosh_long, start, gain=0.48, pan=-0.7)
    cues.add("dual_window_fan_r", 90, extra_frames=2)
    place_mono(bus, whoosh_long, start + samples_at_frame(2, sr), gain=0.48, pan=0.7)
    beam_at = cues.add("data_beam_pulse", 90, extra_frames=6)
    place_mono(bus, sfx_beam(sr), beam_at, gain=0.34, pan=0.0)

    # Beat 101-108 gallery burst whooshes.
    for beat in range(101, 109):
        start = cues.add(f"gallery_burst_{beat}", beat)
        pan = -0.6 if beat % 2 else 0.6
        place_mono(bus, sfx_whoosh(sr, rng, dur=0.16, bright=1.15), start, gain=0.40, pan=pan)
        if beat in (101, 104, 107):
            place_mono(bus, snap, start, gain=0.28, pan=-pan)

    # Beat 109 cue is logged here; the drop itself is laid after mastering.
    cues.add("hard_cut_sub_drop", 109)

    return bus


def render_end_slate(n: int, sr: int, bpm: float, cues: CueLog) -> np.ndarray:
    bus = np.zeros((n, 2), dtype=np.float64)
    # Soft piano/bell a few frames after the hard cut, Apple end-slate.
    slate_frame = beat_frame(HARD_CUT_BEAT, bpm) + 18
    start = cues.add("end_slate_piano_bell", HARD_CUT_BEAT, extra_frames=18)
    piano = synth_piano_bell(sr)
    wet_l = schroeder_reverb(piano, sr, mix=0.22)
    wet_r = schroeder_reverb(piano * 0.97, sr, mix=0.24)
    # Tiny stereo offset.
    delay = int(0.011 * sr)
    right = np.zeros_like(wet_r)
    right[delay:] = wet_r[:-delay]
    place_stereo(bus, wet_l, right, start, gain=0.16)
    fade_start = min(len(bus) - 1, start + int(1.05 * sr))
    if fade_start < len(bus) - 1:
        fade = np.linspace(1.0, 0.0, len(bus) - fade_start)
        bus[fade_start:] *= fade[:, None]
    return bus


# ---------------------------------------------------------------------------
# Loudness, true peak, limiter
# ---------------------------------------------------------------------------

def k_weight_channel(x: np.ndarray, sr: int) -> np.ndarray:
    if sr != 48000:
        # Coefficients above are specified at 48 kHz; resample-equivalent path
        # still uses them when sr is 48k as required by the CLI default.
        pass
    y = biquad(x, K_SHELF_B, K_SHELF_A)
    return biquad(y, K_HP_B, K_HP_A)


def integrated_lufs(stereo: np.ndarray, sr: int) -> float:
    left = k_weight_channel(stereo[:, 0], sr)
    right = k_weight_channel(stereo[:, 1], sr)
    block = int(0.400 * sr)
    hop = int(0.100 * sr)
    if len(stereo) < block:
        ms = np.mean(left * left) + np.mean(right * right)
        return -0.691 + 10.0 * math.log10(max(ms, 1e-12))

    powers = []
    for start in range(0, len(stereo) - block + 1, hop):
        l = left[start : start + block]
        r = right[start : start + block]
        z = np.mean(l * l) + np.mean(r * r)
        powers.append(z)
    powers_arr = np.asarray(powers, dtype=np.float64)
    loudness = -0.691 + 10.0 * np.log10(np.maximum(powers_arr, 1e-12))

    abs_gate = loudness > -70.0
    if not np.any(abs_gate):
        return -70.0
    ungated = -0.691 + 10.0 * math.log10(max(float(np.mean(powers_arr[abs_gate])), 1e-12))
    rel_gate = loudness > (ungated - 10.0)
    gated = abs_gate & rel_gate
    if not np.any(gated):
        return ungated
    integrated = -0.691 + 10.0 * math.log10(max(float(np.mean(powers_arr[gated])), 1e-12))
    return float(integrated)


def upsample_4x(x: np.ndarray) -> np.ndarray:
    n = len(x)
    spec = np.fft.rfft(x)
    up = np.zeros(n * 2 + 1, dtype=np.complex128)
    up[: len(spec)] = spec
    y = np.fft.irfft(up, n * 4) * 4.0
    return y


def true_peak_linear(stereo: np.ndarray) -> float:
    peak = 0.0
    for ch in range(stereo.shape[1]):
        up = upsample_4x(stereo[:, ch])
        peak = max(peak, float(np.max(np.abs(up))))
    return peak


def sliding_max(x: np.ndarray, window: int) -> np.ndarray:
    """O(n) sliding-window maximum."""
    n = len(x)
    out = np.empty(n, dtype=np.float64)
    dq: deque[int] = deque()
    for i in range(n):
        while dq and x[dq[-1]] <= x[i]:
            dq.pop()
        dq.append(i)
        if dq[0] <= i - window:
            dq.popleft()
        out[i] = x[dq[0]]
    # Align so out[i] is the max of the lookahead neighborhood around i.
    aligned = np.empty(n, dtype=np.float64)
    half = window // 2
    for i in range(n):
        j = min(n - 1, i + half)
        aligned[i] = out[j]
    return aligned


def lookahead_limiter(stereo: np.ndarray, sr: int, ceiling: float, lookahead_ms: float = 1.5) -> np.ndarray:
    peak = np.maximum(np.abs(stereo[:, 0]), np.abs(stereo[:, 1]))
    look = max(1, int(lookahead_ms * 0.001 * sr))
    env = sliding_max(peak, 2 * look + 1)
    gain = np.ones_like(env)
    over = env > ceiling
    gain[over] = ceiling / np.maximum(env[over], 1e-12)
    # Smooth gain with fast attack already handled by lookahead; release ~40 ms.
    release = math.exp(-1.0 / (0.040 * sr))
    smooth = np.empty_like(gain)
    g = 1.0
    for i, target in enumerate(gain):
        if target < g:
            g = target
        else:
            g = release * g + (1.0 - release) * target
        smooth[i] = g
    return stereo * smooth[:, None]


def bus_compress(stereo: np.ndarray, sr: int, threshold: float = 0.12, ratio: float = 5.5) -> np.ndarray:
    peak = np.maximum(np.abs(stereo[:, 0]), np.abs(stereo[:, 1]))
    attack = math.exp(-1.0 / (0.006 * sr))
    release = math.exp(-1.0 / (0.080 * sr))
    env = np.empty_like(peak)
    acc = 0.0
    for i, sample in enumerate(peak):
        coeff = attack if sample > acc else release
        acc = coeff * acc + (1.0 - coeff) * sample
        env[i] = acc
    gain = np.ones_like(env)
    over = env > threshold
    gain[over] = (threshold + (env[over] - threshold) / ratio) / np.maximum(env[over], 1e-12)
    # Makeup so compressed body sits louder relative to transients.
    return stereo * gain[:, None] * 1.7


def master(stereo: np.ndarray, sr: int) -> tuple[np.ndarray, float, float]:
    # Gentle DC block.
    stereo = stereo - np.mean(stereo, axis=0, keepdims=True)
    stereo = bus_compress(stereo, sr)
    # Soft clip tames inter-sample spikes from hats and UI clicks.
    stereo = np.tanh(stereo * 1.15) / math.tanh(1.15)

    ceiling = db_to_lin(TRUE_PEAK_CEILING_DB)
    sample_ceiling = db_to_lin(-2.4)

    for _ in range(5):
        stereo = bus_compress(stereo, sr, threshold=0.16, ratio=3.0)
        lufs = integrated_lufs(stereo, sr)
        stereo = stereo * db_to_lin(TARGET_LUFS - lufs)
        stereo = lookahead_limiter(stereo, sr, ceiling=sample_ceiling)
        tp = true_peak_linear(stereo)
        if tp > ceiling:
            stereo *= ceiling / tp
        lufs = integrated_lufs(stereo, sr)
        tp = true_peak_linear(stereo)
        if lufs >= TARGET_LUFS - 0.3 and tp <= ceiling + 1e-4:
            break
        # If loudness is still short and true peak is pinned, squeeze peaks again.
        if lufs < TARGET_LUFS - 0.3:
            sample_ceiling *= 0.96

    # Final true-peak ceiling, then a last loudness nudge if headroom remains.
    tp = true_peak_linear(stereo)
    if tp > ceiling:
        stereo *= ceiling / tp
    lufs = integrated_lufs(stereo, sr)
    tp = true_peak_linear(stereo)
    if lufs < TARGET_LUFS - 0.15 and tp < ceiling:
        stereo *= min(db_to_lin(TARGET_LUFS - lufs), (ceiling * 0.999) / max(tp, 1e-12))
        tp = true_peak_linear(stereo)
        if tp > ceiling:
            stereo *= ceiling / tp

    sample_peak = float(np.max(np.abs(stereo)))
    if sample_peak >= 0.999:
        stereo *= 0.998 / sample_peak

    lufs = integrated_lufs(stereo, sr)
    tp_db = lin_to_db(true_peak_linear(stereo))
    return stereo, lufs, tp_db


def write_wav_24(path: Path, stereo: np.ndarray, sr: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    clipped = np.clip(stereo, -0.999, 0.999)
    ints = np.round(clipped * 8388607.0).astype(np.int32)
    frames = ints.reshape(-1)
    packed = np.empty(frames.size * 3, dtype=np.uint8)
    packed[0::3] = (frames & 0xFF).astype(np.uint8)
    packed[1::3] = ((frames >> 8) & 0xFF).astype(np.uint8)
    packed[2::3] = ((frames >> 16) & 0xFF).astype(np.uint8)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(3)
        wf.setframerate(sr)
        wf.writeframes(packed.tobytes())


def generate(duration: float, bpm: float, sr: int, out_path: Path, sfx_map_path: Path | None) -> dict:
    n = int(round(duration * sr))
    rng = np.random.default_rng(126)
    hard_cut_sample = samples_at_frame(beat_frame(HARD_CUT_BEAT, bpm), sr)
    cues = CueLog(bpm=bpm, fps=FPS, sr=sr)

    print(f"Rendering {duration:.3f}s @ {sr} Hz, {bpm:.3f} BPM, {n} samples")
    print(f"Hard cut beat {HARD_CUT_BEAT} -> frame {beat_frame(HARD_CUT_BEAT, bpm)} sample {hard_cut_sample}")

    music, _kicks = render_music(n, sr, bpm, rng, hard_cut_sample)
    sfx = render_sfx(n, sr, bpm, rng, cues)
    slate = render_end_slate(n, sr, bpm, cues)

    mix = music + sfx * 0.78
    # Presence lift so hats/snares sit above the sub.
    for ch in range(2):
        mix[:, ch] = mix[:, ch] + 0.42 * one_pole_hp(mix[:, ch], 1800.0, sr)
    # Tasteful stereo widen: keep kick/bass centered, lift sides.
    mid = 0.5 * (mix[:, 0] + mix[:, 1])
    side = 0.5 * (mix[:, 0] - mix[:, 1])
    mix = np.stack([mid + 1.55 * side, mid - 1.55 * side], axis=1)
    if 0 < hard_cut_sample < n:
        mix[hard_cut_sample:] = 0.0
    mastered, lufs, tp_db = master(mix, sr)

    # Lay the hard-cut drop and Apple end-slate after mastering so the quiet
    # tail is not lifted by bus compression.
    drop = np.zeros_like(mastered)
    place_mono(drop, sfx_sub_drop(sr), hard_cut_sample, gain=0.55, pan=0.0)
    place_mono(drop, sfx_impact(sr, rng), hard_cut_sample, gain=0.22, pan=0.0)
    mastered = mastered + drop + slate
    ceiling = db_to_lin(TRUE_PEAK_CEILING_DB)
    tp = true_peak_linear(mastered)
    if tp > ceiling:
        mastered *= ceiling / tp
    sample_peak = float(np.max(np.abs(mastered)))
    if sample_peak >= 0.999:
        mastered *= 0.998 / sample_peak
    lufs = integrated_lufs(mastered, sr)
    tp_db = lin_to_db(true_peak_linear(mastered))
    write_wav_24(out_path, mastered, sr)

    sample_peak = float(np.max(np.abs(mastered)))
    report = {
        "path": str(out_path),
        "duration_sec": n / sr,
        "sample_rate": sr,
        "channels": 2,
        "bit_depth": 24,
        "lufs": round(lufs, 2),
        "true_peak_dbtp": round(tp_db, 2),
        "sample_peak": round(sample_peak, 6),
        "hard_cut_sample": hard_cut_sample,
        "hard_cut_time": hard_cut_sample / sr,
    }

    if sfx_map_path is not None:
        sfx_map_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "fps": FPS,
            "bpm": bpm,
            "sample_rate": sr,
            "duration_sec": duration,
            "hard_cut": {
                "beat": HARD_CUT_BEAT,
                "frame": beat_frame(HARD_CUT_BEAT, bpm),
                "time": beat_frame(HARD_CUT_BEAT, bpm) / FPS,
            },
            "events": cues.events,
        }
        sfx_map_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        report["sfx_map"] = str(sfx_map_path)

    print(f"Wrote {out_path}")
    print(f"Duration: {report['duration_sec']:.3f} s")
    print(f"Sample rate: {sr} Hz")
    print(f"LUFS integrated: {report['lufs']:.2f}")
    print(f"True peak: {report['true_peak_dbtp']:.2f} dBTP")
    print(f"Sample peak: {report['sample_peak']:.6f}")
    return report


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Synthesize the POTags promo-v2 soundtrack and SFX.")
    parser.add_argument("--out", required=True, help="Output WAV path")
    parser.add_argument("--duration", type=float, default=DEFAULT_DURATION)
    parser.add_argument("--bpm", type=float, default=DEFAULT_BPM)
    parser.add_argument("--sr", type=int, default=DEFAULT_SR)
    parser.add_argument(
        "--sfx-map",
        default="",
        help="Optional SFX map JSON path (default: <out_dir>/sfx-map.json)",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    out_path = Path(args.out)
    if args.sfx_map:
        sfx_map_path = Path(args.sfx_map)
    else:
        sfx_map_path = out_path.parent / "sfx-map.json"
    generate(args.duration, args.bpm, args.sr, out_path, sfx_map_path)


if __name__ == "__main__":
    main()
