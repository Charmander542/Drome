#!/usr/bin/env python3
"""Write tempo, loudness and mood tags onto audio files for Boop's Vibe Tuner.

Navidrome passes three standard tags through to apps, so those are what this
writes:

  BPM                          tempo (Essentia RhythmExtractor2013)
  REPLAYGAIN_TRACK_GAIN/_PEAK  EBU R128 loudness via ffmpeg, -18 LUFS reference
                               (R128_TRACK_GAIN on Opus)
  MOOD                         happy, sad, relaxed, aggressive, party, danceable,
                               instrumental, acoustic, electronic
                               (Essentia Discogs-EffNet classifiers)

BPM and ReplayGain tags a file already has are kept unless --force. MOOD values
this tool doesn't produce (your own) are kept; its own words are rewritten.

Tag the whole library once. It's resumable: stop it any time and rerun.

  drome-audio-tag --status     how much of the library is done
  drome-audio-tag --all        analyze every song that still needs it

Library passes (--all, --path) keep each file's modified time, so download
bookkeeping and the MP3 mirror don't mistake old songs for new ones. Navidrome
only re-reads such files on a full scan, so the pass ends by asking for one.
After a download the server runs --since-epoch instead: those files are new,
keep their fresh modified time, and the download's own scan picks them up.
"""
from __future__ import annotations

import argparse
import concurrent.futures as cf
import contextlib
import fcntl
import hashlib
import importlib.util
import json
import multiprocessing as mp
import os
import random
import re
import shutil
import signal
import socket
import sqlite3
import string
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

AUDIO_EXTS = {".flac", ".m4a", ".mp3", ".ogg", ".opus", ".wav", ".aiff", ".aif"}

# Bump when analysis changes enough that every file should be redone.
ANALYSIS_VERSION = 1
RG_REFERENCE_LUFS = -18.0  # ReplayGain 2.0
R128_OFFSET_DB = -5.0  # Opus R128_* tags are relative to -23 LUFS (RFC 7845)
MIN_BPM_CONFIDENCE = 1.0  # RhythmExtractor2013 multifeature confidence, 0..5.32
ANALYSIS_WINDOW_SEC = 240  # tempo + mood look at the middle 4 minutes at most
RECENT_SKIP_SEC = 600  # library passes leave files a download may still be writing
TEMP_SUFFIX = ".drome-tag"  # hidden copies being tagged; stale ones are swept

EMBEDDING_MODEL = "discogs-effnet-bs64-1"
HEAD_SUFFIX = "discogs-effnet-1"
DEFAULT_MODELS_DIR = "/usr/local/share/drome/essentia-models"

# (classifier head, MOOD word = its positive class, minimum probability)
MOOD_HEADS: list[tuple[str, str, float]] = [
    ("mood_happy", "happy", 0.65),
    ("mood_sad", "sad", 0.65),
    ("mood_relaxed", "relaxed", 0.65),
    ("mood_aggressive", "aggressive", 0.65),
    ("mood_party", "party", 0.65),
    ("danceability", "danceable", 0.70),
    # A wrong "instrumental" pushes a vocal song out of Chill and Heartbreak.
    ("voice_instrumental", "instrumental", 0.75),
    ("mood_acoustic", "acoustic", 0.70),
    ("mood_electronic", "electronic", 0.70),
]
OUR_MOODS = {word for _, word, _ in MOOD_HEADS}

ID3_GAIN = "replaygain_track_gain"
ID3_PEAK = "replaygain_track_peak"
MP4_GAIN = "----:com.apple.iTunes:replaygain_track_gain"
MP4_PEAK = "----:com.apple.iTunes:replaygain_track_peak"
MP4_MOOD = "----:com.apple.iTunes:MOOD"


class AnalysisError(Exception):
    pass


# --------------------------------------------------------------------------
# Pure decisions (unit-tested)
# --------------------------------------------------------------------------


@dataclass
class Existing:
    """Tags a file already carries."""

    bpm: int | None = None
    has_gain: bool = False
    moods: list[str] = field(default_factory=list)
    duration: float | None = None


@dataclass
class TagPlan:
    """What to write. None leaves that tag alone."""

    bpm: int | None = None
    bpm_note: str = ""
    gain_db: float | None = None
    peak: float | None = None
    moods: list[str] | None = None


def mood_words(probs: dict[str, float]) -> list[str]:
    """MOOD words whose classifier cleared its bar, most confident first."""
    picked = [
        (probs[word], word)
        for _, word, threshold in MOOD_HEADS
        if probs.get(word, 0.0) >= threshold
    ]
    return [word for _, word in sorted(picked, reverse=True)]


def fold_bpm(bpm: float, probs: dict[str, float]) -> tuple[float, str]:
    """Undo the beat tracker's octave slips using the mood models.

    Slow ballads often come back at double time (150 for a 75 bpm song),
    which would read as a high-energy track. Calm, undanceable songs get
    halved; clearly danceable or aggressive songs under 72 get doubled.
    """
    calm = (
        probs.get("relaxed", 0.0) >= 0.7
        or probs.get("sad", 0.0) >= 0.7
        or probs.get("acoustic", 0.0) >= 0.8
    )
    busy = (
        probs.get("danceable", 0.0) >= 0.5
        or probs.get("party", 0.0) >= 0.5
        or probs.get("aggressive", 0.0) >= 0.5
    )
    if bpm >= 135 and calm and not busy:
        return bpm / 2, "halved"
    driving = (
        probs.get("danceable", 0.0) >= 0.8
        or probs.get("party", 0.0) >= 0.7
        or probs.get("aggressive", 0.0) >= 0.7
    )
    if bpm < 72 and driving and not calm:
        return bpm * 2, "doubled"
    return bpm, ""


def format_gain(gain_db: float) -> str:
    return f"{gain_db:.2f} dB"


def format_peak(peak: float) -> str:
    return f"{peak:.6f}"


def r128_gain(gain_db: float) -> int:
    """ReplayGain dB (-18 LUFS reference) as an Opus R128 Q7.8 value."""
    q = round((gain_db + R128_OFFSET_DB) * 256)
    return max(-32768, min(32767, q))


