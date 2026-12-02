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

    def test_protected_father_stretch_og_never_dropped(self):
        og = Path(
            "Kanye West/The Life Of Pablo/"
            "Father Stretch My Hands OG (ft. Kendrick Lamar, Kid Cudi).mp3"
        )
        mashup = Path(
            "Kanye West/The Life Of Pablo/"
            "Father Stretch My Hands Part. 1, Part. 2, & Part. 3 "
            "(ft. Kid Cudi, Kendrick Lamar, Desiigner).flac"
        )
        pt1 = Path("Kanye West/The Life Of Pablo/02 - Father Stretch My Hands Pt. 1.flac")
        self.assertTrue(self.r.is_protected_audio(og))
        self.assertTrue(self.r.is_protected_audio(mashup))
        self.assertFalse(self.r.is_protected_audio(pt1))

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            album = root / "Kanye West" / "The Life Of Pablo"
            album.mkdir(parents=True)
            protected = album / (
                "Father Stretch My Hands OG (ft. Kendrick Lamar, Kid Cudi).mp3"
            )
            protected.write_bytes(b"custom-og")
            stock = album / "21 - Father Stretch My Hands OG (ft. Kendrick Lamar, Kid Cudi).mp3"
            stock.write_bytes(b"stock-redownload-much-larger-bytes-xxxxx")

            # move_replace of a stock file onto the protected path must keep OG.
            result = self.r.move_replace(stock, protected, root)
            self.assertEqual(result, protected)
            self.assertTrue(protected.is_file())
            self.assertEqual(protected.read_bytes(), b"custom-og")
            self.assertFalse(stock.exists())


if __name__ == "__main__":
    unittest.main()
