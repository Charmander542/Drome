#!/usr/bin/env python3
"""Unit tests for meditation_tag.plan_pack (titles only; no audio files needed)."""
from __future__ import annotations

import importlib.util
import sys
import types
import unittest
from pathlib import Path


def stub_mutagen():
    """Stand-in for mutagen when it isn't installed (the tests fake the tags)."""
    try:
        import mutagen  # noqa: F401
        return
    except ImportError:
        pass
    mutagen = types.ModuleType("mutagen")
    mutagen.File = lambda *args, **kwargs: None
    easyid3 = types.ModuleType("mutagen.easyid3")
    easyid3.EasyID3 = type("EasyID3", (), {"RegisterTXXXKey": staticmethod(lambda *a, **k: None)})
    easymp4 = types.ModuleType("mutagen.easymp4")
    easymp4.EasyMP4 = type("EasyMP4", (), {"RegisterFreeformKey": staticmethod(lambda *a, **k: None)})
    sys.modules.update({"mutagen": mutagen, "mutagen.easyid3": easyid3, "mutagen.easymp4": easymp4})


def load_tagger():
    stub_mutagen()
    path = Path(__file__).resolve().parent / "meditation_tag.py"
    spec = importlib.util.spec_from_file_location("drome_meditation_tag", path)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


class FakeAudio:
    def __init__(self, length):
        self.tags = {}
        self.info = types.SimpleNamespace(length=length)


class MeditationTagTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.t = load_tagger()

    def titles(self, pack, files):
        """files: {file name: seconds} → planned titles in album order."""
        self.t.read_tags = lambda path: (FakeAudio(files[Path(path).name]), None)
        errors = []
        planned = self.t.plan_pack("/m/SLEEP/" + pack, list(files), "SLEEP", errors)
        self.assertEqual(errors, [])
        return [e["want"]["title"] for e in planned]

    def test_ambience_only_sound_is_lengths_not_layers(self):
        titles = self.titles("Orange Noise", {
            "Orange Noise-untitled-60min-SC-830-AMBIENCE-501.mp3": 3600,
            "Orange Noise-untitled-480min-SC-830-AMBIENCE-502.mp3": 28800,
        })
        self.assertEqual(titles, ["Orange Noise · 1 hr", "Orange Noise · 8 hr"])

    def test_voice_and_ambience_still_layer(self):
        titles = self.titles("Temple Rain", {
            "Temple Rain-untitled-20min-SC-830-VOICE-111.mp3": 1210,
            "Temple Rain-untitled-20min-SC-830-AMBIENCE-112.mp3": 1215,
        })
        self.assertEqual(titles, ["Temple Rain (Voice)", "Temple Rain (Ambience)"])

    def test_plain_exports_in_two_lengths(self):
        titles = self.titles("Calm", {
            "Calm-untitled-10min-201.mp3": 600,
            "Calm-untitled-20min-202.mp3": 1200,
        })
        self.assertEqual(titles, ["Calm · 10 min", "Calm · 20 min"])

    def test_lone_ambience_file_is_the_pack(self):
        titles = self.titles("Night Rain", {"Night Rain-untitled-60min-AMBIENCE-401.mp3": 3600})
        self.assertEqual(titles, ["Night Rain"])


if __name__ == "__main__":
    unittest.main()