def split_moods(values: list[str]) -> list[str]:
    """MOOD values split the way Navidrome splits them (; / ,)."""
    out: list[str] = []
    for value in values:
        for part in re.split(r"[;/,]", value or ""):
            part = part.strip()
            if part:
                out.append(part)
    return out


def merge_moods(existing: list[str], ours: list[str]) -> list[str]:
    """Keep moods we don't produce; replace our own words with fresh ones."""
    out: list[str] = []
    seen: set[str] = set()
    for mood in [m for m in existing if m.lower() not in OUR_MOODS] + ours:
        if mood.lower() not in seen:
            seen.add(mood.lower())
            out.append(mood)
    return out


def plan_tags(
    result: dict,
    existing: Existing,
    need_bpm: bool,
    need_gain: bool,
    ran_moods: bool,
) -> TagPlan:
    plan = TagPlan()
    probs = result.get("probs") or {}
    if need_bpm and result.get("bpm_raw"):
        if result.get("bpm_confidence", 0.0) >= MIN_BPM_CONFIDENCE:
            bpm, note = fold_bpm(float(result["bpm_raw"]), probs)
            rounded = int(round(bpm))
            if 40 <= rounded <= 250:
                plan.bpm, plan.bpm_note = rounded, note
    lufs = result.get("lufs")
    if need_gain and lufs is not None and lufs > -70.0:
        plan.gain_db = round(RG_REFERENCE_LUFS - lufs, 2)
        peak_dbtp = result.get("peak_dbtp")
        if peak_dbtp is not None:
            plan.peak = 10 ** (peak_dbtp / 20.0)
    if ran_moods:
        plan.moods = merge_moods(existing.moods, mood_words(probs))
    return plan


def has_changes(plan: TagPlan, existing: Existing) -> bool:
    if plan.bpm is not None and plan.bpm != existing.bpm:
        return True
    if plan.gain_db is not None:
        return True
    if plan.moods is not None:
        return sorted(m.lower() for m in plan.moods) != sorted(m.lower() for m in existing.moods)
    return False


def parse_ebur128(text: str) -> dict:
    """Integrated loudness (LUFS) and true peak (dBTP) from ffmpeg's summary."""
    at = text.rfind("Summary:")
    if at < 0:
        raise AnalysisError("ffmpeg printed no loudness summary")
    summary = text[at:]
    m = re.search(r"\bI:\s*(-?(?:\d+(?:\.\d+)?|inf))\s*LUFS", summary)
    if not m:
        raise AnalysisError("no integrated loudness in ffmpeg summary")
    out: dict = {"lufs": float(m.group(1))}
    peak = re.search(r"True peak:\s*Peak:\s*(-?(?:\d+(?:\.\d+)?|inf))\s*dB", summary)
    if peak and "inf" not in peak.group(1):
        out["peak_dbtp"] = float(peak.group(1))
    return out


def analysis_window(duration: float | None) -> tuple[float, float | None]:
    """(start, length) of the stretch tempo and mood listen to."""
    if not duration or duration <= ANALYSIS_WINDOW_SEC:
        return 0.0, None
    return (duration - ANALYSIS_WINDOW_SEC) / 2.0, float(ANALYSIS_WINDOW_SEC)


# --------------------------------------------------------------------------
# Tags (mutagen)
# --------------------------------------------------------------------------


def _open_audio(path: Path, cls=None):
    """Open with mutagen, sniffing the format unless `cls` names it."""
    from mutagen import File as MutagenFile
    from mutagen.aiff import AIFF
    from mutagen.flac import FLAC
    from mutagen.mp3 import MP3
    from mutagen.mp4 import MP4
    from mutagen.ogg import OggFileType
    from mutagen.wave import WAVE

    audio = cls(path) if cls is not None else MutagenFile(path)
    if audio is None:
        raise AnalysisError("not an audio format mutagen understands")
    if isinstance(audio, MP4):
        return audio, "mp4"
    if isinstance(audio, (MP3, WAVE, AIFF)):
        return audio, "id3"
    if isinstance(audio, (FLAC, OggFileType)):
        return audio, "vorbis"
    raise AnalysisError(f"unsupported container {type(audio).__name__}")


def _first_number(values) -> int | None:
    for value in values or []:
        m = re.search(r"\d+(?:\.\d+)?", str(value))
        if m:
            bpm = int(round(float(m.group(0))))
            if bpm > 0:
                return bpm
    return None


def read_existing(path: Path) -> Existing:
    audio, kind = _open_audio(path)
    info = getattr(audio, "info", None)
    existing = Existing(duration=float(getattr(info, "length", 0.0) or 0.0) or None)
    tags = audio.tags
    if tags is None:
        return existing
    if kind == "id3":
        # ID3v2.3 has no TMOO, so Mp3tag and ffmpeg write TXXX:MOOD (and often TXXX:BPM).
        existing.bpm = _first_number([t for f in tags.getall("TBPM") for t in f.text] + _txxx(tags, "bpm"))
        existing.has_gain = bool(_txxx_keys(tags, (ID3_GAIN,)))
        existing.moods = split_moods([t for f in tags.getall("TMOO") for t in f.text] + _txxx(tags, "mood"))
    elif kind == "vorbis":
        existing.bpm = _first_number(tags.get("BPM"))
        existing.has_gain = "REPLAYGAIN_TRACK_GAIN" in tags or "R128_TRACK_GAIN" in tags
        existing.moods = split_moods(tags.get("MOOD") or [])
    else:
        existing.bpm = _first_number(tags.get("tmpo"))
        existing.has_gain = any(key.lower() == MP4_GAIN.lower() for key in tags.keys())
        existing.moods = split_moods(
            [
                bytes(v).decode("utf-8", "replace")
                for key in tags.keys()
                if key.lower() == MP4_MOOD.lower()
                for v in tags[key]
            ]
        )
    return existing


def _txxx_keys(tags, descs: tuple[str, ...]) -> list[str]:
    """TXXX frame keys whose description matches, ignoring case."""
    return [key for key in tags.keys() if key.upper().startswith("TXXX:") and key[5:].lower() in descs]


