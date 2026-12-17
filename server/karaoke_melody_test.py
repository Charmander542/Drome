#!/usr/bin/env python3
"""Tests for scripts/karaoke_melody.py (Karaoke scoring's sung melody) and the
parts of scripts/separate_vocals.py that make melody.json and voice.m4a.

The voicing / octave / note / key logic is plain Python and always runs.
Pitch tracking needs numpy (SwiftF0 tests also need swift-f0), and the
separator round trips need numpy + ffmpeg; those skip when missing.

  python3 server/karaoke_melody_test.py
"""
from __future__ import annotations

import contextlib
import io
import json
import math
import os
import shutil
import sys
import tempfile
import unittest
import wave
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent / "scripts"))
import karaoke_melody as km  # noqa: E402
import separate_vocals as sv  # noqa: E402

try:
    import numpy as np

    HAVE_NUMPY = True
except ImportError:
    HAVE_NUMPY = False
HAVE_FFMPEG = shutil.which("ffmpeg") is not None
try:
    import swift_f0  # noqa: F401

    HAVE_SWIFTF0 = HAVE_NUMPY
except ImportError:
    HAVE_SWIFTF0 = False

# A short tune: (startS, endS, midiCents). The first two touch.
TUNE = [(0.30, 0.90, 6000), (0.90, 1.50, 6200), (1.80, 2.60, 6400)]
TUNE_SECONDS = 3.0


def sung(rate: int, tune=TUNE, seconds: float = TUNE_SECONDS, amplitude: float = 0.3):
    """A voice-like harmonic tone singing `tune` (numpy array)."""
    n = int(seconds * rate)
    cents = np.zeros(n)
    env = np.zeros(n)
    fade = int(0.01 * rate)
    for start, end, c in tune:
        a, b = int(start * rate), int(end * rate)
        cents[a:b] = c
        ramp = np.ones(b - a)
        ramp[:fade] = np.linspace(0, 1, fade)
        ramp[-fade:] = np.minimum(ramp[-fade:], np.linspace(1, 0, fade))
        env[a:b] = np.maximum(env[a:b], ramp)
    hz = np.where(cents > 0, 440.0 * 2 ** ((cents - 6900.0) / 1200.0), 0.0)
    phase = 2 * np.pi * np.cumsum(hz) / rate
    tone = sum(np.sin(h * phase) / h for h in range(1, 7))
    return amplitude * env * tone / 1.5


def write_wav(path: Path, samples, rate: int) -> None:
    data = (np.clip(samples, -1, 1) * 32767).astype("<i2").tobytes()
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(data)


def assert_tune(test: unittest.TestCase, melody: dict, shift_ms: int = 0) -> None:
    """melody's notes are TUNE's: right pitch (±30 cents), start ±60 ms."""
    notes = melody["notes"]
    test.assertEqual(len(notes), len(TUNE), notes)
    for (start, _, cents), (a, b, c) in zip(TUNE, notes):
        test.assertLess(abs(c - cents), 30, notes)
        test.assertLess(abs(a - (start * 1000 + shift_ms)), 60, notes)
        test.assertGreaterEqual(b - a, 80)


