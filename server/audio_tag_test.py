#!/usr/bin/env python3
"""Tests for audio_tag.py (drome-audio-tag).

The pure decision tests need only the standard library. Tag round trips need
mutagen + ffmpeg, and the tempo test needs Essentia; those skip when missing.

  python3 server/audio_tag_test.py
"""
from __future__ import annotations

import contextlib
import io
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import audio_tag as at  # noqa: E402

HAVE_FFMPEG = shutil.which("ffmpeg") is not None
try:
    import mutagen  # noqa: F401

    HAVE_MUTAGEN = True
except ImportError:
    HAVE_MUTAGEN = False
HAVE_ESSENTIA = at.essentia_installed()
OLD = 1_704_067_200  # 2024-01-01, so library passes don't treat files as fresh downloads


def make_tone(path: Path, seconds: float = 2.0, amplitude: float = 0.1) -> bool:
    """Write a stereo 1 kHz tone in whatever format the suffix names."""
    expr = f"{amplitude}*sin(2*PI*1000*t)"
    codecs = {
        ".mp3": [["-c:a", "libmp3lame", "-b:a", "128k"]],
        ".flac": [["-c:a", "flac"]],
        ".m4a": [["-c:a", "aac", "-b:a", "128k"]],
        ".ogg": [["-c:a", "libvorbis"], ["-c:a", "vorbis", "-strict", "-2"]],
        ".opus": [["-c:a", "libopus", "-b:a", "96k"]],
        ".wav": [["-c:a", "pcm_s16le"]],
        ".aiff": [["-c:a", "pcm_s16be"]],
    }[path.suffix]
    for codec in codecs:
        cmd = [
            "ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi",
            "-i", f"aevalsrc={expr}|{expr}:s=48000:d={seconds}",
        ] + codec + [str(path)]
        if subprocess.run(cmd, capture_output=True).returncode == 0:
            return True
    return False


def set_padding(path: Path, padding: int) -> None:
    """Give the file a title tag and exactly this much spare tag room."""
    audio, kind = at._open_audio(path)
    if audio.tags is None:
        audio.add_tags()
    if kind == "id3":
        from mutagen.id3 import TIT2

        audio.tags.add(TIT2(encoding=3, text=["Tone"]))
    elif kind == "vorbis":
        audio.tags["TITLE"] = ["Tone"]
    else:
        audio.tags["\xa9nam"] = ["Tone"]
    audio.save(padding=lambda _info: padding)