def _txxx(tags, desc: str) -> list[str]:
    return [t for key in _txxx_keys(tags, (desc,)) for t in tags[key].text]


def _write_id3(tags, plan: TagPlan) -> None:
    from mutagen.id3 import TBPM, TMOO, TXXX

    if plan.bpm is not None:
        for key in _txxx_keys(tags, ("bpm",)):
            del tags[key]
        tags.setall("TBPM", [TBPM(encoding=3, text=[str(plan.bpm)])])
    if plan.gain_db is not None:
        for key in _txxx_keys(tags, (ID3_GAIN, ID3_PEAK)):
            del tags[key]
        tags.add(TXXX(encoding=3, desc="REPLAYGAIN_TRACK_GAIN", text=[format_gain(plan.gain_db)]))
        if plan.peak is not None:
            tags.add(TXXX(encoding=3, desc="REPLAYGAIN_TRACK_PEAK", text=[format_peak(plan.peak)]))
    if plan.moods is not None:
        # plan.moods already holds any TXXX:MOOD values (read_existing); one frame now.
        for key in _txxx_keys(tags, ("mood",)):
            del tags[key]
        if plan.moods:
            tags.setall("TMOO", [TMOO(encoding=3, text=list(plan.moods))])
        else:
            tags.delall("TMOO")


def _write_vorbis(tags, plan: TagPlan, opus: bool) -> None:
    if plan.bpm is not None:
        tags["BPM"] = [str(plan.bpm)]
    if plan.gain_db is not None:
        if opus:
            # Navidrome prefers REPLAYGAIN_* over R128_*; don't leave stale ones.
            for key in ("REPLAYGAIN_TRACK_GAIN", "REPLAYGAIN_TRACK_PEAK"):
                if key in tags:
                    del tags[key]
            tags["R128_TRACK_GAIN"] = [str(r128_gain(plan.gain_db))]
        else:
            tags["REPLAYGAIN_TRACK_GAIN"] = [format_gain(plan.gain_db)]
            if plan.peak is not None:
                tags["REPLAYGAIN_TRACK_PEAK"] = [format_peak(plan.peak)]
            elif "REPLAYGAIN_TRACK_PEAK" in tags:
                del tags["REPLAYGAIN_TRACK_PEAK"]
    if plan.moods is not None:
        if plan.moods:
            tags["MOOD"] = list(plan.moods)
        elif "MOOD" in tags:
            del tags["MOOD"]


def _write_mp4(tags, plan: TagPlan) -> None:
    from mutagen.mp4 import MP4FreeForm

    if plan.bpm is not None:
        tags["tmpo"] = [plan.bpm]
    if plan.gain_db is not None:
        for key in list(tags.keys()):
            if key.lower() in (MP4_GAIN.lower(), MP4_PEAK.lower()):
                del tags[key]
        tags[MP4_GAIN] = [MP4FreeForm(format_gain(plan.gain_db).encode())]
        if plan.peak is not None:
            tags[MP4_PEAK] = [MP4FreeForm(format_peak(plan.peak).encode())]
    if plan.moods is not None:
        for key in list(tags.keys()):
            if key.lower() == MP4_MOOD.lower():
                del tags[key]
        if plan.moods:
            tags[MP4_MOOD] = [MP4FreeForm(m.encode("utf-8")) for m in plan.moods]


@contextlib.contextmanager
def _signals_deferred():
    """Hold Ctrl-C / SIGTERM until a tag write finishes, so a stop can't tear a file."""
    if threading.current_thread() is not threading.main_thread():
        yield
        return
    pending: list[int] = []
    previous = {sig: signal.getsignal(sig) for sig in (signal.SIGINT, signal.SIGTERM)}
    for sig in previous:
        signal.signal(sig, lambda signum, _frame: pending.append(signum))
    try:
        yield
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
        if pending:
            raise KeyboardInterrupt


class _NoRoom(Exception):
    """The new tags don't fit in the file's padding."""


def _fit_in_place(info) -> int:
    # mutagen asks this before writing a byte. Keeping the old size means
    # nothing after the tags moves: the save is one small in-place write.
    if info.padding < 0:
        raise _NoRoom
    return info.padding


def _tagged(path: Path, plan: TagPlan, cls=None):
    from mutagen.oggopus import OggOpus

    audio, kind = _open_audio(path, cls)
    if audio.tags is None:
        audio.add_tags()
    if kind == "id3":
        _write_id3(audio.tags, plan)
    elif kind == "vorbis":
        _write_vorbis(audio.tags, plan, opus=isinstance(audio, OggOpus))
    else:
        _write_mp4(audio.tags, plan)
    return audio


def _fsync(path: Path) -> None:
    # Best effort: the swap is already atomic; this only orders it on disk.
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass  # some filesystems can't fsync a directory
    finally:
        os.close(fd)


def _save_via_copy(path: Path, plan: TagPlan, cls, before: os.stat_result) -> None:
    # A dot name with no audio extension, so Navidrome, retag and the MP3
    # mirror never pick up the half-made copy.
    fd, name = tempfile.mkstemp(prefix=f".{path.name[:60]}.", suffix=TEMP_SUFFIX, dir=path.parent)
    os.close(fd)
    tmp = Path(name)
    try:
        shutil.copyfile(path, tmp)
        shutil.copystat(path, tmp)  # mode and extended attributes
        if os.stat(tmp).st_gid != before.st_gid:
            os.chown(tmp, -1, before.st_gid)  # keep a shared media group
        _tagged(tmp, plan, cls).save()  # mutagen's default padding leaves room for next time
        _fsync(tmp)
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            tmp.unlink()
        raise
    _fsync(path.parent)


