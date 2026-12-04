#!/usr/bin/env python3
"""Make karaoke mixes (vocals removed or turned down) from one audio file.

Used by the companion's sing-along queue (singalong.go):

    separate_vocals.py INPUT PREFIX  → writes PREFIX.v<N>.m4a per level; prints "PROGRESS 0.42"
    separate_vocals.py --check       → exit 0 when demucs + ffmpeg are usable

Demucs (htdemucs, two stems) splits vocals from everything else. Each level N
is the no-vocals stem plus the vocals stem at N% (v0 is the plain
instrumental), encoded as AAC in an MP4 container with faststart so AVPlayer
can seek it over HTTP. Every mix keeps the input's length, so synced lyrics
stay in time and the app can switch level mid-song at the same position.

Env: DROME_SINGALONG_LEVELS (percentages, default "0"), DROME_SINGALONG_MODEL
(default htdemucs), DROME_SINGALONG_THREADS (torch threads; default: all cores).
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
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
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    src, prefix = Path(argv[1]), argv[2]
    model = os.environ.get("DROME_SINGALONG_MODEL", "htdemucs").strip() or "htdemucs"
    levels = levels_from_env()
    with tempfile.TemporaryDirectory(prefix="singalong-", dir=Path(prefix).parent) as tmp:
        try:
            wav = run_demucs(src, Path(tmp), model)
            for i, level in enumerate(levels):
                encode(wav, Path(f"{prefix}.v{level}.m4a"), level)
                print(f"PROGRESS {0.95 + 0.05 * (i + 1) / len(levels):.3f}", flush=True)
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