class DecisionTest(unittest.TestCase):
    def test_mood_words_use_thresholds_most_confident_first(self):
        probs = {"relaxed": 0.96, "sad": 0.93, "acoustic": 0.95, "instrumental": 0.70, "happy": 0.07}
        self.assertEqual(at.mood_words(probs), ["relaxed", "acoustic", "sad"])
        # instrumental needs 0.75: a wrong one would push vocal songs out of Chill.
        self.assertEqual(at.mood_words({"instrumental": 0.76}), ["instrumental"])
        self.assertEqual(at.mood_words({}), [])

    def test_fold_bpm_halves_calm_ballads_only(self):
        ballad = {"relaxed": 0.96, "sad": 0.93, "danceable": 0.04}
        self.assertEqual(at.fold_bpm(150.1, ballad), (75.05, "halved"))
        punk = {"aggressive": 0.74, "relaxed": 0.24, "danceable": 0.24}
        self.assertEqual(at.fold_bpm(152.0, punk), (152.0, ""))
        # Calm but danceable keeps its tempo.
        self.assertEqual(at.fold_bpm(135.0, {"relaxed": 0.71, "danceable": 0.6}), (135.0, ""))
        self.assertEqual(at.fold_bpm(64.0, {"danceable": 0.9}), (128.0, "doubled"))
        self.assertEqual(at.fold_bpm(150.0, {}), (150.0, ""))

    def test_plan_gain_uses_replaygain2_reference(self):
        # The Knife "Ready To Lose": ffmpeg reads -11.4 LUFS; its shipped tag says -6.61 dB.
        plan = at.plan_tags({"lufs": -11.4, "peak_dbtp": 0.5}, at.Existing(), False, True, False)
        self.assertAlmostEqual(plan.gain_db, -6.6)
        self.assertAlmostEqual(plan.peak, 1.0593, places=4)
        self.assertEqual(at.format_gain(plan.gain_db), "-6.60 dB")
        self.assertEqual(at.format_gain(2.6), "2.60 dB")
        self.assertEqual(at.format_peak(plan.peak), "1.059254")

    def test_plan_skips_silence_and_unsteady_beats(self):
        result = {"lufs": -70.0, "bpm_raw": 110.8, "bpm_confidence": 0.57}
        plan = at.plan_tags(result, at.Existing(), True, True, False)
        self.assertIsNone(plan.gain_db)
        self.assertIsNone(plan.bpm)
        steady = at.plan_tags({"bpm_raw": 131.5, "bpm_confidence": 2.3}, at.Existing(), True, False, False)
        self.assertEqual(steady.bpm, 132)

    def test_plan_folds_bpm_with_moods(self):
        result = {"bpm_raw": 150.1, "bpm_confidence": 2.46, "probs": {"relaxed": 0.96, "sad": 0.93}}
        plan = at.plan_tags(result, at.Existing(), True, False, True)
        self.assertEqual((plan.bpm, plan.bpm_note), (75, "halved"))
        self.assertEqual(plan.moods, ["relaxed", "sad"])

    def test_r128_is_relative_to_minus_23(self):
        # Navidrome adds 5 dB back: -1894 / 256 + 5 = -2.398 dB.
        self.assertEqual(at.r128_gain(-2.4), -1894)
        self.assertEqual(at.r128_gain(500.0), 32767)

    def test_moods_merge_keeps_yours_replaces_ours(self):
        self.assertEqual(
            at.merge_moods(["Happy", "Dreamy", "sad"], ["relaxed"]),
            ["Dreamy", "relaxed"],
        )
        self.assertEqual(at.merge_moods(["Dreamy"], ["dreamy", "sad"]), ["Dreamy", "sad"])
        self.assertEqual(at.split_moods(["happy; party", "a/b,c", ""]), ["happy", "party", "a", "b", "c"])

    def test_has_changes(self):
        existing = at.Existing(bpm=75, moods=["sad", "relaxed"])
        self.assertFalse(at.has_changes(at.TagPlan(bpm=75, moods=["relaxed", "sad"]), existing))
        self.assertTrue(at.has_changes(at.TagPlan(bpm=76), existing))
        self.assertTrue(at.has_changes(at.TagPlan(moods=["sad"]), existing))
        self.assertTrue(at.has_changes(at.TagPlan(gain_db=-2.4), existing))
        self.assertFalse(at.has_changes(at.TagPlan(), existing))

    def test_parse_ebur128_summary(self):
        text = """
[Parsed_ebur128_0 @ 0x1] Summary:

  Integrated loudness:
    I:         -11.4 LUFS
    Threshold: -21.5 LUFS

  Loudness range:
    LRA:         6.2 LU
    Threshold: -31.4 LUFS
    LRA low:   -15.6 LUFS
    LRA high:   -9.4 LUFS

  True peak:
    Peak:        0.5 dBFS
"""
        self.assertEqual(at.parse_ebur128(text), {"lufs": -11.4, "peak_dbtp": 0.5})
        silent = text.replace("-11.4", "-70.0").replace("0.5 dBFS", "-inf dBFS")
        self.assertEqual(at.parse_ebur128(silent), {"lufs": -70.0})
        with self.assertRaises(at.AnalysisError):
            at.parse_ebur128("no summary here")

    def test_analysis_window_centres_long_tracks(self):
        self.assertEqual(at.analysis_window(200), (0.0, None))
        self.assertEqual(at.analysis_window(None), (0.0, None))
        self.assertEqual(at.analysis_window(600), (180.0, 240.0))


