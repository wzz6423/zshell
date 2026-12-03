#!/usr/bin/env python3
"""Generate deterministic, subtle UI micro-SFX for the Zshell launch video.

All cues are synthesized from pure math (stdlib only) at 48 kHz 16-bit stereo
so renders are reproducible with no third-party audio dependencies.
"""

from __future__ import annotations

import math
import os
import random
import struct
import wave

SAMPLE_RATE = 48_000
OUT_DIR = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "public",
    "audio",
    "sfx",
)


def write_wav(name: str, samples_l: list[float], samples_r: list[float] | None = None) -> None:
    os.makedirs(OUT_DIR, exist_ok=True)
    right = samples_r if samples_r is not None else samples_l
    path = os.path.join(OUT_DIR, name)
    frames = bytearray()
    for l_val, r_val in zip(samples_l, right):
        cl = max(-0.98, min(0.98, l_val))
        cr = max(-0.98, min(0.98, r_val))
        frames.extend(struct.pack("<hh", int(cl * 32767), int(cr * 32767)))
    with wave.open(path, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(SAMPLE_RATE)
        wf.writeframes(bytes(frames))


def lowpass(samples: list[float], cutoff_hz: float) -> list[float]:
    rc = 1.0 / (2.0 * math.pi * cutoff_hz)
    dt = 1.0 / SAMPLE_RATE
    alpha = dt / (rc + dt)
    out: list[float] = []
    y = 0.0
    for x in samples:
        y += alpha * (x - y)
        out.append(y)
    return out


def highpass(samples: list[float], cutoff_hz: float) -> list[float]:
    rc = 1.0 / (2.0 * math.pi * cutoff_hz)
    dt = 1.0 / SAMPLE_RATE
    alpha = rc / (rc + dt)
    out: list[float] = []
    y = 0.0
    prev_x = 0.0
    for x in samples:
        y = alpha * (y + x - prev_x)
        prev_x = x
        out.append(y)
    return out


def gen_key_tick() -> None:
    """Crisp, tactile macOS key press click (48 ms)."""
    rng = random.Random(101)
    n = int(SAMPLE_RATE * 0.048)
    raw = []
    for i in range(n):
        t = i / SAMPLE_RATE
        attack = min(1.0, t / 0.0012)
        body = math.sin(2.0 * math.pi * (1750 - 900 * (t / 0.048)) * t) * math.exp(-t * 145)
        thock = math.sin(2.0 * math.pi * 320 * t) * math.exp(-t * 95)
        click = (rng.uniform(-1.0, 1.0)) * math.exp(-t * 420)
        raw.append(attack * (0.42 * body + 0.34 * thock + 0.38 * click))
    filtered = lowpass(highpass(raw, 180), 5200)
    write_wav("key-tick.wav", [s * 0.85 for s in filtered])


def gen_whoosh_soft() -> None:
    """Airy satin transition sweep (300 ms)."""
    rng = random.Random(202)
    n = int(SAMPLE_RATE * 0.30)
    noise_l = [rng.uniform(-1.0, 1.0) for _ in range(n)]
    noise_r = [rng.uniform(-1.0, 1.0) for _ in range(n)]
    band_l = lowpass(highpass(noise_l, 260), 1900)
    band_r = lowpass(highpass(noise_r, 260), 1900)
    out_l: list[float] = []
    out_r: list[float] = []
    for i in range(n):
        u = i / (n - 1)
        # Asymmetric rush-in and smooth trailing decay.
        env = math.sin(math.pi * (u ** 0.78)) ** 1.6
        pan_l = 0.85 + 0.15 * (1.0 - u)
        pan_r = 0.85 + 0.15 * u
        sub = 0.18 * math.sin(2.0 * math.pi * (90 + 110 * u) * (i / SAMPLE_RATE)) * env
        out_l.append((band_l[i] * 1.9 * env * pan_l + sub) * 0.65)
        out_r.append((band_r[i] * 1.9 * env * pan_r + sub) * 0.65)
    write_wav("whoosh-soft.wav", out_l, out_r)


def gen_impact_sub() -> None:
    """Clean keynote low-end punctuation hit (210 ms)."""
    rng = random.Random(303)
    n = int(SAMPLE_RATE * 0.21)
    samples = []
    phase = 0.0
    for i in range(n):
        t = i / SAMPLE_RATE
        freq = 48.0 + 78.0 * math.exp(-t * 32.0)
        phase += 2.0 * math.pi * freq / SAMPLE_RATE
        attack = min(1.0, t / 0.0025)
        sub = math.sin(phase) * math.exp(-t * 17.5)
        punch = math.sin(2.0 * math.pi * 210 * t) * math.exp(-t * 65.0) * 0.26
        air = rng.uniform(-1.0, 1.0) * math.exp(-t * 280.0) * 0.18
        samples.append(attack * (0.78 * sub + punch + air))
    write_wav("impact-sub.wav", lowpass(samples, 2800))


def gen_shutter() -> None:
    """Authentic dual-blade camera shutter click (150 ms)."""
    rng = random.Random(404)
    n = int(SAMPLE_RATE * 0.15)
    raw = []
    for i in range(n):
        t = i / SAMPLE_RATE
        # First blade at 0 ms, second blade at 46 ms.
        env1 = math.exp(-t * 240.0)
        t2 = max(0.0, t - 0.046)
        env2 = math.exp(-t2 * 200.0) if t >= 0.046 else 0.0
        n1 = rng.uniform(-1.0, 1.0) * env1 * 0.9
        n2 = rng.uniform(-1.0, 1.0) * env2 * 0.72
        mech1 = math.sin(2.0 * math.pi * 2450 * t) * env1 * 0.35
        mech2 = math.sin(2.0 * math.pi * 1950 * t2) * env2 * 0.30
        raw.append(n1 + n2 + mech1 + mech2)
    shaped = lowpass(highpass(raw, 420), 7500)
    write_wav("shutter.wav", [s * 0.85 for s in shaped])


def gen_chime_ok() -> None:
    """Warm two-note glass confirmation chime (380 ms)."""
    n = int(SAMPLE_RATE * 0.38)
    out_l: list[float] = []
    out_r: list[float] = []
    notes = [(0.0, 880.0, 0.34), (0.072, 1318.51, 0.40)]  # A5 -> E6 clean fifth
    for i in range(n):
        t = i / SAMPLE_RATE
        val_l = 0.0
        val_r = 0.0
        for onset, freq, amp in notes:
            if t < onset:
                continue
            dt = t - onset
            attack = min(1.0, dt / 0.004)
            env = attack * math.exp(-dt * 11.5)
            fundamental = math.sin(2.0 * math.pi * freq * dt)
            overtone = 0.22 * math.sin(2.0 * math.pi * (freq * 2.0) * dt) * math.exp(-dt * 18.0)
            shimmer = 0.08 * math.sin(2.0 * math.pi * (freq * 3.0) * dt) * math.exp(-dt * 28.0)
            tone = (fundamental + overtone + shimmer) * env * amp
            # Subtle stereo spread between note 1 and note 2.
            pan = 0.44 if onset == 0.0 else 0.56
            val_l += tone * (1.0 - pan * 0.3)
            val_r += tone * (0.7 + pan * 0.3)
        out_l.append(val_l)
        out_r.append(val_r)
    write_wav("chime-ok.wav", out_l, out_r)


def gen_scan_sweep() -> None:
    """Crystalline glass scanner glide for secret redaction (440 ms)."""
    rng = random.Random(505)
    n = int(SAMPLE_RATE * 0.44)
    out_l: list[float] = []
    out_r: list[float] = []
    p1 = 0.0
    p2 = 0.0
    for i in range(n):
        u = i / (n - 1)
        env = math.sin(math.pi * u) ** 1.35
        f1 = 540.0 + 620.0 * u
        f2 = f1 * 1.498
        p1 += 2.0 * math.pi * f1 / SAMPLE_RATE
        p2 += 2.0 * math.pi * f2 / SAMPLE_RATE
        glass = (0.34 * math.sin(p1) + 0.16 * math.sin(p2)) * env
        air = rng.uniform(-1.0, 1.0) * 0.05 * env
        # Pan gently left-to-right following the visual scanner line.
        out_l.append((glass + air) * (1.0 - 0.45 * u))
        out_r.append((glass + air) * (0.55 + 0.45 * u))
    write_wav("scan-sweep.wav", lowpass(out_l, 4200), lowpass(out_r, 4200))


def main() -> None:
    gen_key_tick()
    gen_whoosh_soft()
    gen_impact_sub()
    gen_shutter()
    gen_chime_ok()
    gen_scan_sweep()
    print(f"Generated 6 SFX cues in {OUT_DIR}")


if __name__ == "__main__":
    main()
