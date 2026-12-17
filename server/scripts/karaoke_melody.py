#!/usr/bin/env python3
"""The artist's sung melody, from a separated vocals stem, for Karaoke scoring.

    karaoke_melody.py VOCALS_AUDIO OUT.json [--tracker auto|swiftf0|crepe|yin]

separate_vocals.py calls it on the Demucs vocals stem (and in --extras, on a
premixed level minus the instrumental). The JSON:

    {"version": 1, "hopMs": 20, "durationMs": N, "tracker": "swiftf0",
     "pitch": [...],  # per frame: lead voice pitch in MIDI cents (A4 = 6900), 0 = not singing
     "level": [...],  # per frame: stem loudness, dBFS + 100 clamped to 0..100 (0 = silent)
     "notes": [[startMs, endMs, midiCents], ...],  # sung notes; midiCents = the note's median
     "key": {"tonic": 0-11 (C = 0), "mode": "major" | "minor", "confidence": 0-1} | null}

Frame k covers [k * hopMs, (k + 1) * hopMs) of the song (same timeline as the
mixes); its values describe the middle of that span. pitch and level hold
ceil(durationMs / hopMs) entries.

Pitch trackers, best first (DROME_KARAOKE_TRACKER picks one to try first):
SwiftF0 (ONNX, MIT), torchcrepe when installed, then a built-in numpy YIN. A
tracker that's missing or fails falls through to the next one.

The post-processing (voicing, octave fixes, notes, key) is plain Python so it
can be tested without numpy; decoding and pitch tracking need numpy.
"""

from __future__ import annotations

import bisect
import json
import math
import os
import subprocess
import sys
from pathlib import Path

VERSION = 1
RATE = 16000
HOP_MS = 20
HOP = RATE * HOP_MS // 1000  # 320 samples
# Lowest / highest sung pitch we look for (C2 to about F6).
FMIN = 65.0
FMAX = 1400.0

# Singing, by loudness: the same rule as separate_vocals.singing_segments
# (relative to the song's loud vocal frames, so quiet and loud mixes behave
# the same; the floor keeps separation bleed out).
ACTIVITY_BELOW_P95_DB = 20.0
ACTIVITY_FLOOR_DB = -55.0
ACTIVITY_BRIDGE_FRAMES = 10  # 200 ms: breaths and consonant dips inside a phrase
ACTIVITY_MIN_FRAMES = 5  # 100 ms: clicks

# Voiced islands shorter than this (60 ms) are tracker noise.
MIN_VOICED_FRAMES = 3
# A run of frames that jumps an octave from its surroundings for less than
# this long (300 ms) is a tracker octave error, not the singer.
OCTAVE_BLIP_FRAMES = 15
OCTAVE_CONTEXT_FRAMES = 25  # 500 ms of neighbours on each side
# A new note starts once the pitch leaves the current one by more than this
# (cents) and holds there for SPLIT_HOLD_FRAMES (100 ms). Notes are found on
# the contour averaged over SEGMENT_SMOOTH_FRAMES (100 ms), which flattens
# vibrato up to about ±100 cents but keeps steps and most 150 ms notes.
SPLIT_CENTS = 80.0
SPLIT_HOLD_FRAMES = 5
SEGMENT_SMOOTH_FRAMES = 5
NOTE_CENTER_SPAN = 10  # the note's pitch follows its last 200 ms (slow drift)
MIN_NOTE_FRAMES = 4  # 80 ms
MERGE_GAP_FRAMES = 2  # notes split by a 40 ms dropout at the same pitch rejoin
MERGE_CENTS = 50.0
# Key needs this much singing to say anything.
KEY_MIN_NOTES = 8
KEY_MIN_MS = 8000

# Krumhansl–Kessler key profiles, C first.
MAJOR_PROFILE = (6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88)
MINOR_PROFILE = (6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17)


# MARK: - Plain Python: frames, voicing, notes, key