class StateTest(unittest.TestCase):
    def test_done_until_file_changes_or_needs_more(self):
        with tempfile.TemporaryDirectory() as tmp:
            song = Path(tmp) / "a.flac"
            song.write_bytes(b"x" * 10)
            state = at.State(Path(tmp) / "state.sqlite")
            st = song.stat()
            res = {"path": str(song), "status": "ok", "size": st.st_size, "mtime_ns": st.st_mtime_ns,
                   "features": ["gain", "bpm"], "detail": ""}
            state.record("a.flac", res)
            self.assertTrue(state.is_done("a.flac", st, {"gain", "bpm"}, False))
            # Mood models became available: redo it.
            self.assertFalse(state.is_done("a.flac", st, {"gain", "bpm", "mood"}, False))
            song.write_bytes(b"y" * 12)
            self.assertFalse(state.is_done("a.flac", song.stat(), {"gain"}, False))

    def test_failures_wait_for_retry(self):
        with tempfile.TemporaryDirectory() as tmp:
            song = Path(tmp) / "bad.mp3"
            song.write_bytes(b"junk")
            state = at.State(Path(tmp) / "state.sqlite")
            state.record("bad.mp3", {"path": str(song), "status": "failed", "detail": "nope"})
            self.assertTrue(state.is_done("bad.mp3", song.stat(), {"gain"}, retry_failed=False))
            self.assertFalse(state.is_done("bad.mp3", song.stat(), {"gain"}, retry_failed=True))


