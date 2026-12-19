#!/usr/bin/env python3
"""Tests for genre_tag.py's genre choice (no network). python3 server/genre_tag_test.py"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import genre_tag as g  # noqa: E402


class PickDiscogs(unittest.TestCase):
    def test_counts_matter_not_number_of_style_names(self):
        # Michael Jackson's real Discogs counts: few Rock styles, lots of Pop.
        genres = {"Electronic": 11, "Funk / Soul": 10, "Pop": 12, "Rock": 2}
        styles = {"Disco": 8, "Synth-pop": 7, "Pop Rock": 3, "Soft Rock": 1, "Rock & Roll": 1}
        self.assertNotEqual(g.pick_discogs(genres, styles), "Rock")

    def test_specific_style_beats_broad_rock(self):
        self.assertEqual(g.pick_discogs({"Rock": 15}, {"Pop Punk": 12, "Punk": 8, "Alternative Rock": 3}), "Punk")
        self.assertEqual(g.pick_discogs({"Rock": 15}, {"Heavy Metal": 12, "Thrash": 9}), "Metal")
        self.assertEqual(g.pick_discogs({"Rock": 14}, {"Indie Rock": 10, "Pop Rock": 2}), "Indie")

    def test_plain_rock_stays_rock(self):
        styles = {"Classic Rock": 8, "Pop Rock": 12, "Arena Rock": 2, "Alternative Rock": 1}
        self.assertEqual(g.pick_discogs({"Rock": 15, "Pop": 4}, styles), "Rock")

    def test_discogs_top_level_genres_map(self):
        self.assertEqual(g.pick_discogs({"Funk / Soul": 15, "Pop": 10}, {"Contemporary R&B": 12, "Funk": 1}), "R&B")
        self.assertEqual(g.normalize_genre("Folk, World, & Country"), "Folk")

    def test_funk_needs_a_clear_majority_in_soul(self):
        self.assertEqual(g.pick_discogs({"Funk / Soul": 10}, {"Soul": 6, "Funk": 5}), "Soul")


class RealArtists(unittest.TestCase):
    """Stored Discogs counts for artists the old rules got wrong."""

    def test_pop_with_house_remixes_stays_pop(self):  # Sia
        genres = {"Pop": 13, "Electronic": 9, "Reggae": 2, "Rock": 4, "Hip Hop": 3}
        styles = {"Holiday": 5, "Indie Pop": 4, "Downtempo": 5, "Ballad": 4, "House": 4,
                  "Deep House": 1, "Tech House": 1, "Electro": 1, "Breaks": 1}
        self.assertEqual(g.pick_discogs(genres, styles), "Pop")

    def test_unlisted_hip_hop_styles_count(self):  # Tyler, The Creator
        genres = {"Hip Hop": 15, "Funk / Soul": 8, "Electronic": 2}
        styles = {"Hardcore Hip-Hop": 9, "Horrorcore": 4, "Neo Soul": 7, "Contemporary R&B": 5}
        self.assertEqual(g.pick_discogs(genres, styles), "Hip-Hop")

    def test_broadway_cast(self):
        self.assertEqual(g.pick_discogs({"Stage & Screen": 10, "Hip Hop": 3}, {"Musical": 9}), "Musical")

    def test_keywords(self):
        self.assertEqual(g.normalize_genre("Deep House"), "Dance")
        self.assertEqual(g.normalize_genre("Thrash"), "Metal")
        self.assertEqual(g.normalize_genre("Neo Soul"), "R&B")
        self.assertEqual(g.normalize_genre("Ballad"), "")


class SubGenres(unittest.TestCase):
    def test_clear_style_wins(self):
        # Kansas: Prog Rock dominates.
        styles = {"Hard Rock": 4, "Arena Rock": 5, "Classic Rock": 7, "Prog Rock": 11, "Pop Rock": 3}
        self.assertEqual(g.pick_subgenre("Rock", styles.items()), "Prog Rock")

    def test_unlisted_hip_hop_styles(self):  # Tyler, The Creator
        styles = {"Hardcore Hip-Hop": 9, "Horrorcore": 4, "Neo Soul": 7, "Pop Rap": 2, "Jazzy Hip-Hop": 2}
        self.assertEqual(g.pick_subgenre("Hip-Hop", styles.items()), "Hardcore Rap")

    def test_no_clear_style(self):
        self.assertEqual(g.pick_subgenre("Rock", [("Pop Rock", 1), ("Classic Rock", 1)]), "")
        self.assertEqual(g.pick_subgenre("Rock", []), "")
        self.assertEqual(g.pick_subgenre("Musical", [("Musical", 9)]), "")

    def test_small_share_ignored(self):
        styles = {"Pop Rock": 20, "Soft Rock": 18, "Classic Rock": 17, "Arena Rock": 2}
        self.assertEqual(g.pick_subgenre("Rock", styles.items()), "Pop Rock")
        self.assertEqual(g.pick_subgenre("Rock", {"Glam": 2, "Pop Rock": 1, "Classic Rock": 9, "Hard Rock": 9}.items()), "Classic Rock")

    def test_writes_main_then_sub(self):
        import os, shutil, subprocess, tempfile
        if not shutil.which("ffmpeg"):
            self.skipTest("no ffmpeg")
        d = tempfile.mkdtemp()
        f = Path(d) / "a.flac"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "anullsrc=d=1", str(f)], check=True)
        self.assertTrue(g.write_genre(f, "Rock", "Prog Rock"))
        self.assertEqual(g.read_tags(f)[3], ["Rock", "Prog Rock"])
        self.assertTrue(g.write_genre(f, "Pop"))
        self.assertEqual(g.read_tags(f)[3], ["Pop"])
        shutil.rmtree(d)


class PickCurated(unittest.TestCase):
    def test_weights(self):
        self.assertEqual(g.pick_curated([("rock", 1), ("pop", 5)]), "Pop")
        self.assertEqual(g.pick_curated(["rock", "pop rock", "pop"]), "Rock")


class TitleMatch(unittest.TestCase):
    def test_matches(self):
        self.assertTrue(g.discogs_title_matches("Garbage (2) - Version 2.0", "Garbage"))
        self.assertTrue(g.discogs_title_matches("Simon & Garfunkel - Bookends", "Simon"))
        self.assertTrue(g.discogs_title_matches("Blink-182 - Enema Of The State", "blink-182"))
        self.assertFalse(g.discogs_title_matches("Various - Golden Hits", "Golden"))
        self.assertFalse(g.discogs_title_matches("Sun Ra - Space Is The Place", "Sun"))


class DiscogsLookupFiltersStrangers(unittest.TestCase):
    def setUp(self):
        import os
        os.environ["DROME_DISCOGS_TOKEN"] = "test"

    def test_no_token_skips_discogs(self):
        import os
        del os.environ["DROME_DISCOGS_TOKEN"]
        self.assertIsNone(g.discogs_lookup("Anyone", None))

    def test_ignores_other_artists_releases(self):
        class Client:
            def get_json(self, url, headers):
                return {"results": [
                    {"title": "Misty Tapes - Rain", "genre": ["Jazz"], "style": ["Post Bop"]},
                    {"title": "Misty - Hard Days", "genre": ["Rock"], "style": ["Hard Rock"]},
                ]}
        got = g.discogs_lookup("Misty Tapes", Client())
        self.assertEqual(got[0], "Jazz")


class Rescore(unittest.TestCase):
    def test_rescore_from_stored_counts(self):
        import tempfile
        cache = g.GenreCache(Path(tempfile.mkdtemp()) / "c.sqlite")
        cache.set("michael jackson", "Rock", "discogs", {
            "genres": {"Pop": 12, "Rock": 2}, "styles": {"Synth-pop": 7, "Pop Rock": 3, "Soft Rock": 1}})
        cache.set("kansas", "Rock", "discogs", {"genres": {"Rock": 15}, "styles": {"Prog Rock": 11}})
        self.assertEqual(cache.rescore(dry_run=True), [("michael jackson", "Rock", "Pop")])
        self.assertEqual(cache.get("michael jackson")[0], "Rock")
        cache.rescore()
        self.assertEqual(cache.get("michael jackson")[0], "Pop")


class WriteKeepsMtime(unittest.TestCase):
    def test_mtime(self):
        import os, shutil, subprocess, tempfile
        if not shutil.which("ffmpeg"):
            self.skipTest("no ffmpeg")
        d = tempfile.mkdtemp()
        f = Path(d) / "a.flac"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "anullsrc=d=1", str(f)], check=True)
        os.utime(f, (1_000_000_000, 1_000_000_000))
        self.assertTrue(g.write_genre(f, "Pop"))
        self.assertEqual(int(f.stat().st_mtime), 1_000_000_000)
        shutil.rmtree(d)


class CountryAndAudio(unittest.TestCase):
    def test_country_beats_the_folk_umbrella(self):  # Johnny Cash's stored counts
        genres = {"Rock": 4, "Folk, World, & Country": 14, "Blues": 1, "Pop": 2}
        styles = {"Country": 12, "Folk": 3, "Country Rock": 1, "Holiday": 1, "Ballad": 1}
        self.assertEqual(g.pick_discogs(genres, styles), "Country")
        self.assertEqual(g.pick_discogs({"Folk, World, & Country": 15, "Pop": 11}, {"Country": 15}), "Country")

    def test_folk_stays_folk(self):  # Burl Ives: mostly Folk styles
        genres = {"Children's": 4, "Folk, World, & Country": 11, "Pop": 5}
        styles = {"Folk": 6, "Country": 2, "Ballad": 1}
        self.assertEqual(g.pick_discogs(genres, styles), "Folk")
        # Bluegrass and a couple of stray Country styles aren't country (Mumford & Sons, Stella Lefty).
        self.assertEqual(g.pick_discogs({"Rock": 8, "Folk, World, & Country": 10}, {"Folk": 8, "Bluegrass": 7, "Folk Rock": 3}), "Folk")
        self.assertEqual(g.pick_discogs({"Pop": 4, "Folk, World, & Country": 14}, {"Country": 3}), "Folk")
        # Close calls stay Folk (Faye Webster).
        self.assertEqual(g.pick_discogs({"Folk, World, & Country": 15, "Rock": 9}, {"Country": 5, "Folk": 4}), "Folk")

    def test_audio_overrules_clearly_wrong_genre(self):
        jazz_trio = {"Jazz": 1.42, "Electronic": 0.37, "Funk / Soul": 0.2, "Rock": 0.3}
        self.assertEqual(g.audio_veto("Soul", jazz_trio), "Jazz")
        poppins = {"Stage & Screen": 0.81, "Pop": 0.43, "Funk / Soul": 0.05}
        self.assertEqual(g.audio_veto("Soul", poppins), "Soundtrack")

    def test_audio_never_overrules_with_rock_or_weak_evidence(self):
        # The model hears country as rock: Lady A must stay Country.
        self.assertEqual(g.audio_veto("Country", {"Rock": 1.3, "Pop": 0.3}), "")
        # Electronic but not strong enough (Ella Langley).
        self.assertEqual(g.audio_veto("Country", {"Electronic": 0.74, "Pop": 0.56}), "")
        # The tagged family is clearly present too.
        self.assertEqual(g.audio_veto("Funk", {"Electronic": 1.2, "Funk / Soul": 0.6}), "")
        # Already the same family.
        self.assertEqual(g.audio_veto("Jazz", {"Jazz": 1.8}), "")

    def test_artist_must_mostly_agree(self):
        synthy = {"Electronic": 1.5, "Rock": 0.2}
        guitars = {"Rock": 1.4, "Electronic": 0.2}
        # one synth-heavy song out of a rock band's dozen stays Rock
        self.assertFalse(g.artist_agrees("Rock", "Electronic", [synthy, synthy] + [guitars] * 10))
        # a mixed-up "rock" artist whose every track sounds like jazz moves
        trio = {"Jazz": 1.6, "Rock": 0.1}
        self.assertTrue(g.artist_agrees("Rock", "Jazz", [trio, trio]))
        # nothing analysed yet: the song decides
        self.assertTrue(g.artist_agrees("Rock", "Jazz", []))
        # synth-produced pop and rap keep their catalogue genre
        self.assertEqual(g.audio_veto("Pop", {"Electronic": 1.6, "Pop": 0.2}), "")
        self.assertEqual(g.audio_veto("Hip-Hop", {"Electronic": 1.4, "Hip Hop": 0.3}), "")
        self.assertEqual(g.audio_veto("R&B", {"Hip Hop": 1.3, "Funk / Soul": 0.2}), "")
        # ...but a rock band's lo-fi beat tape still moves
        self.assertEqual(g.audio_veto("Rock", {"Electronic": 1.5, "Rock": 0.1}), "Electronic")
        self.assertEqual(g.audio_veto("Rock", {"Hip Hop": 1.2, "Rock": 0.1}), "Hip-Hop")


if __name__ == "__main__":
    unittest.main(verbosity=1)