class FramesTest(unittest.TestCase):
    def test_frame_count_rounds_up(self):
        for ms, want in ((0, 0), (1, 1), (20, 1), (21, 2), (195257, 9763)):
            self.assertEqual(km.frame_count(ms), want, ms)

    def test_midi_cents(self):
        self.assertAlmostEqual(km.hz_to_cents(440.0), 6900.0)
        self.assertAlmostEqual(km.hz_to_cents(261.6255653), 6000.0, places=3)
        self.assertAlmostEqual(km.hz_to_cents(880.0), 8100.0)

    def test_levels_are_dbfs_plus_100_clamped(self):
        self.assertEqual(km.level_values([-120.0, -100.4, -60.2, -3.0, 0.0, 6.0]), [0, 0, 40, 97, 100, 100])

    def test_activity_bridges_breaths_and_drops_clicks(self):
        db = [-80.0] * 20 + [-20.0] * 30 + [-80.0] * 8 + [-20.0] * 30 + [-80.0] * 15 + [-20.0] * 3 + [-80.0] * 20
        mask = km.activity_mask(db)
        self.assertEqual([i for i, on in enumerate(mask) if on], list(range(20, 88)))

    def test_activity_threshold_follows_the_song_but_has_a_floor(self):
        # Loud frames at -20: anything 20 dB under them is off.
        self.assertEqual(km.activity_mask([-20.0] * 20 + [-39.0] * 20 + [-41.0] * 20),
                         [True] * 40 + [False] * 20)
        # A quiet stem (-40) still keeps bleed under -55 out.
        self.assertEqual(km.activity_mask([-40.0] * 20 + [-54.0] * 20 + [-56.0] * 20),
                         [True] * 40 + [False] * 20)
        self.assertEqual(km.activity_mask([-90.0] * 10), [False] * 10)

    def test_resample_tracker_frames_onto_the_20ms_grid(self):
        times = [0.0, 0.016, 0.032, 0.048, 0.064]
        cents = [6000.0, 6060.0, 0.0, 6200.0, 6210.0]
        conf = [1.0, 0.6, 0.2, 0.8, 0.9]
        out_c, out_conf = km.resample_to_grid(times, cents, conf, 5)
        # 10 ms: between two close voiced frames → interpolated.
        self.assertAlmostEqual(out_c[0], 6037.5)
        self.assertAlmostEqual(out_conf[0], 0.75)
        # 30 ms: nearer the unvoiced frame → unvoiced.
        self.assertEqual(out_c[1], 0.0)
        self.assertAlmostEqual(out_conf[1], 0.25)
        self.assertAlmostEqual(out_c[2], 6201.25)
        # 70 ms: just past the last frame → that frame; 90 ms: nothing.
        self.assertEqual((out_c[3], out_conf[3]), (6210.0, 0.9))
        self.assertEqual((out_c[4], out_conf[4]), (0.0, 0.0))
        self.assertEqual(km.resample_to_grid([], [], [], 3), ([0.0] * 3, [0.0] * 3))

    def test_resample_doesnt_blend_across_a_jump(self):
        out_c, _ = km.resample_to_grid([0.0, 0.016, 0.032], [6000.0, 7200.0, 7200.0], [1.0] * 3, 2)
        self.assertEqual(out_c[0], 7200.0)  # 10 ms is nearer 16 ms: no 6750 in between