@unittest.skipUnless(HAVE_FFMPEG and HAVE_MUTAGEN, "needs ffmpeg + mutagen")
class TagRoundTripTest(unittest.TestCase):
    def test_every_format_reads_back_and_keeps_mtime(self):
        plan = at.TagPlan(bpm=75, gain_db=-2.4, peak=0.8035, moods=["relaxed", "acoustic"])
        with tempfile.TemporaryDirectory() as tmp:
            for suffix in (".mp3", ".flac", ".m4a", ".ogg", ".opus", ".wav", ".aiff"):
                with self.subTest(suffix=suffix):
                    path = Path(tmp) / f"tone{suffix}"
                    if not make_tone(path):
                        self.skipTest(f"ffmpeg can't encode {suffix} here")
                    os.utime(path, (OLD, OLD))
                    before = at.read_existing(path)
                    self.assertFalse(before.has_gain)
                    self.assertIsNone(before.bpm)
                    at.write_tags(path, plan, keep_mtime=True)
                    after = at.read_existing(path)
                    self.assertEqual(after.bpm, 75)
                    self.assertTrue(after.has_gain)
                    self.assertEqual(after.moods, ["relaxed", "acoustic"])
                    self.assertEqual(int(path.stat().st_mtime), OLD)

    def test_tight_files_are_swapped_whole_roomy_ones_edited_in_place(self):
        plan = at.TagPlan(bpm=75, gain_db=-2.4, peak=0.8035, moods=["relaxed", "acoustic"])
        with tempfile.TemporaryDirectory() as tmp:
            for suffix in (".mp3", ".flac", ".m4a", ".ogg", ".opus", ".wav", ".aiff"):
                with self.subTest(suffix=suffix):
                    folder = Path(tmp) / suffix[1:]
                    folder.mkdir()
                    tight, roomy = folder / f"tight{suffix}", folder / f"roomy{suffix}"
                    if not (make_tone(tight) and make_tone(roomy)):
                        self.skipTest(f"ffmpeg can't encode {suffix} here")
                    set_padding(tight, 0)
                    set_padding(roomy, 8192)
                    for path in (tight, roomy):
                        os.chmod(path, 0o640)
                        os.utime(path, (OLD, OLD))
                    t0, r0 = tight.stat(), roomy.stat()

                    at.write_tags(tight, plan, keep_mtime=True)
                    at.write_tags(roomy, plan, keep_mtime=True)

                    t1, r1 = tight.stat(), roomy.stat()
                    self.assertNotEqual(t1.st_ino, t0.st_ino, "no room: a new copy replaces it")
                    self.assertEqual((r1.st_ino, r1.st_size), (r0.st_ino, r0.st_size), "room: edited in place")
                    for path, st in ((tight, t1), (roomy, r1)):
                        self.assertEqual(stat.S_IMODE(st.st_mode), 0o640)
                        self.assertEqual(int(st.st_mtime), OLD)
                        after = at.read_existing(path)
                        self.assertEqual((after.bpm, after.has_gain, after.moods),
                                         (75, True, ["relaxed", "acoustic"]))
                    self.assertEqual(sorted(p.name for p in folder.iterdir()),
                                     sorted([tight.name, roomy.name]), "no temp files left")

    def test_a_failed_swap_leaves_the_song_untouched(self):
        with tempfile.TemporaryDirectory() as tmp:
            song = Path(tmp) / "a.flac"
            self.assertTrue(make_tone(song))
            set_padding(song, 0)
            original = song.read_bytes()
            real_replace = at.os.replace

            def boom(src, dst):
                raise OSError("disk went away")

            at.os.replace = boom
            try:
                with self.assertRaises(OSError):
                    at.write_tags(song, at.TagPlan(bpm=90, gain_db=-3.0, peak=0.5), keep_mtime=True)
            finally:
                at.os.replace = real_replace
            self.assertEqual(song.read_bytes(), original)
            self.assertEqual([p.name for p in Path(tmp).iterdir()], ["a.flac"])

    def test_library_pass_sweeps_copies_a_killed_write_left(self):
        with tempfile.TemporaryDirectory() as tmp:
            music = Path(tmp) / "music" / "Album"
            music.mkdir(parents=True)
            self.assertTrue(make_tone(music / "a.flac"))
            os.utime(music / "a.flac", (OLD, OLD))
            stale = music / ".a.flac.k3j2h1.drome-tag"
            fresh = music / ".a.flac.p9q8r7.drome-tag"  # another pass mid-write
            stale.write_bytes(b"half a song")
            fresh.write_bytes(b"half a song")
            os.utime(stale, (OLD, OLD))
            args = ["--music-dir", str(Path(tmp) / "music"), "--state", str(Path(tmp) / "s.sqlite"),
                    "--no-moods", "--no-scan", "--workers", "1", "--all"]
            with contextlib.redirect_stdout(io.StringIO()):
                at.main(args + ["--dry-run"])
            self.assertTrue(stale.exists(), "a dry run deletes nothing")
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(at.main(args), 0)
            self.assertFalse(stale.exists())
            self.assertTrue(fresh.exists())

    def test_stop_ends_a_running_pass_and_all_resumes(self):
        with tempfile.TemporaryDirectory() as tmp:
            music = Path(tmp) / "music"
            music.mkdir()
            master = Path(tmp) / "master.flac"
            self.assertTrue(make_tone(master, seconds=30))
            for i in range(60):
                shutil.copyfile(master, music / f"{i:02d}.flac")
                os.utime(music / f"{i:02d}.flac", (OLD, OLD))
            state = str(Path(tmp) / "s.sqlite")
            common = ["--music-dir", str(music), "--state", state, "--no-moods", "--no-scan"]
            child = subprocess.Popen(
                [sys.executable, at.__file__, "--all", "--workers", "2", "-v", *common],
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            try:
                for line in child.stdout:
                    if line.startswith("OK"):
                        break  # the first song is in
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    code = at.main(["--stop", "--state", state])
                self.assertEqual(code, 0, out.getvalue())
                self.assertIn("stopped", out.getvalue())
                rest = child.communicate(timeout=60)[0]
            finally:
                if child.poll() is None:
                    child.kill()
            self.assertEqual(child.returncode, 130, rest)

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                at.main(["--stop", "--state", state])
            self.assertIn("no library pass is running", out.getvalue())
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                at.main(["--status", *common])
            done = int(out.getvalue().split(" tagged")[0].rsplit("· ", 1)[1].replace(",", ""))
            self.assertTrue(0 < done < 60, out.getvalue())
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(at.main(["--all", "--workers", "2", *common]), 0)
            self.assertIn(f"{done} already done · {60 - done} to analyze", out.getvalue())
            self.assertEqual([p for p in music.iterdir() if p.name.startswith(".")], [])

    def test_hard_links_stay_linked(self):
        with tempfile.TemporaryDirectory() as tmp:
            song, twin = Path(tmp) / "a.flac", Path(tmp) / "b.flac"
            self.assertTrue(make_tone(song))
            set_padding(song, 0)
            os.link(song, twin)
            at.write_tags(song, at.TagPlan(bpm=90, gain_db=-3.0, peak=0.5), keep_mtime=True)
            self.assertTrue(os.path.samefile(song, twin))
            self.assertEqual(at.read_existing(twin).bpm, 90)

    def test_symlinked_songs_tag_the_real_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            real, link = Path(tmp) / "store" / "a.flac", Path(tmp) / "music" / "a.flac"
            real.parent.mkdir()
            link.parent.mkdir()
            self.assertTrue(make_tone(real))
            set_padding(real, 0)
            link.symlink_to(real)
            at.write_tags(link, at.TagPlan(bpm=90, gain_db=-3.0, peak=0.5), keep_mtime=True)
            self.assertTrue(link.is_symlink())
            self.assertEqual(at.read_existing(real).bpm, 90)
            self.assertEqual(sorted(p.name for p in real.parent.iterdir()), ["a.flac"])

    def test_foreign_moods_survive_and_stale_ones_go(self):
        with tempfile.TemporaryDirectory() as tmp:
            for suffix in (".mp3", ".flac", ".m4a"):
                with self.subTest(suffix=suffix):
                    path = Path(tmp) / f"tone{suffix}"
                    self.assertTrue(make_tone(path))
                    at.write_tags(path, at.TagPlan(moods=["Dreamy", "happy"]), keep_mtime=False)
                    existing = at.read_existing(path)
                    plan = at.plan_tags({"probs": {"sad": 0.9}}, existing, False, False, True)
                    at.write_tags(path, plan, keep_mtime=False)
                    self.assertEqual(at.read_existing(path).moods, ["Dreamy", "sad"])

    def test_id3v23_txxx_mood_and_bpm_are_read_and_folded_into_one_frame(self):
        from mutagen.id3 import ID3, TXXX

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "old.mp3"
            self.assertTrue(make_tone(path))
            tags = ID3()
            tags.add(TXXX(encoding=1, desc="MOOD", text=["Dreamy"]))  # how Mp3tag writes v2.3
            tags.add(TXXX(encoding=1, desc="BPM", text=["128"]))  # how ffmpeg copies BPM
            tags.save(path, v2_version=3)
            existing = at.read_existing(path)
            self.assertEqual((existing.bpm, existing.moods), (128, ["Dreamy"]))

            plan = at.plan_tags({"probs": {"sad": 0.9}}, existing, False, False, True)
            at.write_tags(path, plan, keep_mtime=False)
            tags = ID3(path)
            self.assertEqual([t for f in tags.getall("TMOO") for t in f.text], ["Dreamy", "sad"])
            self.assertEqual(at._txxx(tags, "mood"), [])
            self.assertEqual(at.read_existing(path).bpm, 128, "a tempo it already had is kept")

            at.write_tags(path, at.TagPlan(bpm=64), keep_mtime=False)
            tags = ID3(path)
            self.assertEqual((at._txxx(tags, "bpm"), tags["TBPM"].text), ([], ["64"]))

    def test_loudness_meter_matches_bs1770(self):
        # A -20 dBFS 1 kHz tone on both channels reads -20 LUFS → +2 dB of gain.
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "tone.flac"
            self.assertTrue(make_tone(path, seconds=5, amplitude=0.1))
            job = at.LoudnessJob(path)
            try:
                result = job.finish()
            finally:
                job.close()
            self.assertAlmostEqual(result["lufs"], -20.0, delta=0.3)
            plan = at.plan_tags(result, at.Existing(), False, True, False)
            self.assertAlmostEqual(plan.gain_db, 2.0, delta=0.3)

    def test_cli_library_pass_then_nothing_left(self):
        with tempfile.TemporaryDirectory() as tmp:
            music = Path(tmp) / "music" / "Artist" / "Album"
            music.mkdir(parents=True)
            for name in ("01 - One.flac", "02 - Two.mp3"):
                self.assertTrue(make_tone(music / name, seconds=3))
                os.utime(music / name, (OLD, OLD))
            (music / "._01 - One.flac").write_bytes(b"resource fork")  # macOS junk: ignored
            args = ["--music-dir", str(Path(tmp) / "music"), "--state", str(Path(tmp) / "s.sqlite"),
                    "--no-moods", "--no-scan", "--workers", "1"]
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = at.main(args + ["--all"])
            self.assertEqual(code, 0, out.getvalue())
            self.assertIn("2 songs · 0 already done · 2 to analyze", out.getvalue())
            self.assertIn("written 2", out.getvalue())
            self.assertTrue(at.read_existing(music / "01 - One.flac").has_gain)
            self.assertEqual(int((music / "01 - One.flac").stat().st_mtime), OLD)

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                at.main(args + ["--all"])
            self.assertIn("2 already done · 0 to analyze", out.getvalue())
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                at.main(args + ["--status"])
            self.assertIn("2 tagged (100%)", out.getvalue())

    def test_dry_run_writes_nothing_and_marks_nothing_done(self):
        with tempfile.TemporaryDirectory() as tmp:
            music = Path(tmp) / "music"
            music.mkdir()
            song = music / "a.flac"
            self.assertTrue(make_tone(song))
            os.utime(song, (OLD, OLD))
            args = ["--music-dir", str(music), "--state", str(Path(tmp) / "s.sqlite"),
                    "--no-moods", "--no-scan", "--workers", "1", "--all"]
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                at.main(args + ["--dry-run"])
            self.assertIn("would write 1", out.getvalue())
            self.assertFalse(at.read_existing(song).has_gain)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                at.main(args)
            self.assertIn("0 already done · 1 to analyze", out.getvalue())
            self.assertTrue(at.read_existing(song).has_gain)

    def test_download_hook_leaves_fresh_mtime(self):
        with tempfile.TemporaryDirectory() as tmp:
            music = Path(tmp) / "music"
            music.mkdir()
            old, new = music / "old.flac", music / "new.flac"
            self.assertTrue(make_tone(old) and make_tone(new))
            os.utime(old, (OLD, OLD))
            os.utime(new, (OLD + 1000, OLD + 1000))
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = at.main(["--music-dir", str(music), "--state", str(Path(tmp) / "s.sqlite"),
                                "--no-moods", "--since-epoch", str(OLD + 500)])
            self.assertEqual(code, 0, out.getvalue())
            self.assertFalse(at.read_existing(old).has_gain)  # older than the download
            self.assertTrue(at.read_existing(new).has_gain)
            # Navidrome's quick scan only re-reads files whose mtime moved.
            self.assertGreater(new.stat().st_mtime, OLD + 1000)


@unittest.skipUnless(HAVE_ESSENTIA and HAVE_FFMPEG, "needs Essentia + ffmpeg")
class TempoTest(unittest.TestCase):
    def test_tempo_on_a_steady_beat(self):
        import numpy as np

        rate, bpm, seconds = 44100, 120, 30
        audio = np.zeros(rate * seconds, dtype=np.float32)
        hit = (np.exp(-np.arange(2000) / 200.0) * np.sin(np.arange(2000) * 2 * np.pi * 60 / rate)).astype(np.float32)
        for i in range(int(seconds * bpm / 60)):
            start = int(i * rate * 60 / bpm)
            audio[start:start + hit.size] += hit[: audio.size - start]
        analyzer = at.Analyzer(Path(tempfile.gettempdir()), moods=False)
        found, confidence = analyzer.tempo(audio)
        self.assertAlmostEqual(found, 120, delta=2)
        self.assertGreater(confidence, at.MIN_BPM_CONFIDENCE)


if __name__ == "__main__":
    unittest.main(verbosity=2)
