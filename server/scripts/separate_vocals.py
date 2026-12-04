#!/usr/bin/env python3
"""Make karaoke mixes (vocals removed or turned down) from one audio file.

Used by the companion's sing-along queue (singalong.go):

    separate_vocals.py INPUT PREFIX  → writes PREFIX.v<N>.m4a per level, plus
                                       PREFIX.v100.m4a and PREFIX.vocals.json;
                                       prints "PROGRESS 0.42"
    separate_vocals.py --extras INPUT PREFIX
                                     → only PREFIX.v100.m4a and PREFIX.vocals.json,
                                       for songs separated before those existed
                                       (needs DROME_SINGALONG_MIX_PREFIX; no Demucs)
    separate_vocals.py --check       → exit 0 when demucs + ffmpeg are usable

Demucs (htdemucs, two stems) splits vocals from everything else. Each level N
is the no-vocals stem plus the vocals stem at N% (v0 is the plain
instrumental), encoded as AAC in an MP4 container with faststart so AVPlayer
can seek it over HTTP. Every mix keeps the input's length, so synced lyrics
stay in time and the app can switch level mid-song at the same position.

v100 is the input itself, encoded the same way. The app switches to it for
"Original" or when karaoke is turned off mid-song: a Navidrome transcode can't
be resumed mid-song (it ignores byte ranges), and this file lines up exactly
with the mixes.

vocals.json is when someone is singing, from the vocals stem:
{"version": 1, "segments": [[startMs, endMs], ...]}. The app uses it to end
each line's last word when the voice actually stops. In --extras mode the
vocals come from the difference between the loudest premixed level and the
instrumental (that difference is just the vocals, turned down).

Env: DROME_SINGALONG_LEVELS (percentages, default "0"), DROME_SINGALONG_MODEL
(default htdemucs), DROME_SINGALONG_THREADS (torch threads; default: all cores).
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import json
import tempfile
from pathlib import Path

PERCENT = re.compile(rb"(\d{1,3})%\|")


def check() -> int:
    missing = []
    try:
        import demucs  # noqa: F401
    except Exception:  # noqa: BLE001
        missing.append("demucs")
    if shutil.which("ffmpeg") is None:
        missing.append("ffmpeg")
    if missing:
        print("missing: " + ", ".join(missing), file=sys.stderr)
        return 1
    return 0


def run_demucs(src: Path, work: Path, model: str) -> Path:
    cmd = [
        sys.executable, "-m", "demucs",
        "--two-stems=vocals",
        "-n", model,
        "-d", "cpu",
        "-o", str(work),
        "--filename", "{stem}.{ext}",
        str(src),
    ]
    env = os.environ.copy()
    threads = os.environ.get("DROME_SINGALONG_THREADS", "").strip()
    if threads.isdigit() and int(threads) > 0:
        for key in ("OMP_NUM_THREADS", "MKL_NUM_THREADS", "OPENBLAS_NUM_THREADS"):
            env[key] = threads
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env)
    assert proc.stderr is not None
    tail = b""
    last = -1
    # tqdm redraws with \r, not newlines — read raw chunks.
    while True:
        chunk = proc.stderr.read1(4096) if hasattr(proc.stderr, "read1") else proc.stderr.read(4096)
        if not chunk:
            break
        tail = (tail + chunk)[-4000:]
        for m in PERCENT.finditer(chunk):
            pct = min(int(m.group(1)), 100)
            if pct != last:
                last = pct
                # Separation is ~95% of the work; encoding is the rest.
                print(f"PROGRESS {pct * 0.95 / 100:.3f}", flush=True)
    if proc.wait() != 0:
        msg = tail.decode("utf-8", "replace").strip().splitlines()
        raise RuntimeError("demucs failed: " + (msg[-1] if msg else f"exit {proc.returncode}"))
    found = list(work.rglob("no_vocals.wav"))
    if not found:
        raise RuntimeError("demucs produced no no_vocals.wav")
    vocals = found[0].with_name("vocals.wav")
    if not vocals.exists():
        raise RuntimeError("demucs produced no vocals.wav")
    return found[0]


def encode(no_vocals: Path, out: Path, level: int) -> None:
    """no_vocals + vocals × level% → AAC/MP4 at `out`."""
    cmd = ["ffmpeg", "-y", "-v", "error", "-i", str(no_vocals)]
    if level > 0:
        vocals = no_vocals.with_name("vocals.wav")
        cmd += [
            "-i", str(vocals),
            "-filter_complex",
            f"[1:a]volume={level / 100:.3f}[v];[0:a][v]amix=inputs=2:normalize=0:duration=first[out]",
            "-map", "[out]",
        ]
    cmd += ["-c:a", "aac", "-b:a", "256k", "-movflags", "+faststart", "-f", "mp4", str(out)]
    subprocess.run(cmd, check=True, capture_output=True)


def encode_original(src: Path, out: Path) -> None:
    """The input as AAC/MP4, like the mixes (same timeline, seekable)."""
    cmd = ["ffmpeg", "-y", "-v", "error", "-i", str(src), "-vn", "-map", "0:a:0",
           "-c:a", "aac", "-b:a", "256k", "-movflags", "+faststart", "-f", "mp4", str(out)]
    subprocess.run(cmd, check=True, capture_output=True)


ACTIVITY_RATE = 16000
ACTIVITY_FRAME_MS = 20
# Bridge breaths and consonant dips inside one phrase; drop clicks.
ACTIVITY_BRIDGE_MS = 200
ACTIVITY_MIN_MS = 100


def decode_mono(args: list[str]):
    """ffmpeg inputs/filters → mono float32 samples at ACTIVITY_RATE."""
    import numpy as np

    cmd = ["ffmpeg", "-v", "error", *args, "-ac", "1", "-ar", str(ACTIVITY_RATE),
           "-f", "s16le", "-"]
    raw = subprocess.run(cmd, check=True, capture_output=True).stdout
    return np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0


def singing_segments(samples) -> list[list[int]]:
    """[[startMs, endMs], ...] where the vocals are clearly present.

    Threshold is relative to this song's loud vocal frames so quiet and loud
    mixes behave the same; the floor keeps separation bleed out.
    """
    import numpy as np

    frame = ACTIVITY_RATE * ACTIVITY_FRAME_MS // 1000
    n = len(samples) // frame
    if n == 0:
        return []
    frames = samples[: n * frame].reshape(n, frame)
    rms = np.sqrt(np.mean(frames * frames, axis=1) + 1e-12)
    db = 20 * np.log10(rms)
    loud = db[db > -70]
    if loud.size == 0:
        return []
    threshold = max(float(np.percentile(loud, 95)) - 20.0, -55.0)
    active = db > threshold

    segments: list[list[int]] = []
    start = None
    for i, on in enumerate(active):
        if on and start is None:
            start = i
        elif not on and start is not None:
            segments.append([start, i])
            start = None
    if start is not None:
        segments.append([start, n])

    bridge = ACTIVITY_BRIDGE_MS // ACTIVITY_FRAME_MS
    merged: list[list[int]] = []
    for seg in segments:
        if merged and seg[0] - merged[-1][1] <= bridge:
            merged[-1][1] = seg[1]
        else:
            merged.append(seg)
    shortest = ACTIVITY_MIN_MS // ACTIVITY_FRAME_MS
    return [[a * ACTIVITY_FRAME_MS, b * ACTIVITY_FRAME_MS]
            for a, b in merged if b - a >= shortest]


def write_activity(samples, out: Path) -> None:
    payload = {"version": 1, "segments": singing_segments(samples)}
    out.write_text(json.dumps(payload, separators=(",", ":")))


def extras(src: Path, prefix: str) -> int:
    """v100 + vocals.json for a song whose mixes already exist."""
    mixes = os.environ.get("DROME_SINGALONG_MIX_PREFIX", "").strip()
    levels = [n for n in levels_from_env() if n > 0]
    if not mixes or not levels:
        print("extras needs DROME_SINGALONG_MIX_PREFIX and a level above 0", file=sys.stderr)
        return 2
    loudest = max(levels)
    instrumental = Path(f"{mixes}.v0.m4a")
    mix = Path(f"{mixes}.v{loudest}.m4a")
    for p in (instrumental, mix):
        if not p.exists():
            print(f"missing {p.name}", file=sys.stderr)
            return 1
    try:
        encode_original(src, Path(f"{prefix}.v100.m4a"))
        print("PROGRESS 0.500", flush=True)
        vocals = decode_mono([
            "-i", str(mix), "-i", str(instrumental),
            "-filter_complex", "[1:a]volume=-1[n];[0:a][n]amix=inputs=2:normalize=0:duration=first",
        ])
        write_activity(vocals, Path(f"{prefix}.vocals.json"))
    except subprocess.CalledProcessError as exc:
        err = (exc.stderr or b"").decode("utf-8", "replace").strip()
        print(f"ffmpeg failed: {err[-400:]}", file=sys.stderr)
        return 1
    except Exception as exc:  # noqa: BLE001
        print(str(exc), file=sys.stderr)
        return 1
    print("PROGRESS 1.000", flush=True)
    return 0


def levels_from_env() -> list[int]:
    out = {0}
    for part in os.environ.get("DROME_SINGALONG_LEVELS", "0").split(","):
        part = part.strip()
        if part.isdigit() and 0 < int(part) < 100:
            out.add(int(part))
    return sorted(out)


def main(argv: list[str]) -> int:
    if argv[1:] == ["--check"]:
        return check()
    if len(argv) == 4 and argv[1] == "--extras":
        return extras(Path(argv[2]), argv[3])
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    src, prefix = Path(argv[1]), argv[2]
    model = os.environ.get("DROME_SINGALONG_MODEL", "htdemucs").strip() or "htdemucs"
    levels = levels_from_env()
    with tempfile.TemporaryDirectory(prefix="singalong-", dir=Path(prefix).parent) as tmp:
        try:
            wav = run_demucs(src, Path(tmp), model)
            steps = len(levels) + 1
            for i, level in enumerate(levels):
                encode(wav, Path(f"{prefix}.v{level}.m4a"), level)
                print(f"PROGRESS {0.95 + 0.05 * (i + 1) / steps:.3f}", flush=True)
            encode_original(src, Path(f"{prefix}.v100.m4a"))
            write_activity(decode_mono(["-i", str(wav.with_name("vocals.wav"))]),
                           Path(f"{prefix}.vocals.json"))
        except subprocess.CalledProcessError as exc:
            err = (exc.stderr or b"").decode("utf-8", "replace").strip()
            print(f"ffmpeg failed: {err[-400:]}", file=sys.stderr)
            return 1
        except Exception as exc:  # noqa: BLE001
            print(str(exc), file=sys.stderr)
            return 1
    print("PROGRESS 1.000", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