class ContourTest(unittest.TestCase):
    def test_drop_islands(self):
        cents = [0, 6000, 6000, 0, 6000, 6000, 6000, 0, 6000]
        self.assertEqual(km.drop_islands([float(c) for c in cents]),
                         [0.0, 0.0, 0.0, 0.0, 6000.0, 6000.0, 6000.0, 0.0, 0.0])

    def test_median_smooth_stays_inside_runs(self):
        cents = [6000.0, 6000.0, 7200.0, 6000.0, 6000.0, 0.0, 6100.0, 6100.0, 6100.0]
        self.assertEqual(km.median_smooth(cents), [6000.0] * 5 + [0.0] + [6100.0] * 3)

    def test_octave_blips_fold_back(self):
        cents = [6000.0] * 40 + [7200.0] * 8 + [6000.0] * 40
        self.assertEqual(km.fix_octaves(cents), [6000.0] * 88)
        down = [6400.0] * 30 + [5210.0] * 5 + [6400.0] * 30
        self.assertEqual(km.fix_octaves(down)[30:35], [6410.0] * 5)

    def test_a_long_passage_up_an_octave_is_the_singer(self):
        cents = [6000.0] * 40 + [7200.0] * 30 + [6000.0] * 40
        self.assertEqual(km.fix_octaves(cents), cents)

    def test_wide_vibrato_is_one_note(self):
        for rate in (4.5, 5.5, 6.5):
            cents = [6000.0 + 100.0 * math.sin(2 * math.pi * rate * k * 0.02) for k in range(60)]
            notes = km.segment_notes(cents)
            self.assertEqual(len(notes), 1, (rate, notes))
            self.assertEqual(notes[0][:2], [0, 60])
            self.assertLess(abs(notes[0][2] - 6000.0), 20)

    def test_vibrato_then_a_semitone_up(self):
        cents = [6000.0 + 60.0 * math.sin(2 * math.pi * 5.5 * k * 0.02) for k in range(40)] + [6100.0] * 30
        notes = km.segment_notes(cents)
        self.assertEqual(len(notes), 2, notes)
        self.assertLessEqual(abs(notes[1][0] - 40), 2)
        self.assertEqual(notes[1][2], 6100.0)

    def test_a_step_splits_where_the_pitch_moves(self):
        notes = km.segment_notes([6000.0] * 30 + [6200.0] * 30)
        self.assertEqual(notes, [[0, 30, 6000.0], [30, 60, 6200.0]])

    def test_a_scoop_belongs_to_its_note(self):
        cents = [0.0] * 5 + [5800.0, 5900.0, 5950.0] + [6000.0] * 40 + [0.0] * 5
        self.assertEqual(km.segment_notes(cents), [[5, 48, 6000.0]])

    def test_short_dropouts_rejoin_longer_gaps_dont(self):
        self.assertEqual(km.segment_notes([6000.0] * 20 + [0.0] * 2 + [6000.0] * 20), [[0, 42, 6000.0]])
        self.assertEqual(km.segment_notes([6000.0] * 20 + [0.0] * 3 + [6000.0] * 20),
                         [[0, 20, 6000.0], [23, 43, 6000.0]])

    def test_notes_keep_their_pitch_and_skip_crumbs(self):
        self.assertEqual(km.segment_notes([6037.0] * 30), [[0, 30, 6037.0]])
        self.assertEqual(km.segment_notes([0.0] * 5 + [6500.0] * 3 + [0.0] * 5), [])

    def test_notes_are_ordered_and_never_overlap(self):
        cents = []
        for i in range(12):
            cents += [6000.0 + 100.0 * (i % 5)] * (5 + i % 4) + [0.0] * (i % 3)
        notes = km.segment_notes(cents)
        self.assertTrue(notes)
        for (a, b, _), (c, _, _) in zip(notes, notes[1:]):
            self.assertLessEqual(b, c)
        for a, b, _ in notes:
            self.assertGreaterEqual(b - a, km.MIN_NOTE_FRAMES)


def scale_notes(tonic: int, degrees, weights, offset: float = 0.0, repeat: int = 2):
    notes, k = [], 0
    for _ in range(repeat):
        for d, w in zip(degrees, weights):
            frames = int(w * 20)
            notes.append([k, k + frames, 6000.0 + 100.0 * ((tonic + d) % 12) + offset])
            k += frames + 2
    return notes


MAJOR = ((0, 2, 4, 5, 7, 9, 11), (6.35, 3.48, 4.38, 4.09, 5.19, 3.66, 2.88))
MINOR = ((0, 2, 3, 5, 7, 8, 10), (6.33, 3.52, 5.38, 3.53, 4.75, 3.98, 3.34))