def write_tags(path: Path, plan: TagPlan, keep_mtime: bool) -> None:
    """Write the plan without ever leaving a half-written song behind.

    Tags that fit in the file's padding go in place, as one small write. When
    they don't, mutagen would shift the whole file to make room, and a kill,
    container restart or power cut mid-shift would corrupt it, so the tags go
    onto a copy that atomically replaces the original instead.
    """
    path = Path(os.path.realpath(path))  # a symlinked song: tag the file it points at
    before = os.stat(path)
    with _signals_deferred():
        audio = _tagged(path, plan)
        try:
            audio.save(padding=_fit_in_place)
        except _NoRoom:
            # A swap gives the song a new inode owned by us: not for a hard
            # link (it would split) or a file whose owner or group we can't keep.
            swappable = (
                before.st_nlink == 1
                and before.st_uid == os.geteuid()
                and (before.st_gid == os.getegid() or before.st_gid in os.getgroups())
                and os.access(path.parent, os.W_OK | os.X_OK)
            )
            if swappable:
                _save_via_copy(path, plan, type(audio), before)
            else:
                _tagged(path, plan).save()
        if keep_mtime:
            os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))


# --------------------------------------------------------------------------
# Analysis (ffmpeg + Essentia)
# --------------------------------------------------------------------------


def essentia_installed() -> bool:
    return importlib.util.find_spec("essentia") is not None


def model_files(models_dir: Path) -> list[Path]:
    names = [EMBEDDING_MODEL] + [f"{head}-{HEAD_SUFFIX}" for head, _, _ in MOOD_HEADS]
    return [models_dir / f"{name}.{ext}" for name in names for ext in ("pb", "json")]


def models_present(models_dir: Path) -> bool:
    return all(p.is_file() for p in model_files(models_dir))


class Analyzer:
    """Essentia models, loaded once per process."""

    def __init__(self, models_dir: Path, moods: bool):
        self.es = None
        self.np = None
        self.embedder = None
        self.heads: list[tuple[str, int, object]] = []
        self.problem = ""
        os.environ.setdefault("TF_CPP_MIN_LOG_LEVEL", "3")
        try:
            import numpy as np
            import essentia

            essentia.log.infoActive = False
            essentia.log.warningActive = False
            import essentia.standard as es
        except Exception as e:  # noqa: BLE001
            self.problem = f"Essentia isn't installed ({e.__class__.__name__}); writing loudness only"
            return
        self.np, self.es = np, es
        if moods:
            try:
                self._load_moods(models_dir)
            except Exception as e:  # noqa: BLE001
                self.embedder, self.heads = None, []
                self.problem = f"mood models unavailable in {models_dir} ({e}); writing tempo and loudness only"

    def _load_moods(self, models_dir: Path) -> None:
        def outputs(meta: dict, purpose: str) -> str:
            for out in meta["schema"]["outputs"]:
                if out.get("output_purpose") == purpose:
                    return out["name"]
            raise AnalysisError(f"no {purpose} output in model metadata")

        meta = json.loads((models_dir / f"{EMBEDDING_MODEL}.json").read_text())
        self.embedder = self.es.TensorflowPredictEffnetDiscogs(
            graphFilename=str(models_dir / f"{EMBEDDING_MODEL}.pb"),
            output=outputs(meta, "embeddings"),
        )
        for head, word, _ in MOOD_HEADS:
            base = f"{head}-{HEAD_SUFFIX}"
            meta = json.loads((models_dir / f"{base}.json").read_text())
            # Class order differs per head ([happy, non_happy] vs [non_sad, sad]).
            index = meta["classes"].index(word)
            model = self.es.TensorflowPredict2D(
                graphFilename=str(models_dir / f"{base}.pb"),
                input=meta["schema"]["inputs"][0]["name"],
                output=outputs(meta, "predictions"),
            )
            self.heads.append((word, index, model))

    @property
    def can_tempo(self) -> bool:
        return self.es is not None

    @property
    def can_mood(self) -> bool:
        return self.embedder is not None and bool(self.heads)

    def mood_probs(self, audio16k) -> dict[str, float]:
        embeddings = self.embedder(audio16k)
        return {
            word: float(self.np.mean(model(embeddings), axis=0)[index])
            for word, index, model in self.heads
        }

    def tempo(self, audio44k) -> tuple[float, float]:
        bpm, _beats, confidence, _estimates, _intervals = self.es.RhythmExtractor2013(
            method="multifeature"
        )(audio44k)
        return float(bpm), float(confidence)


def _tail(raw: bytes | str, n: int = 300) -> str:
    text = raw.decode("utf-8", "replace") if isinstance(raw, bytes) else raw
    return " ".join(text.strip().split())[-n:]


def decode_mono(path: Path, rate: int, start: float, length: float | None):
    import numpy as np

    cmd = ["ffmpeg", "-nostdin", "-v", "error"]
    if start > 0:
        cmd += ["-ss", f"{start:.3f}"]
    cmd += ["-i", str(path)]
    if length:
        cmd += ["-t", f"{length:.3f}"]
    cmd += ["-map", "0:a:0", "-ac", "2", "-ar", str(rate), "-f", "f32le", "pipe:1"]
    proc = subprocess.run(cmd, capture_output=True, timeout=600)
    if proc.returncode != 0:
        raise AnalysisError(f"ffmpeg couldn't decode: {_tail(proc.stderr)}")
    samples = np.frombuffer(proc.stdout, dtype=np.float32)
    samples = samples[: samples.size - samples.size % 2].reshape(-1, 2).mean(axis=1)
    return np.ascontiguousarray(samples, dtype=np.float32)