def frame_count(duration_ms: int) -> int:
    return max(0, -(-int(duration_ms) // HOP_MS))


def hz_to_cents(hz: float) -> float:
    """MIDI cents: A4 (440 Hz) = 6900."""
    return 6900.0 + 1200.0 * math.log2(hz / 440.0)


def percentile(values: list[float], q: float) -> float:
    """Linear interpolation between closest ranks (numpy's default)."""
    ordered = sorted(values)
    if not ordered:
        raise ValueError("no values")
    pos = (len(ordered) - 1) * q / 100.0
    lo = int(math.floor(pos))
    hi = min(lo + 1, len(ordered) - 1)
    return ordered[lo] + (ordered[hi] - ordered[lo]) * (pos - lo)


def median(values: list[float]) -> float:
    ordered = sorted(values)
    n = len(ordered)
    mid = n // 2
    return ordered[mid] if n % 2 else (ordered[mid - 1] + ordered[mid]) / 2.0


def activity_mask(db: list[float]) -> list[bool]:
    """Frames where the vocals are clearly present (bridged, clicks dropped)."""
    loud = [d for d in db if d > -70.0]
    if not loud:
        return [False] * len(db)
    threshold = max(percentile(loud, 95) - ACTIVITY_BELOW_P95_DB, ACTIVITY_FLOOR_DB)
    runs: list[list[int]] = []
    start = None
    for i, d in enumerate(db):
        on = d > threshold
        if on and start is None:
            start = i
        elif not on and start is not None:
            runs.append([start, i])
            start = None
    if start is not None:
        runs.append([start, len(db)])
    merged: list[list[int]] = []
    for run in runs:
        if merged and run[0] - merged[-1][1] <= ACTIVITY_BRIDGE_FRAMES:
            merged[-1][1] = run[1]
        else:
            merged.append(run)
    mask = [False] * len(db)
    for a, b in merged:
        if b - a >= ACTIVITY_MIN_FRAMES:
            for i in range(a, b):
                mask[i] = True
    return mask


def level_values(db: list[float]) -> list[int]:
    return [max(0, min(100, int(round(d + 100.0)))) for d in db]


def resample_to_grid(times: list[float], cents: list[float], conf: list[float],
                     n_frames: int) -> tuple[list[float], list[float]]:
    """Tracker frames (centre times in seconds) onto the 20 ms grid.

    Each grid frame takes the value at its middle: confidence interpolated
    linearly, pitch interpolated when both neighbours have one close
    together, otherwise the nearer neighbour's. cents <= 0 = none.
    """
    out_c = [0.0] * n_frames
    out_conf = [0.0] * n_frames
    if not times:
        return out_c, out_conf
    last = len(times) - 1
    for k in range(n_frames):
        t = (k + 0.5) * HOP_MS / 1000.0
        if t < times[0] or t > times[last]:
            if abs(t - times[0]) <= HOP_MS / 1000.0:
                i = 0
            elif abs(t - times[last]) <= HOP_MS / 1000.0:
                i = last
            else:
                continue
            out_c[k], out_conf[k] = cents[i], conf[i]
            continue
        j = bisect.bisect_right(times, t)
        i = max(0, j - 1)
        j = min(j, last)
        if i == j or times[j] <= times[i]:
            out_c[k], out_conf[k] = cents[i], conf[i]
            continue
        w = (t - times[i]) / (times[j] - times[i])
        out_conf[k] = conf[i] + (conf[j] - conf[i]) * w
        ci, cj = cents[i], cents[j]
        if ci > 0 and cj > 0 and abs(ci - cj) < 100.0:
            out_c[k] = ci + (cj - ci) * w
        else:
            out_c[k] = ci if w < 0.5 else cj
    return out_c, out_conf


def voiced_runs(cents: list[float]) -> list[tuple[int, int]]:
    runs = []
    k, n = 0, len(cents)
    while k < n:
        if cents[k] <= 0:
            k += 1
            continue
        end = k
        while end < n and cents[end] > 0:
            end += 1
        runs.append((k, end))
        k = end
    return runs


def drop_islands(cents: list[float], shortest: int = MIN_VOICED_FRAMES) -> list[float]:
    out = list(cents)
    for a, b in voiced_runs(out):
        if b - a < shortest:
            for k in range(a, b):
                out[k] = 0.0
    return out


def median_smooth(cents: list[float], width: int = 5) -> list[float]:
    """Median filter inside each voiced run (never across silence)."""
    out = list(cents)
    half = width // 2
    for a, b in voiced_runs(cents):
        for k in range(a, b):
            lo, hi = max(a, k - half), min(b, k + half + 1)
            out[k] = median(cents[lo:hi])
    return out


def mean_smooth(cents: list[float], width: int) -> list[float]:
    """Moving average inside each voiced run (never across silence)."""
    out = list(cents)
    half = width // 2
    for a, b in voiced_runs(cents):
        for k in range(a, b):
            lo, hi = max(a, k - half), min(b, k + half + 1)
            out[k] = sum(cents[lo:hi]) / (hi - lo)
    return out


def fix_octaves(cents: list[float], passes: int = 2) -> list[float]:
    """Move short pieces that jumped an octave (or two) back next to their
    neighbours. A long passage an octave away is left alone: singers do that."""
    out = list(cents)
    for _ in range(passes):
        changed = False
        pieces: list[tuple[int, int]] = []
        for a, b in voiced_runs(out):
            start = a
            for k in range(a + 1, b):
                if abs(out[k] - out[k - 1]) > 600.0:
                    pieces.append((start, k))
                    start = k
            pieces.append((start, b))
        for a, b in pieces:
            if b - a >= OCTAVE_BLIP_FRAMES:
                continue
            lo, hi = max(0, a - OCTAVE_CONTEXT_FRAMES), min(len(out), b + OCTAVE_CONTEXT_FRAMES)
            context = [out[k] for k in range(lo, hi) if (k < a or k >= b) and out[k] > 0]
            if len(context) < 3:
                continue
            ref = median(context)
            own = median(out[a:b])
            shift = round((ref - own) / 1200.0) * 1200.0
            if shift and abs(own + shift - ref) < 450.0:
                for k in range(a, b):
                    out[k] += shift
                changed = True
        if not changed:
            break
    return out


def _split_run(cents: list[float], start: int, end: int) -> list[list[int]]:
    """[start, end) of one voiced run of the smoothed contour → [[first, end),
    ...] note frames.

    The note's centre is the median of its last NOTE_CENTER_SPAN frames. Frames
    off the centre by more than SPLIT_CENTS wait in `pending`; once the last
    SPLIT_HOLD_FRAMES of them sit together on one side, a new note starts where
    the pitch crossed halfway from the old centre to the new one (a glide is
    shared between the two notes).
    """
    bounds = [start]
    window = [cents[start]]
    center = cents[start]
    pending: list[int] = []
    for k in range(start + 1, end):
        c = cents[k]
        if abs(c - center) <= SPLIT_CENTS:
            window.extend(cents[j] for j in pending)
            pending = []
            window.append(c)
            center = median(window[-NOTE_CENTER_SPAN:])
            continue
        if pending and (cents[pending[-1]] > center) != (c > center):
            # Flipped sides: a wobble, not a move. Start counting again.
            window.extend(cents[j] for j in pending)
            pending = []
        pending.append(k)
        if len(pending) < SPLIT_HOLD_FRAMES:
            continue
        tail = [cents[j] for j in pending[-SPLIT_HOLD_FRAMES:]]
        if max(tail) - min(tail) > SPLIT_CENTS:
            continue
        new_center = median(tail)
        if abs(new_center - center) <= SPLIT_CENTS:
            continue
        half = (center + new_center) / 2.0
        up = new_center > center

        def past_half(j: int) -> bool:
            return cents[j] > half if up else cents[j] < half

        cut = pending[0]
        while cut < k and not past_half(cut):
            cut += 1
        while cut - 1 > bounds[-1] and past_half(cut - 1):
            cut -= 1
        bounds.append(cut)
        window = cents[cut:k + 1]
        center = new_center
        pending = []
    bounds.append(end)
    return [[bounds[i], bounds[i + 1]] for i in range(len(bounds) - 1) if bounds[i + 1] > bounds[i]]


def segment_notes(cents: list[float]) -> list[list[float]]:
    """Voiced contour → [[firstFrame, endFrame, medianCents], ...], in order,
    non-overlapping, each at least MIN_NOTE_FRAMES long."""
    smooth = mean_smooth(cents, SEGMENT_SMOOTH_FRAMES)
    spans: list[list[int]] = []
    for a, b in voiced_runs(cents):
        spans.extend(_split_run(smooth, a, b))

    def pitch_of(span: list[int]) -> float:
        return median(cents[span[0]:span[1]])

    # Too short to be a note: fold into a touching neighbour (the closer in
    # pitch), else drop. Glide fragments end up inside the notes they join.
    changed = True
    while changed:
        changed = False
        for i, span in enumerate(spans):
            if span[1] - span[0] >= MIN_NOTE_FRAMES:
                continue
            here = pitch_of(span)
            left = spans[i - 1] if i > 0 and spans[i - 1][1] == span[0] else None
            right = spans[i + 1] if i + 1 < len(spans) and spans[i + 1][0] == span[1] else None
            options = [(abs(pitch_of(s) - here), s) for s in (left, right) if s is not None]
            if options:
                _, target = min(options, key=lambda o: o[0])
                target[0] = min(target[0], span[0])
                target[1] = max(target[1], span[1])
            del spans[i]
            changed = True
            break

    merged: list[list[int]] = []
    for span in spans:
        if merged and span[0] - merged[-1][1] <= MERGE_GAP_FRAMES \
                and abs(pitch_of(span) - pitch_of(merged[-1])) <= MERGE_CENTS:
            merged[-1][1] = span[1]
        else:
            merged.append(list(span))
    notes = []
    for a, b in merged:
        voiced = [c for c in cents[a:b] if c > 0]
        if b - a >= MIN_NOTE_FRAMES and voiced:
            notes.append([a, b, median(voiced)])
    return notes


def tuning_offset(cents: list[float]) -> float:
    """How far the singing sits from A440 semitones, in cents (-50, 50]:
    the circular mean of each voiced frame's distance to a semitone."""
    sin_sum = cos_sum = 0.0
    for c in cents:
        if c > 0:
            angle = 2.0 * math.pi * (c % 100.0) / 100.0
            sin_sum += math.sin(angle)
            cos_sum += math.cos(angle)
    if sin_sum == 0 and cos_sum == 0:
        return 0.0
    offset = math.atan2(sin_sum, cos_sum) * 100.0 / (2.0 * math.pi)
    return offset if offset > -50.0 else offset + 100.0


def _pearson(a: list[float], b: list[float]) -> float:
    n = len(a)
    ma, mb = sum(a) / n, sum(b) / n
    num = sum((x - ma) * (y - mb) for x, y in zip(a, b))
    den = math.sqrt(sum((x - ma) ** 2 for x in a) * sum((y - mb) ** 2 for y in b))
    return num / den if den else 0.0


def estimate_key(notes: list[list[float]], offset: float = 0.0) -> dict | None:
    """Krumhansl–Kessler key from the notes' pitch classes, weighted by length."""
    total = sum((b - a) * HOP_MS for a, b, _ in notes)
    if len(notes) < KEY_MIN_NOTES or total < KEY_MIN_MS:
        return None
    hist = [0.0] * 12
    for a, b, c in notes:
        hist[int(round((c - offset) / 100.0)) % 12] += (b - a) * HOP_MS
    best = None
    for tonic in range(12):
        for mode, profile in (("major", MAJOR_PROFILE), ("minor", MINOR_PROFILE)):
            rotated = [profile[(pc - tonic) % 12] for pc in range(12)]
            r = _pearson(hist, rotated)
            if best is None or r > best[0]:
                best = (r, tonic, mode)
    if best is None:
        return None
    r, tonic, mode = best
    return {"tonic": tonic, "mode": mode, "confidence": round(max(0.0, min(1.0, r)), 3)}


def build_melody(db: list[float], times: list[float], hz: list[float], conf: list[float],
                 threshold: float, tracker: str, duration_ms: int) -> dict:
    """The JSON document from per-frame loudness (dBFS, one per 20 ms frame)
    and a tracker's frames (centre times in s, Hz, confidence, voiced cutoff)."""
    n = frame_count(duration_ms)
    db = (list(db) + [-120.0] * n)[:n]
    active = activity_mask(db)
    cents_in = [hz_to_cents(f) if f and f > 0 and math.isfinite(f) else 0.0 for f in hz]
    grid_c, grid_conf = resample_to_grid(list(times), cents_in, list(conf), n)
    cents = [grid_c[k] if grid_c[k] > 0 and grid_conf[k] >= threshold and active[k] else 0.0
             for k in range(n)]
    cents = drop_islands(cents)
    cents = median_smooth(cents)
    cents = fix_octaves(cents)
    cents = drop_islands(cents)
    notes = segment_notes(cents)
    key = estimate_key(notes, tuning_offset(cents))
    return {
        "version": VERSION,
        "hopMs": HOP_MS,
        "durationMs": int(duration_ms),
        "tracker": tracker,
        "pitch": [int(round(c)) if c > 0 else 0 for c in cents],
        "level": level_values(db),
        "notes": [[a * HOP_MS, b * HOP_MS, int(round(c))] for a, b, c in notes],
        "key": key,
    }


def write_json(melody: dict, out: Path) -> None:
    out = Path(out)
    tmp = out.with_name(out.name + ".tmp")
    tmp.write_text(json.dumps(melody, separators=(",", ":")))
    os.replace(tmp, out)


# MARK: - numpy: decoding, loudness, pitch tracking


def decode(path: str | Path):
    """Any audio file → mono float32 at RATE (ffmpeg)."""
    return decode_args(["-i", str(path)])


def decode_args(args: list[str]):
    import numpy as np

    cmd = ["ffmpeg", "-nostdin", "-v", "error", *args, "-vn", "-ac", "1", "-ar", str(RATE),
           "-f", "s16le", "-"]
    raw = subprocess.run(cmd, check=True, capture_output=True).stdout
    return np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0


def frame_db(samples, n_frames: int) -> list[float]:
    """RMS dBFS of each 20 ms frame (the last one zero-padded)."""
    import numpy as np

    padded = np.zeros(n_frames * HOP, dtype=np.float64)
    m = min(len(samples), len(padded))
    padded[:m] = samples[:m]
    frames = padded.reshape(n_frames, HOP)
    rms = np.sqrt(np.mean(frames * frames, axis=1) + 1e-12)
    return (20.0 * np.log10(rms)).tolist()


def track_swiftf0(samples):
    from swift_f0 import SwiftF0

    threads = max(1, min(4, os.cpu_count() or 1))
    result = SwiftF0(threads=threads, spin=False).detect(samples, RATE, fmin=FMIN, fmax=FMAX)
    return result.timestamps, result.pitch_hz, result.confidence, 0.5, "swiftf0"


def track_crepe(samples):
    import numpy as np
    import torch
    import torchcrepe

    model = os.environ.get("DROME_KARAOKE_CREPE_MODEL", "tiny").strip() or "tiny"
    hop = RATE // 100
    with torch.inference_mode():
        audio = torch.from_numpy(np.ascontiguousarray(samples, dtype=np.float32)).unsqueeze(0)
        # Small batches: the full model's activations take GBs at 1024 frames.
        pitch, periodicity = torchcrepe.predict(
            audio, RATE, hop, FMIN, FMAX, model=model, decoder=torchcrepe.decode.viterbi,
            return_periodicity=True, batch_size=128, device="cpu", pad=True)
        periodicity = torchcrepe.filter.median(periodicity, 3)
    pitch = pitch[0].numpy()
    periodicity = periodicity[0].numpy()
    times = np.arange(len(pitch)) * hop / RATE
    return times, pitch, periodicity, 0.35, f"torchcrepe-{model}"


YIN_FRAME = 1024
YIN_THRESHOLD = 0.15


def track_yin(samples):
    """Plain YIN (de Cheveigné & Kawahara) on the 20 ms grid, vectorised."""
    import numpy as np

    x = np.asarray(samples, dtype=np.float64)
    n = max(1, -(-len(x) // HOP))
    tau_min = max(2, int(RATE / FMAX))
    tau_max = int(RATE / FMIN) + 1
    width = YIN_FRAME - tau_max
    # Frame k is centred on (k + 0.5) * HOP.
    pad_left = YIN_FRAME // 2 - HOP // 2
    padded = np.zeros(pad_left + n * HOP + YIN_FRAME, dtype=np.float64)
    padded[pad_left:pad_left + len(x)] = x
    nfft = 1 << int(math.ceil(math.log2(YIN_FRAME + width)))
    taus = np.arange(tau_max + 1)
    times = (np.arange(n) + 0.5) * HOP / RATE
    hz = np.zeros(n)
    conf = np.zeros(n)
    batch = 2048
    for b0 in range(0, n, batch):
        b1 = min(n, b0 + batch)
        idx = (np.arange(b0, b1) * HOP)[:, None] + np.arange(YIN_FRAME)[None, :]
        frames = padded[idx]
        frames = frames - frames.mean(axis=1, keepdims=True)
        head = np.zeros_like(frames)
        head[:, :width] = frames[:, :width]
        spec = np.fft.rfft(frames, nfft) * np.conj(np.fft.rfft(head, nfft))
        acf = np.fft.irfft(spec, nfft)[:, :tau_max + 1]
        cs = np.concatenate([np.zeros((b1 - b0, 1)), np.cumsum(frames * frames, axis=1)], axis=1)
        e1 = cs[:, width][:, None]
        e2 = cs[:, taus + width] - cs[:, taus]
        diff = np.maximum(e1 + e2 - 2.0 * acf, 0.0)
        running = np.cumsum(diff[:, 1:], axis=1)
        cmnd = np.ones_like(diff)
        cmnd[:, 1:] = diff[:, 1:] * taus[1:][None, :] / np.maximum(running, 1e-12)
        for row in range(b1 - b0):
            d = cmnd[row]
            if e1[row, 0] < 1e-7:
                continue
            below = np.nonzero(d[tau_min:tau_max] < YIN_THRESHOLD)[0]
            if below.size:
                tau = tau_min + int(below[0])
                while tau + 1 < tau_max and d[tau + 1] < d[tau]:
                    tau += 1
            else:
                tau = tau_min + int(np.argmin(d[tau_min:tau_max]))
            shift = 0.0
            if tau_min < tau < tau_max:
                a, bb, c = d[tau - 1], d[tau], d[tau + 1]
                den = a - 2.0 * bb + c
                if den > 0:
                    shift = 0.5 * (a - c) / den
            period = tau + max(-0.5, min(0.5, shift))
            hz[b0 + row] = RATE / period
            conf[b0 + row] = max(0.0, min(1.0, 1.0 - float(d[tau])))
    return times, hz, conf, 0.8, "yin"


TRACKERS = {"swiftf0": track_swiftf0, "crepe": track_crepe, "yin": track_yin}
ORDER = ("swiftf0", "crepe", "yin")


class NoTrackerError(ImportError):
    """No pitch tracker is installed (not even numpy, for the built-in YIN)."""


def track(samples, preferred: str = "auto"):
    """(times, hz, conf, threshold, label) from the first tracker that works.
    NoTrackerError when none is installed, RuntimeError when all of them fail."""
    preferred = (preferred or "auto").strip().lower()
    order = list(ORDER)
    if preferred in TRACKERS:
        order.remove(preferred)
        order.insert(0, preferred)
    errors = []
    installed = False
    for name in order:
        try:
            return TRACKERS[name](samples)
        except ImportError:
            errors.append(f"{name}: not installed")
        except Exception as exc:  # noqa: BLE001 — fall through to the next tracker
            installed = True
            errors.append(f"{name}: {exc}")
    if not installed:
        raise NoTrackerError("no pitch tracker installed: " + "; ".join(errors))
    raise RuntimeError("no pitch tracker worked: " + "; ".join(errors))


def melody_from_samples(samples, tracker: str = "auto") -> dict:
    duration_ms = int(round(len(samples) * 1000.0 / RATE))
    n = frame_count(duration_ms)
    db = frame_db(samples, n)
    times, hz, conf, threshold, label = track(samples, tracker)
    return build_melody(db, list(map(float, times)), list(map(float, hz)), list(map(float, conf)),
                        threshold, label, duration_ms)


def main(argv: list[str]) -> int:
    args = list(argv[1:])
    tracker = os.environ.get("DROME_KARAOKE_TRACKER", "auto")
    if "--tracker" in args:
        i = args.index("--tracker")
        if i + 1 >= len(args):
            print(__doc__, file=sys.stderr)
            return 2
        tracker = args[i + 1]
        del args[i:i + 2]
    if len(args) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        melody = melody_from_samples(decode(args[0]), tracker)
        write_json(melody, Path(args[1]))
    except subprocess.CalledProcessError as exc:
        err = (exc.stderr or b"").decode("utf-8", "replace").strip()
        print(f"ffmpeg failed: {err[-400:]}", file=sys.stderr)
        return 1
    except Exception as exc:  # noqa: BLE001
        print(str(exc), file=sys.stderr)
        return 1
    print(f"{melody['tracker']}: {len(melody['notes'])} notes, key {melody['key']}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