class KeyTest(unittest.TestCase):
    def test_major_and_minor(self):
        key = km.estimate_key(scale_notes(0, *MAJOR))
        self.assertEqual((key["tonic"], key["mode"]), (0, "major"))
        self.assertGreater(key["confidence"], 0.5)
        key = km.estimate_key(scale_notes(9, *MINOR))
        self.assertEqual((key["tonic"], key["mode"]), (9, "minor"))
        key = km.estimate_key(scale_notes(7, *MAJOR))
        self.assertEqual((key["tonic"], key["mode"]), (7, "major"))

    def test_a_singer_off_a440_still_gets_the_key(self):
        notes = scale_notes(2, *MAJOR, offset=42.0)
        frames = [c for a, b, c in notes for _ in range(a, b)]
        self.assertAlmostEqual(km.tuning_offset(frames), 42.0, places=6)
        key = km.estimate_key(notes, km.tuning_offset(frames))
        self.assertEqual((key["tonic"], key["mode"]), (2, "major"))
        self.assertAlmostEqual(km.tuning_offset([5970.0, 6070.0]), -30.0, places=6)
        self.assertEqual(km.tuning_offset([0.0, 0.0]), 0.0)

    def test_too_little_singing_has_no_key(self):
        self.assertIsNone(km.estimate_key(scale_notes(0, *MAJOR, repeat=1)[:7]))
        self.assertIsNone(km.estimate_key([[0, 10, 6000.0]] * 20))  # 4 s in all