class LoudnessJob:
    """ffmpeg's EBU R128 meter over the whole file, running alongside the models."""

    def __init__(self, path: Path):
        self.log = tempfile.TemporaryFile()
        self.proc = subprocess.Popen(
            [
                "ffmpeg", "-nostdin", "-hide_banner", "-nostats",
                "-i", str(path), "-map", "0:a:0",
                "-af", "ebur128=peak=true:framelog=verbose",
                "-f", "null", "-",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=self.log,
        )

    def finish(self, timeout: float = 900) -> dict:
        self.proc.wait(timeout=timeout)
        self.log.seek(0)
        text = self.log.read().decode("utf-8", "replace")
        if self.proc.returncode != 0:
            raise AnalysisError(f"ffmpeg loudness failed: {_tail(text)}")
        return parse_ebur128(text)

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()
        self.log.close()


def analyze_file(
    path: Path,
    analyzer: Analyzer | None,
    need_bpm: bool,
    need_gain: bool,
    run_moods: bool,
    duration: float | None,
) -> dict:
    result: dict = {}
    start, length = analysis_window(duration)
    loudness = LoudnessJob(path) if need_gain else None
    try:
        if run_moods and analyzer is not None:
            audio = decode_mono(path, 16000, start, length)
            if audio.size >= 16000 * 3:
                result["probs"] = analyzer.mood_probs(audio)
        if need_bpm and analyzer is not None:
            audio = decode_mono(path, 44100, start, length)
            if audio.size >= 44100 * 8:
                result["bpm_raw"], result["bpm_confidence"] = analyzer.tempo(audio)
        if loudness is not None:
            result.update(loudness.finish())
    finally:
        if loudness is not None:
            loudness.close()
    return result


# --------------------------------------------------------------------------
# One file
# --------------------------------------------------------------------------


@dataclass
class Options:
    music_dir: Path
    models_dir: Path
    moods: bool = True
    force: bool = False
    dry_run: bool = False
    keep_mtime: bool = True
    workers: int = 1


def describe(plan: TagPlan, result: dict, existing: Existing, ran_moods: bool) -> str:
    parts: list[str] = []
    if plan.bpm is not None:
        note = f" ({result['bpm_raw']:.0f} {plan.bpm_note})" if plan.bpm_note else ""
        parts.append(f"bpm {plan.bpm}{note}")
    elif existing.bpm:
        parts.append(f"bpm {existing.bpm} kept")
    elif "bpm_confidence" in result:
        parts.append("no steady beat")
    if plan.gain_db is not None:
        parts.append(f"gain {format_gain(plan.gain_db)}")
    elif existing.has_gain:
        parts.append("gain kept")
    if ran_moods:
        ours = [m for m in (plan.moods or []) if m.lower() in OUR_MOODS]
        parts.append("mood " + (", ".join(ours) if ours else "none"))
    return " · ".join(parts) or "nothing to add"


def process_file(path: Path, opts: Options, analyzer: Analyzer | None) -> dict:
    out: dict = {"path": str(path), "status": "failed", "wrote": False, "detail": "", "features": []}
    if analyzer is not None and analyzer.problem:
        out["problem"] = analyzer.problem
    try:
        existing = read_existing(path)
    except Exception as e:  # noqa: BLE001
        out["detail"] = f"can't read tags: {e}"
        return out
    can_tempo = analyzer is not None and analyzer.can_tempo
    can_mood = opts.moods and analyzer is not None and analyzer.can_mood
    need_bpm = can_tempo and (opts.force or not existing.bpm)
    need_gain = opts.force or not existing.has_gain
    result: dict = {}
    if need_bpm or need_gain or can_mood:
        try:
            result = analyze_file(path, analyzer, need_bpm, need_gain, can_mood, existing.duration)
        except Exception as e:  # noqa: BLE001
            out["detail"] = str(e)
            return out
    plan = plan_tags(result, existing, need_bpm, need_gain, can_mood)
    out["changed"] = has_changes(plan, existing)
    if out["changed"] and not opts.dry_run:
        try:
            write_tags(path, plan, keep_mtime=opts.keep_mtime)
        except KeyboardInterrupt:
            raise
        except Exception as e:  # noqa: BLE001
            out["detail"] = f"couldn't write tags: {e}"
            return out
        out["wrote"] = True
    features = ["gain"]
    if can_tempo or existing.bpm:
        features.append("bpm")
    if can_mood:
        features.append("mood")
    st = path.stat()
    out.update(
        status="ok",
        size=st.st_size,
        mtime_ns=st.st_mtime_ns,
        detail=describe(plan, result, existing, can_mood),
        features=features,
        result={
            k: (round(v, 3) if isinstance(v, float) else v)
            for k, v in result.items()
            if k != "probs"
        }
        | ({"probs": {k: round(v, 3) for k, v in result["probs"].items()}} if "probs" in result else {}),
    )
    return out


# Worker processes (spawned, so the parent never loads TensorFlow).
_WORKER: tuple[Options, Analyzer] | None = None


def _init_worker(opts: Options, threads: int) -> None:
    global _WORKER
    for var in ("TF_NUM_INTRAOP_THREADS", "OMP_NUM_THREADS"):
        os.environ[var] = str(threads)
    os.environ["TF_NUM_INTEROP_THREADS"] = "1"
    # The parent handles Ctrl-C / SIGTERM; workers finish the file they're on.
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    # TensorFlow logs startup chatter straight to fd 2; results carry the errors.
    devnull = os.open(os.devnull, os.O_WRONLY)
    os.dup2(devnull, 2)
    os.close(devnull)
    _WORKER = (opts, Analyzer(opts.models_dir, opts.moods))


def _worker_process(path: str) -> dict:
    assert _WORKER is not None
    opts, analyzer = _WORKER
    return process_file(Path(path), opts, analyzer)


# --------------------------------------------------------------------------
# State (what's done), library walk, Navidrome
# --------------------------------------------------------------------------


class State:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.path = path
        self.conn = sqlite3.connect(str(path))
        self.conn.execute(
            """
            CREATE TABLE IF NOT EXISTS files (
              path TEXT PRIMARY KEY,
              size INTEGER NOT NULL,
              mtime_ns INTEGER NOT NULL,
              version INTEGER NOT NULL,
              features TEXT NOT NULL,
              status TEXT NOT NULL,
              detail TEXT NOT NULL DEFAULT '',
              result TEXT NOT NULL DEFAULT '',
              updated_at REAL NOT NULL
            )
            """
        )
        self.conn.execute("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        self.conn.commit()

    def is_done(self, key: str, st: os.stat_result, required: set[str], retry_failed: bool) -> bool:
        row = self.conn.execute(
            "SELECT size, mtime_ns, version, features, status FROM files WHERE path = ?", (key,)
        ).fetchone()
        if not row:
            return False
        size, mtime_ns, version, features, status = row
        if size != st.st_size or mtime_ns != st.st_mtime_ns or version < ANALYSIS_VERSION:
            return False
        if status == "failed":
            return not retry_failed
        return required <= set(features.split(","))

    def record(self, key: str, res: dict) -> None:
        if res["status"] == "ok":
            size, mtime_ns = res["size"], res["mtime_ns"]
        else:
            try:
                st = os.stat(res["path"])
                size, mtime_ns = st.st_size, st.st_mtime_ns
            except OSError:
                return
        self.conn.execute(
            """
            INSERT INTO files (path, size, mtime_ns, version, features, status, detail, result, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET
              size=excluded.size, mtime_ns=excluded.mtime_ns, version=excluded.version,
              features=excluded.features, status=excluded.status, detail=excluded.detail,
              result=excluded.result, updated_at=excluded.updated_at
            """,
            (
                key, size, mtime_ns, ANALYSIS_VERSION, ",".join(res.get("features") or []),
                res["status"], res.get("detail", ""), json.dumps(res.get("result") or {}), time.time(),
            ),
        )
        self.conn.commit()

    def set_meta(self, key: str, value: str) -> None:
        self.conn.execute(
            "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            (key, value),
        )
        self.conn.commit()

    def get_meta(self, key: str) -> str:
        row = self.conn.execute("SELECT value FROM meta WHERE key = ?", (key,)).fetchone()
        return row[0] if row else ""


def default_state_path() -> Path:
    db = os.environ.get("DROME_DB_PATH", "")
    if db:
        return Path(db).resolve().parent / "audio_tags.sqlite"
    return Path(os.environ.get("HOME", "/tmp")) / ".drome" / "audio_tags.sqlite"


def state_key(path: Path, music_dir: Path) -> str:
    try:
        return str(path.relative_to(music_dir))
    except ValueError:
        return str(path)


def iter_audio(music_dir: Path, sweep: bool = False):
    """Audio files under music_dir. `sweep` also deletes copies that a killed
    write left behind (see _save_via_copy)."""
    stale_before = time.time() - RECENT_SKIP_SEC
    for root, dirs, files in os.walk(music_dir):
        dirs[:] = sorted(
            d for d in dirs if not d.startswith(".") and d not in ("Playlists", "@eaDir")
        )
        for name in sorted(files):
            if sweep and name.startswith(".") and name.endswith(TEMP_SUFFIX):
                leftover = Path(root) / name
                with contextlib.suppress(OSError):
                    if leftover.stat().st_mtime < stale_before:
                        leftover.unlink()
                continue
            if name.startswith(".") or os.path.splitext(name)[1].lower() not in AUDIO_EXTS:
                continue
            yield Path(root) / name


def required_features(opts: Options) -> set[str]:
    req = {"gain"}
    if essentia_installed():
        req.add("bpm")
        if opts.moods and models_present(opts.models_dir):
            req.add("mood")
    return req


def trigger_navidrome_scan(full: bool) -> str:
    """Ask Navidrome to rescan (same credentials as the download worker)."""
    user = os.environ.get("DROME_NAVIDROME_SCAN_USER", "")
    password = os.environ.get("DROME_NAVIDROME_SCAN_PASSWORD", "")
    if not user or not password:
        return "no-credentials"
    base = os.environ.get("DROME_NAVIDROME_URL", "http://navidrome:4533").rstrip("/")
    salt = "".join(random.choices(string.ascii_lowercase + string.digits, k=12))
    params = {
        "u": user,
        "t": hashlib.md5((password + salt).encode()).hexdigest(),
        "s": salt,
        "v": "1.16.1",
        "c": "drome-audio-tag",
        "f": "json",
    }
    if full:
        params["fullScan"] = "true"
    try:
        with urllib.request.urlopen(f"{base}/rest/startScan?{urllib.parse.urlencode(params)}", timeout=30) as resp:
            body = json.load(resp).get("subsonic-response", {})
    except Exception as e:  # noqa: BLE001
        return f"error: {e}"
    if body.get("status") != "ok":
        return f"error: {(body.get('error') or {}).get('message', 'unknown')}"
    return "ok"


# --------------------------------------------------------------------------
# Runs
# --------------------------------------------------------------------------


def _fmt_duration(seconds: float) -> str:
    seconds = int(max(0, seconds))
    if seconds < 90:
        return f"{seconds}s"
    minutes = seconds // 60
    if minutes < 90:
        return f"{minutes}m"
    return f"{minutes // 60}h {minutes % 60:02d}m"


@dataclass
class Totals:
    planned: int = 0
    done: int = 0
    wrote: int = 0
    unchanged: int = 0
    failed: int = 0
    interrupted: bool = False


def _crashed(path: str) -> dict:
    return {
        "path": path,
        "status": "failed",
        "wrote": False,
        "detail": "analysis crashed (retry with --retry-failed)",
        "features": [],
    }


def _run_pool(paths: list[Path], opts: Options, handle) -> None:
    """Analyze in spawned workers. A worker that dies takes only its own songs down."""
    threads = max(1, (os.cpu_count() or 2) // opts.workers)
    queue = iter(paths)
    while True:
        pool = cf.ProcessPoolExecutor(
            max_workers=opts.workers,
            mp_context=mp.get_context("spawn"),
            initializer=_init_worker,
            initargs=(opts, threads),
        )
        running: dict[cf.Future, str] = {}
        crashed = False

        def submit_next() -> bool:
            path = next(queue, None)
            if path is None:
                return False
            running[pool.submit(_worker_process, str(path))] = str(path)
            return True

        try:
            while len(running) < opts.workers * 2 and submit_next():
                pass
            while running:
                finished, _ = cf.wait(running, return_when=cf.FIRST_COMPLETED)
                for fut in finished:
                    path = running.pop(fut)
                    try:
                        res = fut.result()
                    except cf.BrokenExecutor:
                        crashed = True
                        res = _crashed(path)
                    except Exception as e:  # noqa: BLE001
                        res = {"path": path, "status": "failed", "wrote": False, "detail": str(e), "features": []}
                    handle(res)
                    if not crashed:
                        submit_next()
        except KeyboardInterrupt:
            print("stopping after the songs in progress…", flush=True)
            pool.shutdown(wait=True, cancel_futures=True)
            raise
        pool.shutdown(wait=True, cancel_futures=True)
        if not crashed:
            return
        print("a worker crashed; restarting and carrying on", flush=True)


def _plural(n: int, word: str) -> str:
    return f"{n:,} {word}{'' if n == 1 else 's'}"


def run_files(
    paths: list[Path],
    opts: Options,
    state: State,
    verbose: bool,
    isolate: bool = False,
    quiet_problems: bool = False,
) -> Totals:
    totals = Totals(planned=len(paths))
    if not paths:
        return totals
    started = time.monotonic()
    last_progress = started
    problems: set[str] = set()
    written = "would write" if opts.dry_run else "written"

    def handle(res: dict) -> None:
        nonlocal last_progress
        totals.done += 1
        rel = state_key(Path(res["path"]), opts.music_dir)
        if not opts.dry_run:  # a dry run must not mark songs done
            state.record(rel, res)
        problem = res.get("problem")
        if problem and not quiet_problems and problem not in problems:
            problems.add(problem)
            print(f"note: {problem}", flush=True)
        if res["status"] != "ok":
            totals.failed += 1
            print(f"FAIL {rel}: {res['detail']}", flush=True)
        else:
            if res.get("changed"):
                totals.wrote += 1
            else:
                totals.unchanged += 1
            if verbose or opts.dry_run:
                tag = "DRY " if opts.dry_run else ("OK  " if res["wrote"] else "SAME")
                print(f"{tag} {rel}: {res['detail']}", flush=True)
        now = time.monotonic()
        if totals.planned >= 20 and (now - last_progress >= 30 or totals.done == totals.planned):
            last_progress = now
            rate = totals.done / max(now - started, 1e-6)
            left = (totals.planned - totals.done) / rate if rate > 0 else 0
            print(
                f"[{totals.done:,}/{totals.planned:,}] {100 * totals.done // totals.planned}% · "
                f"{written} {totals.wrote:,} · unchanged {totals.unchanged:,} · failed {totals.failed:,} · "
                f"{rate * 60:.0f} songs/min · about {_fmt_duration(left)} left",
                flush=True,
            )

    try:
        if opts.workers <= 1 and not isolate:
            analyzer = Analyzer(opts.models_dir, opts.moods)
            for path in paths:
                handle(process_file(path, opts, analyzer))
        else:
            _run_pool(paths, opts, handle)
    except KeyboardInterrupt:
        totals.interrupted = True
    return totals


def _on_sigterm(_signum, _frame):
    raise KeyboardInterrupt


def _lock_free(f) -> bool:
    try:
        fcntl.flock(f, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except OSError:
        return False
    fcntl.flock(f, fcntl.LOCK_UN)
    return True


def stop_library_pass(lock_path: Path, wait_sec: float = 90.0) -> int:
    """--stop: ask a running --all to finish the songs in progress and exit."""
    try:
        with open(lock_path) as f:
            if _lock_free(f):
                print("no library pass is running")
                return 0
            owner = f.read().strip().split(maxsplit=1)  # "pid hostname" (hostnames can hold spaces)
    except FileNotFoundError:
        print("no library pass is running")
        return 0
    if not owner or not owner[0].isdigit():
        print(f"a library pass is running, but {lock_path} doesn't say which process", file=sys.stderr)
        return 1
    pid, host = int(owner[0]), (owner[1] if len(owner) > 1 else "")
    if host and host != socket.gethostname():
        print(f"the library pass is running in container {host}; run --stop there", file=sys.stderr)
        return 1
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        pass  # finished on its own just now
    print(f"stopping the library pass (pid {pid}) after the songs in progress…", flush=True)
    deadline = time.monotonic() + wait_sec
    while time.monotonic() < deadline:
        with open(lock_path) as f:
            if _lock_free(f):
                print("stopped · drome-audio-tag --all picks up where it left off")
                return 0
        time.sleep(0.25)
    print("still finishing the songs in progress; it will exit on its own", file=sys.stderr)
    return 1


def library_pass(args, opts: Options, state: State) -> int:
    """--all / --path / --since-epoch: pick files, analyze, report, rescan."""
    required = required_features(opts)
    since = args.since_epoch if args.since_epoch > 0 else None
    if args.path:
        candidates = [Path(p) for p in args.path]
    else:
        print(f"looking through {opts.music_dir} …", flush=True)
        candidates = list(iter_audio(opts.music_dir, sweep=not opts.dry_run))
    now = time.time()
    todo: list[Path] = []
    already = recent = 0
    for path in candidates:
        try:
            st = path.stat()
        except OSError:
            print(f"skip {path}: missing", flush=True)
            continue
        if since is not None and st.st_mtime < since - 2:
            continue
        if args.all and not args.force and st.st_mtime > now - RECENT_SKIP_SEC:
            recent += 1  # a download may still be writing it; its own step tags it
            continue
        if not args.force and state.is_done(state_key(path, opts.music_dir), st, required, args.retry_failed):
            already += 1
            continue
        todo.append(path)
    if args.limit > 0:
        todo = todo[: args.limit]
    opts.workers = max(1, min(opts.workers, len(todo)))

    limited = "bpm" not in required or (opts.moods and "mood" not in required)
    if args.all or args.path:
        tools = "tempo + mood" if "mood" in required else ("tempo" if "bpm" in required else "no tempo/mood")
        print(
            f"{_plural(len(candidates), 'song')} · {already:,} already done · {len(todo):,} to analyze"
            + (f" · {recent:,} just downloaded, left for later" if recent else "")
            + f" · {_plural(opts.workers, 'worker')} · {tools}",
            flush=True,
        )
        if "bpm" not in required:
            print("note: Essentia isn't installed here, so only loudness gets written", flush=True)
        elif limited:
            print(f"note: mood models missing from {opts.models_dir}; writing tempo + loudness", flush=True)

    t0 = time.monotonic()
    totals = run_files(
        todo,
        opts,
        state,
        verbose=args.verbose or args.since_epoch > 0,
        isolate=args.all,
        quiet_problems=limited and bool(args.all or args.path),
    )
    elapsed = time.monotonic() - t0
    word = "Stopped" if totals.interrupted else "Done"
    written = "would write" if opts.dry_run else "written"
    print(
        f"{word}: {totals.done:,} of {_plural(totals.planned, 'song')} in {_fmt_duration(elapsed)} · "
        f"{written} {totals.wrote:,} · unchanged {totals.unchanged:,} · failed {totals.failed:,}"
        + (" · rerun to continue" if totals.interrupted else ""),
        flush=True,
    )
    if args.all and not args.limit and not totals.interrupted and not opts.dry_run:
        state.set_meta("last_full_pass", time.strftime("%Y-%m-%d %H:%M"))

    # Downloads (--since-epoch) are rescanned by the server right after this.
    if totals.wrote and not opts.dry_run and since is None and not args.no_scan:
        outcome = trigger_navidrome_scan(full=opts.keep_mtime)
        if outcome == "ok":
            print("Asked Navidrome for a full scan so it re-reads the new tags.", flush=True)
        elif outcome == "no-credentials":
            print(
                "Navidrome needs a full scan to see these tags: start one from its Activity menu, "
                "or set DROME_NAVIDROME_SCAN_USER / _PASSWORD and this does it for you.",
                flush=True,
            )
        else:
            print(f"Couldn't start a Navidrome scan ({outcome}); run a full scan from Navidrome.", flush=True)
    if totals.interrupted:
        return 130
    return 0 if totals.failed == 0 else 1


def show_status(opts: Options, state: State) -> int:
    required = required_features(opts)
    total = done = failed = 0
    for path in iter_audio(opts.music_dir):
        try:
            st = path.stat()
        except OSError:
            continue
        total += 1
        key = state_key(path, opts.music_dir)
        if state.is_done(key, st, required, retry_failed=True):
            done += 1
        elif state.is_done(key, st, required, retry_failed=False):
            failed += 1
    left = total - done - failed
    pct = (100 * done // total) if total else 100
    print(f"{opts.music_dir}: {_plural(total, 'song')} · {done:,} tagged ({pct}%) · {left:,} to go · {failed:,} failed")
    if "mood" in required:
        print("tempo + mood + loudness: ready")
    elif "bpm" in required:
        print(f"tempo + loudness: ready · mood models missing from {opts.models_dir}" if opts.moods
              else "tempo + loudness: ready · moods turned off")
    else:
        print("loudness only: Essentia isn't installed here")
    last = state.get_meta("last_full_pass")
    if last:
        print(f"last full pass finished {last}")
    if left or failed:
        print("run `drome-audio-tag --all` to tag the rest" + (" (add --retry-failed to retry failures)" if failed else ""))
    return 0


def env_bool(name: str, default: bool) -> bool:
    value = os.environ.get(name, "").strip().lower()
    if value in ("1", "true", "yes", "on"):
        return True
    if value in ("0", "false", "no", "off"):
        return False
    return default


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description=__doc__.split("\n\n")[0],
        epilog="Example: drome-audio-tag --status, then drome-audio-tag --all",
    )
    what = ap.add_mutually_exclusive_group()
    what.add_argument("--all", action="store_true", help="every song under --music-dir that still needs tags")
    what.add_argument("--path", action="append", default=[], help="one audio file (repeatable)")
    what.add_argument("--since-epoch", type=float, default=0, help="files modified at/after this time (download hook)")
    what.add_argument("--status", action="store_true", help="how much of the library is done")
    what.add_argument("--stop", action="store_true", help="end a running --all after the songs in progress")
    ap.add_argument("--music-dir", default=os.environ.get("DROME_MUSIC_DIR", "/music"))
    ap.add_argument("--models-dir", default=os.environ.get("DROME_AUDIO_MODELS_DIR", DEFAULT_MODELS_DIR))
    ap.add_argument("--state", default="", help="progress database (default: next to DROME_DB_PATH)")
    ap.add_argument("--workers", type=int, default=0, help="songs analyzed in parallel (default: half the cores, max 4)")
    ap.add_argument("--limit", type=int, default=0, help="stop after this many songs (try it out first)")
    ap.add_argument("--force", action="store_true", help="redo finished songs and overwrite existing BPM / ReplayGain")
    ap.add_argument("--retry-failed", action="store_true", help="retry songs that failed before")
    ap.add_argument("--no-moods", action="store_true", help="skip the mood models (also DROME_AUDIO_MOODS=false)")
    ap.add_argument("--no-scan", action="store_true", help="don't ask Navidrome to rescan at the end")
    ap.add_argument("--dry-run", action="store_true", help="analyze and print; write nothing")
    ap.add_argument("-v", "--verbose", action="store_true", help="print every song")
    args = ap.parse_args(argv)

    if not (args.all or args.path or args.since_epoch > 0 or args.status or args.stop):
        ap.print_help()
        return 2
    state_path = Path(args.state) if args.state else default_state_path()
    if args.stop:
        return stop_library_pass(state_path.with_suffix(".lock"))
    music_dir = Path(args.music_dir)
    if not music_dir.is_dir():
        print(f"music dir missing: {music_dir}", file=sys.stderr)
        return 2

    cores = os.cpu_count() or 2
    workers = args.workers if args.workers > 0 else (max(1, min(4, cores // 2)) if args.all else 1)
    opts = Options(
        music_dir=music_dir,
        models_dir=Path(args.models_dir),
        moods=not args.no_moods and env_bool("DROME_AUDIO_MOODS", True),
        force=args.force,
        dry_run=args.dry_run,
        # New downloads keep their fresh mtime so the server's quick scan re-reads them.
        keep_mtime=args.since_epoch <= 0,
        workers=workers,
    )
    state = State(state_path)
    if args.status:
        return show_status(opts, state)

    lock = None
    if args.all:
        # "a+", not "w": opening must not wipe a running pass's pid.
        lock = open(state.path.with_suffix(".lock"), "a+")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            print("another library pass is already running (drome-audio-tag --stop ends it)", file=sys.stderr)
            return 3
        lock.truncate(0)
        lock.write(f"{os.getpid()} {socket.gethostname()}\n")  # for --stop
        lock.flush()
        with contextlib.suppress(OSError):
            os.nice(10)  # stay out of the way of streaming and downloads
    signal.signal(signal.SIGTERM, _on_sigterm)
    try:
        return library_pass(args, opts, state)
    finally:
        if lock is not None:
            lock.close()


if __name__ == "__main__":
    raise SystemExit(main())
