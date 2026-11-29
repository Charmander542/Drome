#!/usr/bin/env python3
"""Unit tests for retag.py helpers (no mutagen required for these cases)."""
from __future__ import annotations

import importlib.util
import shutil
import tempfile
import unittest
from pathlib import Path


def load_retag():
    path = Path(__file__).resolve().parent / "retag.py"
    spec = importlib.util.spec_from_file_location("drome_retag", path)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


class RetagHelpersTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.r = load_retag()

    def test_guest_join_vs_band_names(self):
        self.assertTrue(self.r.is_guest_join("Lil Wayne, JAY-Z"))
        self.assertTrue(self.r.is_guest_join("Drake, Wizkid, Kyla"))
        self.assertFalse(self.r.is_guest_join("Tyler, The Creator"))
        self.assertFalse(self.r.is_guest_join("Earth, Wind & Fire"))
        self.assertFalse(self.r.is_guest_join("Black Country, New Road"))
        self.assertFalse(self.r.is_guest_join("Crosby, Stills & Nash"))

    def test_primary_artist_peels_guests_keeps_bands(self):
        self.assertEqual(self.r.primary_artist("Drake, Wizkid, Kyla"), "Drake")
        self.assertEqual(
            self.r.primary_artist("Black Country, New Road"),
            "Black Country, New Road",
        )
        self.assertEqual(
            self.r.primary_artist("Kendrick Lamar feat. SZA"),
            "Kendrick Lamar",
        )

    def test_normalize_album_key_strips_year(self):
        self.assertEqual(
            self.r.normalize_album_key("Drake", "Take Care (2011)"),
            self.r.normalize_album_key("Drake", "Take Care"),
        )

    def test_merge_sibling_guest_folder(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            keep = root / "Drake" / "Take Care"
            guest = root / "Drake, Wizkid, Kyla" / "Take Care"
            keep.mkdir(parents=True)
            guest.mkdir(parents=True)
            (keep / "01 - Over My Dead Body.flac").write_bytes(b"keep-larger-file-bytes")
            (guest / "02 - Shot For Me.flac").write_bytes(b"guest")
            (guest / "01 - Over My Dead Body.flac").write_bytes(b"tiny")

            actions = self.r.merge_sibling_album_folders(root, "Drake", "Take Care")
            self.assertTrue(any("MERGE" in a or "DROP" in a for a in actions))
            self.assertTrue((keep / "02 - Shot For Me.flac").is_file())
            self.assertTrue((keep / "01 - Over My Dead Body.flac").is_file())
            # Prefer the larger keep copy of the duplicate title.
            self.assertGreater(
                (keep / "01 - Over My Dead Body.flac").stat().st_size, 4
            )
            self.assertFalse(guest.exists())


if __name__ == "__main__":
    unittest.main()