class BuildTest(unittest.TestCase):
    def tracker_frames(self, seconds=2.0, hop=0.016):
        times, hz, conf = [], [], []
        t = 0.0
        while t <= seconds:
            f = 0.0
            if 0.4 <= t < 1.6:
                f = 261.6255653  # C4
                if 1.0 <= t < 1.1:
                    f *= 2  # tracker jumps an octave for 100 ms
            elif 1.8 <= t < 1.9:
                f = 300.0  # confident, but the stem is silent there
            times.append(t)
            hz.append(f)
            conf.append(0.9 if f else 0.1)
            t += hop
        return times, hz, conf

    def test_document_shape_and_values(self):
        times, hz, conf = self.tracker_frames()
        db = [-20.0 if 20 <= k < 80 else -90.0 for k in range(100)]
        doc = km.build_melody(db, times, hz, conf, 0.5, "fake", 2010)
        self.assertEqual((doc["version"], doc["hopMs"], doc["durationMs"], doc["tracker"]), (1, 20, 2010, "fake"))
        self.assertEqual(len(doc["pitch"]), 101)
        self.assertEqual(len(doc["level"]), 101)
        self.assertEqual(doc["level"][50], 80)
        self.assertEqual(doc["level"][5], 10)
        self.assertEqual(doc["level"][100], 0)  # padded past the stem
        voiced = [k for k, c in enumerate(doc["pitch"]) if c]
        self.assertLessEqual(abs(voiced[0] - 20), 1)
        self.assertLessEqual(abs(voiced[-1] - 79), 1)
        self.assertTrue(all(abs(doc["pitch"][k] - 6000) <= 1 for k in voiced), doc["pitch"])  # blip folded back
        self.assertEqual(doc["pitch"][92], 0)  # silent stem: not singing
        self.assertEqual(len(doc["notes"]), 1)
        a, b, c = doc["notes"][0]
        self.assertLessEqual(abs(a - 400), 20)
        self.assertLessEqual(abs(b - 1600), 20)
        self.assertEqual(c, 6000)
        self.assertIsNone(doc["key"])
        for value in doc["pitch"] + doc["level"] + [x for n in doc["notes"] for x in n]:
            self.assertIsInstance(value, int)
        json.dumps(doc)

    def test_nothing_sung(self):
        doc = km.build_melody([-90.0] * 50, [0.0, 0.5, 1.0], [0.0] * 3, [0.0] * 3, 0.5, "fake", 1000)
        self.assertEqual(doc["pitch"], [0] * 50)
        self.assertEqual(doc["notes"], [])
        self.assertIsNone(doc["key"])
        doc = km.build_melody([], [], [], [], 0.5, "fake", 0)
        self.assertEqual((doc["pitch"], doc["level"]), ([], []))

    def test_write_json_replaces_whole(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "x.melody.json"
            out.write_text("old")
            km.write_json({"version": 1, "pitch": [0]}, out)
            self.assertEqual(json.loads(out.read_text()), {"version": 1, "pitch": [0]})
            self.assertEqual(os.listdir(tmp), ["x.melody.json"])


class TrackerChoiceTest(unittest.TestCase):
    def fakes(self, log):
        def missing(_):
            log.append("swiftf0")
            raise ImportError("no swift_f0")

        def broken(_):
            log.append("crepe")
            raise RuntimeError("bad weights")

        def works(_):
            log.append("yin")
            return [0.0], [220.0], [0.9], 0.8, "yin"
        return {"swiftf0": missing, "crepe": broken, "yin": works}

    def test_falls_through_to_the_next_tracker(self):
        log = []
        with mock.patch.dict(km.TRACKERS, self.fakes(log)):
            self.assertEqual(km.track([0.0], "auto")[-1], "yin")
            self.assertEqual(log, ["swiftf0", "crepe", "yin"])
            log.clear()
            km.track([0.0], "YIN")
            self.assertEqual(log, ["yin"])
            log.clear()
            km.track([0.0], "nonsense")
            self.assertEqual(log, ["swiftf0", "crepe", "yin"])

    def test_says_why_when_none_work(self):
        fakes = self.fakes([])
        fakes["yin"] = fakes["crepe"]
        with mock.patch.dict(km.TRACKERS, fakes):
            with self.assertRaises(RuntimeError) as ctx:
                km.track([0.0])
        self.assertIn("swiftf0: not installed", str(ctx.exception))
        self.assertIn("crepe: bad weights", str(ctx.exception))
        self.assertNotIsInstance(ctx.exception, km.NoTrackerError)

    def test_none_installed_is_its_own_error(self):
        missing = self.fakes([])["swiftf0"]
        with mock.patch.dict(km.TRACKERS, {"swiftf0": missing, "crepe": missing, "yin": missing}):
            with self.assertRaises(km.NoTrackerError) as ctx:
                km.track([0.0])
        self.assertIsInstance(ctx.exception, ImportError)
        self.assertIn("no pitch tracker installed", str(ctx.exception))

    def test_cli_usage(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(km.main(["karaoke_melody.py"]), 2)
            self.assertEqual(km.main(["karaoke_melody.py", "in.wav", "out.json", "--tracker"]), 2)
            self.assertEqual(km.main(["karaoke_melody.py", "a", "b", "c"]), 2)


class SeparatorPlumbingTest(unittest.TestCase):
    def test_extras_subtracts_the_instrumental_from_the_loudest_mix(self):
        with tempfile.TemporaryDirectory() as tmp:
            prefix = os.path.join(tmp, "abc")
            for level in (0, 20, 45):
                Path(f"{prefix}.v{level}.m4a").write_bytes(b"x")
            with mock.patch.dict(os.environ, {"DROME_SINGALONG_LEVELS": "0,20,45,60"}):
                args = sv.vocals_args(prefix, Path(f"{prefix}.v100.m4a"))
        self.assertEqual(args[:4], ["-i", f"{prefix}.v0.m4a", "-i", f"{prefix}.v45.m4a"])
        self.assertTrue(args[-1].endswith("volume=2.222222"), args)

    def test_warn_is_one_short_line(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            sv.warn("melody skipped:\n  no pitch tracker worked " + "x" * 500)
        line = out.getvalue()
        self.assertTrue(line.startswith("WARN melody skipped: no pitch tracker worked x"))
        self.assertEqual(line.count("\n"), 1)
        self.assertLessEqual(len(line), 306)

    def write_melody_with(self, trackers):
        """write_melody's stdout and the files it left, with these trackers
        (and no numpy needed for the loudness)."""
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.dict(km.TRACKERS, trackers), \
                mock.patch.object(km, "frame_db", lambda samples, n: [-100.0] * n):
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                sv.write_melody([0.0] * 3200, Path(tmp) / "x.melody.json")
            return out.getvalue(), os.listdir(tmp)

    def test_a_failed_melody_never_fails_the_run(self):
        def broken(_):
            raise RuntimeError("tracker exploded")

        out, left = self.write_melody_with({"swiftf0": broken, "crepe": broken, "yin": broken})
        self.assertTrue(out.startswith("WARN melody skipped: no pitch tracker worked"), out)
        self.assertEqual(left, [])

    def test_no_pitch_tracker_says_unavailable(self):
        # The companion reads "melody unavailable:" as "this server can't
        # trace melodies" and tells the app instead of making it wait.
        def missing(_):
            raise ImportError("No module named 'numpy'")

        out, left = self.write_melody_with({"swiftf0": missing, "crepe": missing, "yin": missing})
        self.assertTrue(out.startswith("WARN melody unavailable: no pitch tracker installed"), out)
        self.assertEqual(left, [])
        # karaoke_melody.py itself missing next to the separator.
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(sys.modules, {"karaoke_melody": None}):
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                sv.write_melody([0.0] * 3200, Path(tmp) / "x.melody.json")
        self.assertTrue(buf.getvalue().startswith("WARN melody unavailable: "), buf.getvalue())


@unittest.skipUnless(HAVE_NUMPY, "needs numpy")
class TrackingTest(unittest.TestCase):
    def test_frame_db(self):
        t = np.arange(16000) / 16000
        db = km.frame_db(np.sin(2 * np.pi * 440 * t), 51)
        self.assertAlmostEqual(db[10], -3.01, places=1)
        self.assertLess(db[50], -100)  # padding

    def test_yin_finds_a_steady_tone(self):
        rate = km.RATE
        samples = sung(rate, [(0.0, 1.0, 5700)], seconds=1.5).astype(np.float32)
        times, hz, conf, threshold, label = km.track_yin(samples)
        self.assertEqual(label, "yin")
        self.assertEqual(len(times), km.frame_count(1500))
        self.assertAlmostEqual(times[0], 0.01)
        middle = [km.hz_to_cents(f) for f, c, t in zip(hz, conf, times) if 0.1 < t < 0.9]
        self.assertTrue(all(abs(c - 5700) < 20 for c in middle), middle[:5])
        self.assertTrue(all(c >= threshold for c, t in zip(conf, times) if 0.1 < t < 0.9))
        self.assertTrue(all(c < threshold for c, t in zip(conf, times) if t > 1.1))

    def test_yin_melody(self):
        melody = km.melody_from_samples(sung(km.RATE).astype(np.float32), "yin")
        self.assertEqual(melody["tracker"], "yin")
        self.assertEqual(melody["durationMs"], 3000)
        self.assertEqual(len(melody["pitch"]), 150)
        assert_tune(self, melody)

    def test_auto_without_swiftf0_or_crepe_uses_yin(self):
        def missing(_):
            raise ImportError("not here")

        with mock.patch.dict(km.TRACKERS, {"swiftf0": missing, "crepe": missing}):
            melody = km.melody_from_samples(sung(km.RATE).astype(np.float32))
        self.assertEqual(melody["tracker"], "yin")

    @unittest.skipUnless(HAVE_SWIFTF0, "needs swift-f0")
    def test_swiftf0_melody(self):
        melody = km.melody_from_samples(sung(km.RATE).astype(np.float32), "swiftf0")
        self.assertEqual(melody["tracker"], "swiftf0")
        assert_tune(self, melody)


@unittest.skipUnless(HAVE_NUMPY and HAVE_FFMPEG, "needs numpy + ffmpeg")
class RoundTripTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)

    def test_cli_writes_the_document(self):
        wav = self.tmp / "vocals.wav"
        write_wav(wav, sung(44100), 44100)
        out = self.tmp / "song.melody.json"
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(km.main(["karaoke_melody.py", str(wav), str(out), "--tracker", "yin"]), 0)
        melody = json.loads(out.read_text())
        self.assertEqual(len(melody["pitch"]), km.frame_count(melody["durationMs"]))
        self.assertLessEqual(abs(melody["durationMs"] - 3000), 1)
        assert_tune(self, melody)

    def make_song(self, delay: int = 0):
        """Instrumental + vocals stems (mixes run `delay` samples late, like
        songs Demucs made from its own MP3 decode) and the original."""
        rate = 44100
        n = int(TUNE_SECONDS * rate)
        t = np.arange(n) / rate
        rng = np.random.default_rng(7)
        inst = 0.15 * np.sin(2 * np.pi * 110 * t) + 0.1 * np.sin(2 * np.pi * 164.8 * t) + 0.02 * rng.normal(size=n)
        voc = sung(rate)
        stems = self.tmp / "stems"
        stems.mkdir()
        pad = np.zeros(delay)
        write_wav(stems / "no_vocals.wav", np.concatenate([pad, inst]), rate)
        write_wav(stems / "vocals.wav", np.concatenate([pad, voc]), rate)
        write_wav(self.tmp / "original.wav", inst + voc, rate)
        cache = self.tmp / "cache"
        (cache / "tmp").mkdir(parents=True)
        for level in (0, 45):
            sv.encode(stems / "no_vocals.wav", cache / f"abc.v{level}.m4a", level)
        sv.encode_original(self.tmp / "original.wav", cache / "abc.v100.m4a")
        return cache

    def run_extras(self, cache: Path, levels: str) -> str:
        env = {"DROME_SINGALONG_MIX_PREFIX": str(cache / "abc"), "DROME_SINGALONG_LEVELS": levels,
               "DROME_KARAOKE_TRACKER": "yin"}
        out = io.StringIO()
        with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(out), \
                contextlib.redirect_stderr(io.StringIO()):
            code = sv.extras(cache / "abc.v100.m4a", str(cache / "tmp" / "abc.part"))
        self.assertEqual(code, 0, out.getvalue())
        self.assertNotIn("WARN", out.getvalue())
        return out.getvalue()

    def duration(self, path: Path) -> float:
        return len(sv.decode_mono(["-i", str(path)], 44100)) / 44100

    def test_extras_from_the_loudest_mix(self):
        cache = self.make_song()
        self.run_extras(cache, "0,45")
        part = cache / "tmp" / "abc.part"
        self.assertFalse(Path(f"{part}.v100.m4a").exists())  # the cached original stands
        self.assertGreater(Path(f"{part}.voice.m4a").stat().st_size, 1024)
        self.assertAlmostEqual(self.duration(Path(f"{part}.voice.m4a")), self.duration(cache / "abc.v0.m4a"), places=3)
        segments = json.loads(Path(f"{part}.vocals.json").read_text())["segments"]
        self.assertEqual(len(segments), 2, segments)  # the touching notes are one phrase
        assert_tune(self, json.loads(Path(f"{part}.melody.json").read_text()))

    def test_extras_lines_the_original_up_with_older_mixes(self):
        cache = self.make_song(delay=1105)
        lag = sv.lag_behind(cache / "abc.v100.m4a", cache / "abc.v0.m4a")
        self.assertLessEqual(abs(lag - 1105), 2)
        self.run_extras(cache, "0")
        part = cache / "tmp" / "abc.part"
        self.assertAlmostEqual(self.duration(Path(f"{part}.voice.m4a")), self.duration(cache / "abc.v0.m4a"), places=3)
        melody = json.loads(Path(f"{part}.melody.json").read_text())
        assert_tune(self, melody, shift_ms=25)

    def test_extras_on_a_song_made_by_this_version_needs_no_shift(self):
        cache = self.make_song()
        self.assertLessEqual(abs(sv.lag_behind(cache / "abc.v100.m4a", cache / "abc.v0.m4a")), 1)
        self.run_extras(cache, "0")
        assert_tune(self, json.loads((cache / "tmp" / "abc.part.melody.json").read_text()))


if __name__ == "__main__":
    unittest.main(verbosity=2)
