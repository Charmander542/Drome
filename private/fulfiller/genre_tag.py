#!/usr/bin/env python3
"""Assign a single curated GENRE tag from public metadata databases.

Sources (in order):
  1. Discogs release genres/styles for the artist  (primary — free, no key)
  2. MusicBrainz artist genres/tags               (fallback — free, rate-limited)

Results are cached under --cache-dir (default: $DROME_DB_PATH sibling /
/data/genre_cache.sqlite) so library backfills and per-download calls stay
cheap. Writes one GENRE value onto each audio file (replacing provider junk
like "Films/Games; Film Scores").
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sqlite3
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter
from pathlib import Path

from mutagen import File as MutagenFile

AUDIO_EXTS = {".flac", ".m4a", ".mp3", ".ogg", ".opus", ".wav", ".aiff"}
USER_AGENT = "DromeGenreTagger/1.0 (https://github.com/Charmander542/Drome)"

# Curated set — keep in sync with server/genre.go.
GENRE_ALIASES: dict[str, str] = {
    "rock": "Rock",
    "classic rock": "Rock",
    "hard rock": "Rock",
    "soft rock": "Rock",
    "progressive rock": "Rock",
    "prog rock": "Rock",
    "prog": "Rock",
    "psychedelic rock": "Rock",
    "psych rock": "Rock",
    "grunge": "Rock",
    "post rock": "Rock",
    "garage rock": "Rock",
    "blues rock": "Rock",
    "album rock": "Rock",
    "pop rock": "Rock",
    "rock and roll": "Rock",
    "rock & roll": "Rock",
    "pop": "Pop",
    "synth pop": "Pop",
    "synthpop": "Pop",
    "electropop": "Pop",
    "k pop": "Pop",
    "kpop": "Pop",
    "dance pop": "Pop",
    # Britpop (Oasis, Blur, Pulp) is guitar music, not chart pop.
    "britpop": "Alternative",
    "art pop": "Pop",
    "chamber pop": "Pop",
    "indie pop": "Indie",
    "hip hop": "Hip-Hop",
    "hiphop": "Hip-Hop",
    "rap": "Hip-Hop",
    "trap": "Hip-Hop",
    "gangsta rap": "Hip-Hop",
    "hip hop rap": "Hip-Hop",
    "r and b": "R&B",
    "rnb": "R&B",
    "neo soul": "R&B",
    "rhythm and blues": "R&B",
    "contemporary r and b": "R&B",
    "rnb swing": "R&B",
    "soul": "Soul",
    "electronic": "Electronic",
    "edm": "Electronic",
    "electronica": "Electronic",
    "idm": "Electronic",
    "downtempo": "Electronic",
    "synthwave": "Electronic",
    "new wave": "Electronic",
    "dance": "Dance",
    "house": "Dance",
    "techno": "Dance",
    "trance": "Dance",
    "disco": "Dance",
    "drum and bass": "Dance",
    "dubstep": "Dance",
    "jazz": "Jazz",
    "smooth jazz": "Jazz",
    "acid jazz": "Jazz",
    "classical": "Classical",
    "orchestral": "Classical",
    "soundtrack": "Soundtrack",
    "ost": "Soundtrack",
    "score": "Soundtrack",
    "film scores": "Soundtrack",
    "films games": "Soundtrack",
    # Do NOT map bare Discogs "Stage & Screen" — it covers classical ballet,
    # film scores, and theatre. Rely on style "Musical" / Broadway aliases.
    "musical": "Musical",
    "broadway": "Musical",
    "show tunes": "Musical",
    "musical theatre": "Musical",
    "musical theater": "Musical",
    "opera": "Classical",
    "ballet": "Classical",
    "metal": "Metal",
    "heavy metal": "Metal",
    "death metal": "Metal",
    "black metal": "Metal",
    "punk": "Punk",
    "pop punk": "Punk",
    "emo": "Punk",
    "folk": "Folk",
    "singer songwriter": "Folk",
    "americana": "Folk",
    "folk rock": "Folk",
    # Deliberately do NOT map bare "Acoustic" — Discogs attaches it broadly.
    "country": "Country",
    "indie": "Indie",
    "indie rock": "Indie",
    "lo fi": "Indie",
    "lofi": "Indie",
    "dream pop": "Indie",
    "noise": "Indie",
    "alternative": "Alternative",
    "alt rock": "Alternative",
    "alternative rock": "Alternative",
    "shoegaze": "Alternative",
    "funk": "Funk",
    "blues": "Blues",
    "reggae": "Reggae",
    "ska": "Reggae",
    "latin": "Latin",
    "world": "World",
    "ambient": "Ambient",
    "chillout": "Ambient",
    "new age": "Ambient",
    "experimental": "Experimental",
    "acoustic": "Folk",
    # Discogs top-level genres.
    "funk and soul": "Soul",
    "funk soul": "Soul",
    "folk world and country": "Folk",
}

# Priority when multiple curated genres are candidates (more specific first).
GENRE_PRIORITY = [
    "Classical",
    "Musical",
    "Jazz",
    "Hip-Hop",
    "Metal",
    "Punk",
    "Reggae",
    "Blues",
    "Soul",
    "Funk",
    "Country",
    "Indie",
    "Alternative",
    "Electronic",
    "Dance",
    "Rock",
    "Pop",
    "Folk",
    "Soundtrack",
    "Latin",
    "World",
    "Ambient",
    "Experimental",
]


def genre_key(raw: str) -> str:
    raw = (raw or "").lower().strip()
    out: list[str] = []
    pending_space = False
    for ch in raw:
        if ch.isalnum():
            if pending_space and out:
                out.append(" ")
            pending_space = False
            out.append(ch)
        elif ch == "&":
            # Collapse any pending whitespace into a single separator before "and".
            pending_space = False
            if out:
                out.append(" ")
            out.append("and")
            pending_space = True
        else:
            pending_space = True
    return "".join(out).strip()


# Self-mappings for curated names.
for _name in GENRE_PRIORITY:
    GENRE_ALIASES[genre_key(_name)] = _name


# Broad family of each curated genre. Discogs tags nearly every guitar
# release with the genre "Rock" and every club one with "Electronic", so the
# broad genre always outweighs the specific style; pick_discogs decides the
# family first, then the specific genre inside it.
GENRE_FAMILY = {
    "Indie": "Rock",
    "Alternative": "Rock",
    "Punk": "Rock",
    "Metal": "Rock",
    "Dance": "Electronic",
    "R&B": "Soul",
    "Funk": "Soul",
    # Discogs files country under "Folk, World, & Country"; without this every
    # country artist came out Folk because the Country style votes never
    # counted inside the Folk family.
    "Country": "Folk",
    "Musical": "Soundtrack",
    "Classical": "Classical",
}
# Share of the family's style votes a specific genre needs to win over the
# family name. Funk is a passing style on most soul/R&B records.
SUBGENRE_SHARE = 0.35
SUBGENRE_SHARE_BY_FAMILY = {"Soul": 0.6}


# Keyword fallback for styles the alias list doesn't name ("Hardcore
# Hip-Hop", "Deep House", "Thrash Metal"…): first matching word set wins.
GENRE_KEYWORDS: list[tuple[tuple[str, ...], str]] = [
    (("musical", "broadway"), "Musical"),
    (("soundtrack", "score"), "Soundtrack"),
    (("hip", "rap", "horrorcore", "grime", "drill", "trap"), "Hip-Hop"),
    (("metal", "metalcore", "grindcore", "thrash"), "Metal"),
    (("punk", "hardcore", "emo"), "Punk"),
    (("house", "techno", "trance", "breakbeat", "breaks", "jungle", "garage", "eurodance", "electro"), "Dance"),
    (("jazz", "bop", "swing", "bossa"), "Jazz"),
    (("soul", "gospel", "motown"), "Soul"),
    (("funk",), "Funk"),
    (("reggae", "dub", "dancehall", "ska", "rocksteady"), "Reggae"),
    (("blues",), "Blues"),
    (("country", "bluegrass"), "Country"),
    (("folk",), "Folk"),
    (("classical", "baroque", "romantic", "opera", "choral", "symphony"), "Classical"),
    (("indie",), "Indie"),
    (("ambient",), "Ambient"),
    (("synth", "electronic", "idm", "downtempo", "trip"), "Electronic"),
    (("rock", "grunge"), "Rock"),
    (("pop",), "Pop"),
    (("latin", "salsa", "reggaeton", "cumbia", "bachata"), "Latin"),
]


def normalize_genre(raw: str) -> str:
    key = genre_key(raw)
    if not key:
        return ""
    if key in GENRE_ALIASES:
        return GENRE_ALIASES[key]
    words = set(key.split())
    if "r" in words and "b" in words:  # "R&B" variants -> "r and b"
        return "R&B"
    for keys, genre in GENRE_KEYWORDS:
        if words.intersection(keys):
            return genre
    return ""


def pick_curated(candidates) -> str:
    """Pick a curated genre: the highest total weight, then GENRE_PRIORITY.

    Candidates are names (weight 1 each) or (name, weight) pairs. Weights
    matter: Discogs splits Rock into many styles (Pop Rock, Soft Rock, Classic
    Rock…), so counting each distinct name once made nearly everyone Rock.
    """
    counts: Counter[str] = Counter()
    for c in candidates:
        name, weight = (c, 1) if isinstance(c, str) else (c[0], c[1])
        g = normalize_genre(name)
        if g and weight > 0:
            counts[g] += weight
    if not counts:
        return ""
    priority = {name: i for i, name in enumerate(GENRE_PRIORITY)}

    def sort_key(item: tuple[str, int]) -> tuple[int, int]:
        name, count = item
        return (-count, priority.get(name, 999))

    return sorted(counts.items(), key=sort_key)[0][0]


def normalize_artist(name: str) -> str:
    s = (name or "").strip()
    s = re.split(r"\s+(?:feat\.?|ft\.?|featuring|with)\s+", s, maxsplit=1, flags=re.I)[0]
    s = re.sub(r"\s+", " ", s).strip()
    return s


class GenreCache:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.conn = sqlite3.connect(str(path))
        self.conn.execute(
            """
            CREATE TABLE IF NOT EXISTS artist_genre (
              artist_key TEXT PRIMARY KEY,
              genre TEXT NOT NULL,
              source TEXT NOT NULL DEFAULT '',
              raw_json TEXT NOT NULL DEFAULT '',
              updated_at REAL NOT NULL
            )
            """
        )
        self.conn.execute(
            """
            CREATE TABLE IF NOT EXISTS audio_genre (
              path TEXT PRIMARY KEY,
              mtime_ns INTEGER NOT NULL,
              size INTEGER NOT NULL,
              families_json TEXT NOT NULL
            )
            """
        )
        self.conn.commit()

    def audio_get(self, path: str, mtime_ns: int, size: int) -> dict | None:
        row = self.conn.execute(
            "SELECT mtime_ns, size, families_json FROM audio_genre WHERE path = ?", (path,)
        ).fetchone()
        if not row or row[0] != mtime_ns or row[1] != size:
            return None
        try:
            return json.loads(row[2])
        except ValueError:
            return None

    def audio_set(self, path: str, mtime_ns: int, size: int, families: dict) -> None:
        self.conn.execute(
            "INSERT OR REPLACE INTO audio_genre (path, mtime_ns, size, families_json) VALUES (?, ?, ?, ?)",
            (path, mtime_ns, size, json.dumps(families)),
        )
        self.conn.commit()

    def get(self, artist_key: str) -> tuple[str, str] | None:
        row = self.conn.execute(
            "SELECT genre, source FROM artist_genre WHERE artist_key = ?",
            (artist_key,),
        ).fetchone()
        if not row:
            return None
        return row[0], row[1]

    def set(self, artist_key: str, genre: str, source: str, raw: dict) -> None:
        self.conn.execute(
            """
            INSERT INTO artist_genre (artist_key, genre, source, raw_json, updated_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(artist_key) DO UPDATE SET
              genre=excluded.genre, source=excluded.source,
              raw_json=excluded.raw_json, updated_at=excluded.updated_at
            """,
            (artist_key, genre, source, json.dumps(raw, ensure_ascii=False), time.time()),
        )
        self.conn.commit()

    def audio_under(self, folder: str) -> list[dict]:
        """Cached audio scores for every analysed file under `folder`."""
        prefix = folder.rstrip("/") + "/"
        rows = self.conn.execute(
            "SELECT families_json FROM audio_genre WHERE substr(path, 1, ?) = ?",
            (len(prefix), prefix),
        ).fetchall()
        out = []
        for (raw,) in rows:
            try:
                out.append(json.loads(raw))
            except ValueError:
                pass
        return out

    def subgenre(self, artist_key: str, main: str) -> str:
        row = self.conn.execute(
            "SELECT source, raw_json FROM artist_genre WHERE artist_key = ?", (artist_key,)
        ).fetchone()
        if not row or not main:
            return ""
        try:
            raw = json.loads(row[1] or "{}")
        except ValueError:
            return ""
        return subgenre_from_raw(main, row[0], raw)

    def rescore(self, dry_run: bool = False) -> list[tuple[str, str, str]]:
        """Re-pick every cached artist's genre from the stored Discogs /
        MusicBrainz counts with the current rules, without asking the APIs
        again. Returns (artist_key, old, new) for each change."""
        changes = []
        rows = self.conn.execute(
            "SELECT artist_key, genre, source, raw_json FROM artist_genre"
        ).fetchall()
        for key, old, source, raw_json in rows:
            try:
                raw = json.loads(raw_json or "{}")
            except ValueError:
                continue
            if source == "discogs":
                new = pick_discogs(raw.get("genres") or {}, raw.get("styles") or {})
            elif source == "musicbrainz":
                new = pick_curated(
                    [(n, int(c or 0)) for n, c in (raw.get("genres") or []) + (raw.get("tags") or [])]
                )
            elif source == "deezer":
                new = pick_curated(raw.get("genres") or [])
            else:
                continue
            if new and new != old:
                changes.append((key, old, new))
                if not dry_run:
                    self.conn.execute(
                        "UPDATE artist_genre SET genre = ? WHERE artist_key = ?", (new, key)
                    )
        if not dry_run:
            self.conn.commit()
        return changes


class RateLimitedClient:
    def __init__(self, min_interval: float):
        self.min_interval = min_interval
        self._last = 0.0

    def wait(self) -> None:
        now = time.monotonic()
        delay = self.min_interval - (now - self._last)
        if delay > 0:
            time.sleep(delay)
        self._last = time.monotonic()

    def get_json(self, url: str, headers: dict[str, str], retries: int = 4) -> dict | list | None:
        last_err: Exception | None = None
        for attempt in range(retries):
            self.wait()
            req = urllib.request.Request(url, headers=headers)
            try:
                with urllib.request.urlopen(req, timeout=30) as resp:
                    return json.load(resp)
            except urllib.error.HTTPError as e:
                last_err = e
                if e.code in (429, 503, 502):
                    # Honor Retry-After when present; otherwise back off hard.
                    retry_after = e.headers.get("Retry-After") if e.headers else None
                    try:
                        wait = float(retry_after) if retry_after else 5.0 * (attempt + 1)
                    except ValueError:
                        wait = 5.0 * (attempt + 1)
                    time.sleep(min(wait, 60.0))
                    continue
                if e.code == 404:
                    return None
                raise
            except Exception as e:  # noqa: BLE001
                last_err = e
                time.sleep(1.0 * (attempt + 1))
        if last_err:
            print(f"warn: GET {url}: {last_err}", file=sys.stderr)
        return None


def pick_discogs(genre_counts: dict, style_counts: dict) -> str:
    """Curated genre from Discogs genre/style release counts: the family with
    the most genre votes, then its most-voted specific genre from the styles
    when that has enough of the family's style votes."""
    priority = {name: i for i, name in enumerate(GENRE_PRIORITY)}

    def best(counts: Counter) -> str:
        return sorted(counts.items(), key=lambda kv: (-kv[1], priority.get(kv[0], 999)))[0][0]

    # Family from Discogs' broad genres: each release votes once per genre,
    # so a family with many fine styles (Rock, Electronic) can't outvote one
    # with few (Pop). Styles only pick the specific genre inside it.
    family_votes: Counter[str] = Counter()
    specific: Counter[str] = Counter()
    for name, weight in genre_counts.items():
        g = "Soundtrack" if genre_key(name) == "stage and screen" else normalize_genre(name)
        if g and weight > 0:
            family_votes[GENRE_FAMILY.get(g, g)] += weight
    if not family_votes:
        for name, weight in style_counts.items():
            g = normalize_genre(name)
            if g and weight > 0:
                family_votes[GENRE_FAMILY.get(g, g)] += weight
    for name, weight in style_counts.items():
        g = normalize_genre(name)
        if g and weight > 0:
            specific[g] += weight
    if not family_votes:
        return ""
    family = best(family_votes)
    if family == "Folk":
        return folk_or_country(genre_counts, style_counts)
    in_family = Counter({g: w for g, w in specific.items() if GENRE_FAMILY.get(g, g) == family})
    subs = Counter({g: w for g, w in in_family.items() if g != family})
    if subs:
        sub = best(subs)
        need = SUBGENRE_SHARE_BY_FAMILY.get(family, SUBGENRE_SHARE)
        if subs[sub] >= need * sum(in_family.values()):
            return sub
    return family


COUNTRY_MIN_VOTES = 3
COUNTRY_MIN_SHARE = 0.4   # of the artist's "Folk, World, & Country" releases
COUNTRY_OVER_FOLK = 1.5   # Country style votes needed per Folk style vote
FOLK_STYLE_KEYS = {"folk", "folk rock", "acoustic", "americana", "singer songwriter"}


def folk_or_country(genre_counts: dict, style_counts: dict) -> str:
    """Discogs lumps country, folk and world music into one genre. Call it
    Country only when styles named Country clearly lead: a stray Country
    style on an indie-folk artist, or bluegrass, stays Folk."""
    umbrella = sum(int(w or 0) for n, w in genre_counts.items() if genre_key(n) == "folk world and country")
    country = sum(int(w or 0) for n, w in style_counts.items() if "country" in genre_key(n).split())
    folk = sum(int(w or 0) for n, w in style_counts.items() if genre_key(n) in FOLK_STYLE_KEYS)
    if (
        country >= COUNTRY_MIN_VOTES
        and country >= COUNTRY_MIN_SHARE * max(umbrella, 1)
        and country >= COUNTRY_OVER_FOLK * folk
    ):
        return "Country"
    return "Folk"


# Sub-genres, written as a second GENRE value after the main one (the app's
# mixes, EQ and Vibe Tuner read the first). Keyed by main genre; each
# sub-genre lists the Discogs styles / MusicBrainz tags (genre_key form)
# that count toward it.
SUBGENRES: dict[str, dict[str, tuple[str, ...]]] = {
    "Hip-Hop": {
        "Trap": ("trap",),
        "Boom Bap": ("boom bap",),
        "Conscious": ("conscious", "conscious hip hop"),
        "Jazz Rap": ("jazzy hip hop", "jazz rap"),
        "Pop Rap": ("pop rap",),
        "Gangsta Rap": ("gangsta", "gangsta rap", "g funk", "thug rap"),
        "Hardcore Rap": ("hardcore hip hop", "horrorcore", "hardcore rap"),
        "Cloud Rap": ("cloud rap",),
        "Drill": ("drill",),
        "Southern Rap": ("dirty south", "crunk", "bounce", "southern hip hop"),
        "Alternative Hip-Hop": ("alternative hip hop", "experimental hip hop"),
    },
    "Rock": {
        "Classic Rock": ("classic rock",),
        "Hard Rock": ("hard rock",),
        "Pop Rock": ("pop rock",),
        "Prog Rock": ("prog rock", "progressive rock"),
        "Soft Rock": ("soft rock",),
        "Psychedelic Rock": ("psychedelic rock", "psychedelic"),
        "Rock & Roll": ("rock and roll", "rockabilly"),
        "Arena Rock": ("arena rock", "aor"),
        "Blues Rock": ("blues rock",),
        "Southern Rock": ("southern rock",),
        "Glam Rock": ("glam",),
        "Art Rock": ("art rock",),
    },
    "Alternative": {
        "Grunge": ("grunge",),
        "Britpop": ("britpop",),
        "Post-Punk": ("post punk",),
        "New Wave": ("new wave",),
        "Shoegaze": ("shoegaze",),
        "Post-Rock": ("post rock",),
    },
    "Indie": {
        "Indie Rock": ("indie rock",),
        "Indie Pop": ("indie pop",),
        "Dream Pop": ("dream pop",),
        "Lo-Fi": ("lo fi", "lofi"),
        "Bedroom Pop": ("bedroom pop",),
    },
    "Punk": {
        "Pop Punk": ("pop punk",),
        "Hardcore Punk": ("hardcore",),
        "Ska Punk": ("ska",),
        "Emo": ("emo",),
        "Post-Punk": ("post punk",),
    },
    "Metal": {
        "Heavy Metal": ("heavy metal",),
        "Thrash Metal": ("thrash",),
        "Death Metal": ("death metal",),
        "Black Metal": ("black metal",),
        "Nu Metal": ("nu metal",),
        "Metalcore": ("metalcore",),
        "Doom Metal": ("doom metal",),
    },
    "Pop": {
        "Synth-Pop": ("synth pop", "synthpop"),
        "Dance-Pop": ("dance pop", "europop"),
        "K-Pop": ("k pop", "kpop"),
        "Teen Pop": ("teen pop", "bubblegum"),
        # Not Discogs "Vocal": it's on nearly every singer's releases.
        "Traditional Pop": ("easy listening", "traditional pop"),
        "Art Pop": ("art pop", "chamber pop"),
    },
    "Electronic": {
        "Downtempo": ("downtempo", "trip hop"),
        "Synthwave": ("synthwave",),
        "Electro": ("electro",),
        "IDM": ("idm",),
        "Chillwave": ("chillwave",),
    },
    "Dance": {
        "House": ("house", "deep house", "tech house", "progressive house"),
        "Techno": ("techno",),
        "Trance": ("trance",),
        "Drum & Bass": ("drum n bass", "drum and bass", "jungle"),
        "Dubstep": ("dubstep",),
        "Disco": ("disco", "nu disco"),
        "EDM": ("electro house", "big room"),
    },
    "R&B": {
        "Neo Soul": ("neo soul",),
        "Contemporary R&B": ("contemporary r and b", "rnb swing"),
        "Classic R&B": ("rhythm and blues",),
    },
    "Soul": {
        "Motown": ("motown",),
        "Neo Soul": ("neo soul",),
        "Gospel": ("gospel",),
        "Funk": ("funk",),
    },
    "Jazz": {
        "Bebop": ("bop", "bebop"),
        "Hard Bop": ("hard bop",),
        "Cool Jazz": ("cool jazz",),
        "Swing": ("swing",),
        "Big Band": ("big band",),
        "Smooth Jazz": ("smooth jazz",),
        "Jazz Fusion": ("fusion", "jazz rock", "jazz funk"),
        "Bossa Nova": ("bossa nova",),
        "Vocal Jazz": ("vocal", "vocal jazz"),
        "Soul Jazz": ("soul jazz",),
        "Contemporary Jazz": ("contemporary jazz",),
        "Latin Jazz": ("latin jazz",),
    },
    "Classical": {
        "Baroque": ("baroque",),
        "Romantic": ("romantic",),
        "Modern Classical": ("modern", "contemporary", "neo classical"),
        "Opera": ("opera",),
        "Choral": ("choral",),
    },
    "Soundtrack": {
        "Film Score": ("score",),
        "Video Game Music": ("video game music",),
    },
    "Country": {
        "Bluegrass": ("bluegrass",),
        "Country Pop": ("country pop",),
        "Honky Tonk": ("honky tonk",),
    },
    "Folk": {
        "Folk Rock": ("folk rock",),
        "Acoustic": ("acoustic",),
        "Americana": ("americana",),
    },
    "Reggae": {
        "Ska": ("ska",),
        "Dub": ("dub",),
        "Dancehall": ("dancehall",),
        "Roots Reggae": ("roots reggae",),
    },
    "Latin": {
        "Reggaeton": ("reggaeton",),
        "Salsa": ("salsa",),
        "Bossa Nova": ("bossa nova",),
        "Latin Pop": ("latin pop",),
    },
    "Blues": {
        "Delta Blues": ("delta blues",),
        "Chicago Blues": ("chicago blues",),
        "Electric Blues": ("electric blues",),
    },
}
SUBGENRE_MIN_VOTES = 2
SUBGENRE_MIN_SHARE = 0.2


def pick_subgenre(main: str, weighted) -> str:
    """Sub-genre of `main` from (style/tag name, votes) pairs: the most-voted
    one, when it has at least SUBGENRE_MIN_VOTES and SUBGENRE_MIN_SHARE of the
    votes for styles in main's family. "" when none is clear."""
    table = SUBGENRES.get(main)
    if not table:
        return ""
    def fam(g: str) -> str:
        # Folk and Country share a Discogs family for picking the main genre,
        # but each counts only its own votes for sub-genres.
        return g if g in ("Folk", "Country") else GENRE_FAMILY.get(g, g)

    family = fam(main)
    by_key: dict[str, str] = {k: sub for sub, keys in table.items() for k in keys}
    votes: Counter[str] = Counter()
    family_total = 0
    for name, weight in weighted:
        try:
            weight = int(weight or 0)
        except (TypeError, ValueError):
            continue
        if weight <= 0:
            continue
        key = genre_key(name)
        g = normalize_genre(name)
        if g and fam(g) == family:
            family_total += weight
        sub = by_key.get(key)
        if sub:
            votes[sub] += weight
            if not (g and fam(g) == family):
                family_total += weight
    if not votes:
        return ""
    priority = list(table)
    sub, n = sorted(votes.items(), key=lambda kv: (-kv[1], priority.index(kv[0])))[0]
    if n < SUBGENRE_MIN_VOTES or n < SUBGENRE_MIN_SHARE * max(family_total, 1):
        return ""
    return sub


def subgenre_from_raw(main: str, source: str, raw: dict) -> str:
    """Sub-genre from a cache row's stored counts."""
    if source == "discogs":
        return pick_subgenre(main, list((raw.get("styles") or {}).items()))
    if source == "musicbrainz":
        return pick_subgenre(main, [tuple(x) for x in (raw.get("genres") or []) + (raw.get("tags") or [])])
    return ""


def discogs_title_matches(title: str, artist: str) -> bool:
    """Discogs search titles read "Artist - Release"; the artist part may
    carry a disambiguation number ("Garbage (2)") or a "*" alias marker."""
    credit, sep, _ = title.partition(" - ")
    if not sep:
        return False
    credit = re.sub(r"\s*\(\d+\)|\*", "", credit)
    want = genre_key(artist)
    if not want:
        return False
    names = [genre_key(credit)] + [genre_key(n) for n in re.split(r",|&|/| and | feat\.? | featuring | with ", credit, flags=re.I)]
    return want in names


def discogs_lookup(artist: str, client: RateLimitedClient) -> tuple[str, dict] | None:
    headers = {"User-Agent": USER_AGENT, "Accept": "application/json"}
    # Discogs database search needs a (free) personal access token; without
    # one every search is 401 and lookups fall back to MusicBrainz.
    token = os.environ.get("DROME_DISCOGS_TOKEN", "").strip()
    if not token:
        return None
    headers["Authorization"] = f"Discogs token={token}"
    q = urllib.parse.urlencode({"artist": artist, "type": "release", "per_page": "15"})
    data = client.get_json(f"https://api.discogs.com/database/search?{q}", headers)
    if not isinstance(data, dict):
        return None
    results = data.get("results") or []
    if not results:
        # broader query
        q = urllib.parse.urlencode({"q": artist, "type": "release", "per_page": "15"})
        data = client.get_json(f"https://api.discogs.com/database/search?{q}", headers)
        if not isinstance(data, dict):
            return None
        results = data.get("results") or []
    genres: list[str] = []
    styles: list[str] = []
    for rel in results:
        # Only releases credited to this artist: the search is fuzzy, and
        # strangers' releases gave small artists random genres.
        if not discogs_title_matches(rel.get("title") or "", artist):
            continue
        for g in rel.get("genre") or []:
            genres.append(g)
        for s in rel.get("style") or []:
            styles.append(s)
    if not genres and not styles:
        return None
    # Each release votes once per genre and once per style it lists.
    style_counts = Counter(styles)
    genre_counts = Counter(genres)
    curated = pick_discogs(genre_counts, style_counts)
    if not curated:
        return None
    return curated, {"genres": genre_counts, "styles": style_counts, "source": "discogs"}


def musicbrainz_lookup(artist: str, client: RateLimitedClient) -> tuple[str, dict] | None:
    headers = {"User-Agent": USER_AGENT, "Accept": "application/json"}
    q = urllib.parse.quote(f'artist:"{artist}"')
    data = client.get_json(
        f"https://musicbrainz.org/ws/2/artist/?query={q}&fmt=json", headers
    )
    if not isinstance(data, dict) or not data.get("artists"):
        q = urllib.parse.quote(artist)
        data = client.get_json(
            f"https://musicbrainz.org/ws/2/artist/?query={q}&fmt=json", headers
        )
    if not isinstance(data, dict) or not data.get("artists"):
        return None
    want = genre_key(artist)
    match = next(
        (a for a in data["artists"][:5] if genre_key(a.get("name", "")) == want),
        None,
    )
    if match is None:
        return None
    aid = match["id"]
    detail = client.get_json(
        f"https://musicbrainz.org/ws/2/artist/{aid}?inc=genres+tags&fmt=json",
        headers,
    )
    if not isinstance(detail, dict):
        return None
    genres = sorted(
        detail.get("genres") or [], key=lambda g: -int(g.get("count") or 0)
    )
    tags = sorted(detail.get("tags") or [], key=lambda t: -int(t.get("count") or 0))
    weighted = [(g.get("name", ""), int(g.get("count") or 0)) for g in genres] + [
        (t.get("name", ""), int(t.get("count") or 0)) for t in tags
    ]
    curated = pick_curated(weighted)
    if not curated:
        return None
    return curated, {
        "genres": [(g.get("name"), g.get("count")) for g in genres[:12]],
        "tags": [(t.get("name"), t.get("count")) for t in tags[:12]],
        "source": "musicbrainz",
        "mbid": aid,
    }


def deezer_lookup(artist: str, client: RateLimitedClient) -> tuple[str, dict] | None:
    """Fast fallback. Filters known junk labels unless they map to Musical."""
    headers = {"User-Agent": USER_AGENT}
    q = urllib.parse.urlencode({"q": artist, "limit": "1"})
    data = client.get_json(f"https://api.deezer.com/search/artist?{q}", headers)
    if not isinstance(data, dict) or not data.get("data"):
        return None
    aid = data["data"][0]["id"]
    albums = client.get_json(
        f"https://api.deezer.com/artist/{aid}/albums?limit=5", headers
    )
    if not isinstance(albums, dict):
        return None
    names: list[str] = []
    for al in albums.get("data") or []:
        ad = client.get_json(f"https://api.deezer.com/album/{al['id']}", headers)
        if not isinstance(ad, dict):
            continue
        for g in (ad.get("genres") or {}).get("data") or []:
            name = g.get("name") or ""
            if name.lower() in {"films/games", "film scores"} and "musical" not in name.lower():
                continue
            names.append(name)
    curated = pick_curated(names)
    if not curated:
        return None
    return curated, {"genres": names, "source": "deezer"}


def lookup_genre(
    artist: str,
    cache: GenreCache,
    discogs: RateLimitedClient,
    musicbrainz: RateLimitedClient,
    deezer: RateLimitedClient,
    refresh: bool = False,
    mem: dict[str, tuple[str, str]] | None = None,
) -> tuple[str, str]:
    """Resolve curated genre for an artist.

    Uses an in-process memo + sqlite cache so each artist is looked up once per
    run. Pass refresh=True to re-query public APIs (still memoized afterward).
    """
    artist = normalize_artist(artist)
    if not artist or artist.lower() in {"various artists", "various", "unknown artist", "unknown"}:
        return "", "skipped"
    key = genre_key(artist)
    if mem is not None and key in mem:
        genre, source = mem[key]
        return genre, source + "+mem"
    if not refresh:
        hit = cache.get(key)
        if hit is not None:
            if mem is not None:
                mem[key] = hit
            return hit[0], hit[1] + "+cache"

    for name, fn, client in (
        ("discogs", discogs_lookup, discogs),
        ("musicbrainz", musicbrainz_lookup, musicbrainz),
        ("deezer", deezer_lookup, deezer),
    ):
        try:
            result = fn(artist, client)
        except Exception as e:  # noqa: BLE001
            print(f"warn: {name} lookup {artist!r}: {e}", file=sys.stderr)
            continue
        if result:
            genre, raw = result
            cache.set(key, genre, name, raw)
            if mem is not None:
                mem[key] = (genre, name)
            return genre, name
    cache.set(key, "", "none", {})
    if mem is not None:
        mem[key] = ("", "none")
    return "", "none"


def read_tags(path: Path) -> tuple[str, str, str, list[str]]:
    """Return albumartist, artist, primary genre, and all genre values.

    Artist is joined from all ARTIST values so cast credits like
    "Original Broadway Cast of Hamilton" aren't dropped when they aren't first.
    """
    audio = MutagenFile(path, easy=True)
    if audio is None:
        return "", "", "", []
    def first(key: str) -> str:
        v = audio.get(key)
        if isinstance(v, list) and v:
            return str(v[0])
        return str(v) if v else ""
    def all_vals(key: str) -> list[str]:
        v = audio.get(key)
        if isinstance(v, list):
            return [str(x) for x in v if str(x).strip()]
        if v:
            return [str(v)]
        return []
    genres = all_vals("genre")
    artists = all_vals("artist")
    artist_joined = ", ".join(artists) if artists else ""
    return (
        first("albumartist") or (artists[0] if artists else ""),
        artist_joined,
        genres[0] if genres else "",
        genres,
    )


def write_genre(path: Path, genre: str, subgenre: str = "") -> bool:
    """GENRE = main genre, then the sub-genre when there is one."""
    audio = MutagenFile(path, easy=True)
    if audio is None:
        return False
    try:
        st = path.stat()
        audio["genre"] = [genre] + ([subgenre] if subgenre and subgenre != genre else [])
        audio.save()
        # Keep the file's time: a genre fix isn't a newly added song.
        os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))
        return True
    except Exception as e:  # noqa: BLE001
        print(f"warn: write {path}: {e}", file=sys.stderr)
        return False


def iter_audio(music_dir: Path, since_epoch: float | None = None):
    for path in music_dir.rglob("*"):
        if not path.is_file() or path.suffix.lower() not in AUDIO_EXTS:
            continue
        if "Playlists" in path.parts:
            continue
        if since_epoch is not None and path.stat().st_mtime < since_epoch:
            continue
        yield path


def prefer_cast_credit(name: str) -> str:
    """Prefer 'Original … Cast of X' over a featured soloist credit."""
    lower = name.lower()
    for marker in (
        "original broadway cast of ",
        "original west end cast of ",
        "original cast of ",
        "broadway cast of ",
        "cast of ",
    ):
        idx = lower.find(marker)
        if idx >= 0:
            return name[idx:].strip(" ,;-")
    return name


def resolve_artist_from_tags(
    path: Path,
    music_dir: Path,
    albumartist: str,
    artist: str,
) -> str:
    aa_n = normalize_artist(albumartist)
    ar_n = normalize_artist(artist)
    # Cast/company credits beat a solo albumartist (e.g. Lin-Manuel Miranda
    # albums that still credit "Original Broadway Cast of Hamilton").
    for candidate in (aa_n, ar_n):
        if not candidate:
            continue
        cast = prefer_cast_credit(candidate)
        if cast.lower() != candidate.lower() or " cast of " in candidate.lower():
            if " cast of " in cast.lower() or cast.lower().startswith("cast of "):
                return cast
    if aa_n and aa_n.lower() not in {"various artists", "various", "soundtrack", "compilation"}:
        return aa_n
    if ar_n:
        return ar_n.split(",")[0].strip()
    try:
        rel = path.relative_to(music_dir)
        if len(rel.parts) >= 2:
            return rel.parts[0]
    except ValueError:
        pass
    return aa_n or ar_n


def resolve_artist(path: Path, music_dir: Path) -> str:
    aa, ar, _, _ = read_tags(path)
    return resolve_artist_from_tags(path, music_dir, aa, ar)


# --- Audio veto ------------------------------------------------------------
# Artist lookups go wrong for small artists (Discogs' fuzzy search finds
# strangers with the same name) and for odd catalogues (Mary Poppins filed
# under Funk / Soul). Essentia's Discogs-400 genre head listens to the song
# itself. It is poor at telling country from rock, so it only overrules the
# artist genre when the sound clearly belongs to a family it hears reliably
# and has almost nothing of the tagged genre's family.
AUDIO_GENRE_HEAD = "genre_discogs400-discogs-effnet-1"
AUDIO_EMBEDDING = "discogs-effnet-bs64-1"
# Discogs family -> (curated genre, minimum summed probability)
AUDIO_VETO_TARGETS = {
    "Jazz": ("Jazz", 1.0),
    "Electronic": ("Electronic", 1.0),
    "Hip Hop": ("Hip-Hop", 1.0),
    "Classical": ("Classical", 1.0),
    "Stage & Screen": ("Soundtrack", 0.6),
}
AUDIO_VETO_RATIO = 0.25

# Curated genres the audio model can't tell apart from a target: modern pop,
# rap, R&B and dance are produced with synths and drum machines, so the model
# hears "Electronic" in Taylor Swift and Drake, and "Hip Hop" in Khalid. For
# these the tag from the artist's catalogue stands.
AUDIO_VETO_EXEMPT = {
    "Electronic": {"Pop", "Hip-Hop", "R&B", "Reggae", "Dance", "Latin",
                   "Indie", "Alternative", "Soul", "Funk"},
    "Hip-Hop": {"Pop", "R&B", "Soul", "Funk", "Reggae", "Latin", "Indie",
                "Alternative", "Electronic"},
}
# Curated genre -> the Discogs family its sound should show up in.
CURATED_TO_DISCOGS = {
    "Soul": "Funk / Soul", "Funk": "Funk / Soul", "R&B": "Funk / Soul",
    "Folk": "Folk, World, & Country", "Country": "Folk, World, & Country",
    "Rock": "Rock", "Indie": "Rock", "Alternative": "Rock", "Punk": "Rock", "Metal": "Rock",
    "Pop": "Pop", "Electronic": "Electronic", "Dance": "Electronic", "Ambient": "Electronic",
    "Hip-Hop": "Hip Hop", "Jazz": "Jazz", "Classical": "Classical",
    "Soundtrack": "Stage & Screen", "Musical": "Stage & Screen",
    "Reggae": "Reggae", "Latin": "Latin", "Blues": "Blues",
}


# The audio overrules the catalogue only when most of the artist's songs in the
# library agree. A stock-music jazz trio that Discogs mixed up with a rock band
# of the same name sounds like jazz on every track, so it moves; one synth-heavy
# Coldplay or Talking Heads song out of a dozen doesn't move the band.
AUDIO_ARTIST_AGREEMENT = 0.5
COMPILATION_FOLDERS = {"various artists", "various", "compilations", "soundtracks"}


def artist_agrees(genre: str, heard: str, siblings: list[dict]) -> bool:
    """True when at least AUDIO_ARTIST_AGREEMENT of the artist's analysed songs
    get the same veto. With nothing to compare against, the song decides."""
    if not siblings:
        return True
    same = sum(1 for fam in siblings if audio_veto(genre, fam) == heard)
    return same / len(siblings) >= AUDIO_ARTIST_AGREEMENT


def audio_veto(genre: str, families: dict[str, float]) -> str:
    """The curated genre the audio insists on instead of `genre`, or ""."""
    if not families or not genre:
        return ""
    top, score = max(families.items(), key=lambda kv: kv[1])
    target = AUDIO_VETO_TARGETS.get(top)
    if not target or score < target[1]:
        return ""
    tagged_family = CURATED_TO_DISCOGS.get(genre)
    if tagged_family is None or tagged_family == top:
        return ""
    if families.get(tagged_family, 0.0) > AUDIO_VETO_RATIO * score:
        return ""
    if genre in AUDIO_VETO_EXEMPT.get(target[0], ()):
        return ""
    return target[0]


class AudioGenre:
    """Discogs-family scores for a file from Essentia, cached by path + mtime.
    Silently does nothing when Essentia or the models are missing."""

    def __init__(self, cache: "GenreCache", models_dir: Path):
        self.cache = cache
        self.models_dir = models_dir
        self.ready = None  # None = not loaded yet, False = unavailable

    def _load(self) -> bool:
        if self.ready is not None:
            return self.ready
        self.ready = False
        head = self.models_dir / f"{AUDIO_GENRE_HEAD}.pb"
        if not head.exists():
            return False
        try:
            import numpy as np
            import essentia

            essentia.log.infoActive = False
            essentia.log.warningActive = False
            import essentia.standard as es

            emeta = json.loads((self.models_dir / f"{AUDIO_EMBEDDING}.json").read_text())
            eout = next(o["name"] for o in emeta["schema"]["outputs"] if o.get("output_purpose") == "embeddings")
            hmeta = json.loads((self.models_dir / f"{AUDIO_GENRE_HEAD}.json").read_text())
            self.np, self.es = np, es
            self.embed = es.TensorflowPredictEffnetDiscogs(
                graphFilename=str(self.models_dir / f"{AUDIO_EMBEDDING}.pb"), output=eout
            )
            self.head = es.TensorflowPredict2D(
                graphFilename=str(head),
                input=hmeta["schema"]["inputs"][0]["name"],
                output=hmeta["schema"]["outputs"][0]["name"],
            )
            self.families = [c.split("---")[0] for c in hmeta["classes"]]
            self.ready = True
        except Exception as e:  # noqa: BLE001
            print(f"warn: audio genre check unavailable ({e})", file=sys.stderr)
        return self.ready

    def families_for(self, path: Path) -> dict[str, float]:
        try:
            st = path.stat()
        except OSError:
            return {}
        hit = self.cache.audio_get(str(path), st.st_mtime_ns, st.st_size)
        if hit is not None:
            return hit
        if not self._load():
            return {}
        try:
            audio = self.es.MonoLoader(filename=str(path), sampleRate=16000, resampleQuality=4)()
            probs = self.np.mean(self.head(self.embed(audio)), axis=0)
        except Exception as e:  # noqa: BLE001
            print(f"warn: audio genre {path}: {e}", file=sys.stderr)
            return {}
        fam: Counter[str] = Counter()
        for name, p in zip(self.families, probs):
            fam[name] += float(p)
        out = {k: round(v, 3) for k, v in fam.items()}
        self.cache.audio_set(str(path), st.st_mtime_ns, st.st_size, out)
        return out


def process_files(
    paths: list[Path],
    music_dir: Path,
    cache: GenreCache,
    force: bool,
    dry_run: bool,
    refresh: bool = False,
    audio: "AudioGenre | None" = None,
) -> tuple[int, int, int]:
    # Discogs anonymous limit is ~60/min; stay under it to avoid 429 storms.
    discogs = RateLimitedClient(1.2)
    musicbrainz = RateLimitedClient(1.15)
    deezer = RateLimitedClient(0.35)
    mem: dict[str, tuple[str, str]] = {}
    sibling_memo: dict[str, list[dict]] = {}

    def artist_siblings(path: Path) -> list[dict]:
        # The artist's folder is the first level under the music dir.
        try:
            top = path.relative_to(music_dir).parts[0]
        except (ValueError, IndexError):
            return []
        if top.lower() in COMPILATION_FOLDERS:
            return []
        folder = str(music_dir / top)
        if folder not in sibling_memo:
            sibling_memo[folder] = cache.audio_under(folder)
        return sibling_memo[folder]

    wrote = skipped = failed = 0
    total = len(paths)
    for i, path in enumerate(paths, 1):
        aa, ar, current, genres = read_tags(path)
        artist = resolve_artist_from_tags(path, music_dir, aa, ar)
        if not artist:
            skipped += 1
        else:
            # force overwrites tags; refresh re-queries APIs. Cache/mem always reuse
            # per-artist results within a run so we don't hammer Discogs.
            genre, source = lookup_genre(
                artist, cache, discogs, musicbrainz, deezer, refresh=refresh, mem=mem
            )
            sub = cache.subgenre(genre_key(normalize_artist(artist)), genre) if genre else ""
            if genre and audio is not None:
                heard = audio_veto(genre, audio.families_for(path))
                if heard and not artist_agrees(genre, heard, artist_siblings(path)):
                    heard = ""
                if heard:
                    genre, sub, source = heard, "", source + "+audio"
            want = [genre] + ([sub] if sub and sub != genre else [])
            if not genre:
                skipped += 1
            # Already exactly the curated tags — never rewrite (NFS saves are expensive).
            elif genres == want:
                skipped += 1
            elif dry_run:
                print(f"DRY {path}: {genres!r} -> {want!r} ({source}, artist={artist})")
                wrote += 1
            elif write_genre(path, genre, sub):
                wrote += 1
                print(f"OK  {path.name}: {genres!r} -> {want!r} [{source}] ({artist})")
            else:
                failed += 1
        if i % 100 == 0 or i == total:
            print(
                f"progress {i}/{total} wrote={wrote} skipped={skipped} failed={failed} "
                f"artists_cached={len(mem)}",
                flush=True,
            )
    return wrote, skipped, failed


def default_cache_path() -> Path:
    db = os.environ.get("DROME_DB_PATH", "")
    if db:
        return Path(db).resolve().parent / "genre_cache.sqlite"
    return Path(os.environ.get("HOME", "/tmp")) / ".drome" / "genre_cache.sqlite"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--music-dir", default=os.environ.get("DROME_MUSIC_DIR", "/music"))
    ap.add_argument("--cache-dir", default="", help="Directory or sqlite file for genre cache")
    ap.add_argument("--artist", default="", help="Lookup/tag for one artist name")
    ap.add_argument("--path", action="append", default=[], help="Audio file to tag (repeatable)")
    ap.add_argument("--all", action="store_true", help="Backfill every audio file under music-dir")
    ap.add_argument("--since-epoch", type=float, default=0, help="Only files mtime >= epoch")
    ap.add_argument(
        "--force",
        action="store_true",
        help="Overwrite GENRE even when it already matches the curated value",
    )
    ap.add_argument(
        "--refresh-cache",
        action="store_true",
        help="Re-query Discogs/MusicBrainz/Deezer instead of using the sqlite cache",
    )
    ap.add_argument(
        "--rescore-cache",
        action="store_true",
        help="Re-pick cached artists' genres from stored counts (no API calls), then exit "
        "unless --all/--path/--artist is also given",
    )
    ap.add_argument(
        "--models-dir",
        default=os.environ.get("DROME_AUDIO_MODELS_DIR", "/usr/local/share/drome/essentia-models"),
        help="Essentia models (the Discogs-400 genre head enables the audio check)",
    )
    ap.add_argument(
        "--no-audio",
        action="store_true",
        default=os.environ.get("DROME_GENRE_AUDIO", "true").lower() in ("0", "false", "no"),
        help="Skip the audio check that overrules clearly wrong artist genres",
    )
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--lookup-only", action="store_true", help="Print genre for --artist and exit")
    args = ap.parse_args(argv)

    music_dir = Path(args.music_dir)
    cache_path = Path(args.cache_dir) if args.cache_dir else default_cache_path()
    if cache_path.suffix != ".sqlite":
        cache_path = cache_path / "genre_cache.sqlite"
    cache = GenreCache(cache_path)

    if args.rescore_cache:
        changes = cache.rescore(dry_run=args.dry_run)
        for key, old, new in changes:
            print(f"rescore {key}: {old or '-'} -> {new}")
        print(f"rescored: {len(changes)} artist genre(s) changed")
        if not (args.all or args.path or args.artist or args.since_epoch > 0):
            return 0

    if args.lookup_only or (args.artist and not args.path and not args.all and args.since_epoch <= 0):
        if not args.artist:
            print("need --artist", file=sys.stderr)
            return 2
        discogs = RateLimitedClient(1.2)
        musicbrainz = RateLimitedClient(1.15)
        deezer = RateLimitedClient(0.35)
        genre, source = lookup_genre(
            args.artist,
            cache,
            discogs,
            musicbrainz,
            deezer,
            refresh=args.refresh_cache,
        )
        print(json.dumps({"artist": args.artist, "genre": genre, "source": source}))
        return 0 if genre else 1

    paths: list[Path] = []
    if args.path:
        paths = [Path(p) for p in args.path]
    elif args.all or args.since_epoch > 0:
        since = args.since_epoch if args.since_epoch > 0 else None
        print(f"scanning {music_dir} …", flush=True)
        paths = list(iter_audio(music_dir, since))
        print(f"found {len(paths)} audio files", flush=True)
        if args.artist:
            want = genre_key(normalize_artist(args.artist))
            paths = [p for p in paths if genre_key(resolve_artist(p, music_dir)) == want]
    elif args.artist:
        # Tag every file under music-dir whose resolved artist matches.
        want = genre_key(normalize_artist(args.artist))
        for p in iter_audio(music_dir):
            if genre_key(resolve_artist(p, music_dir)) == want:
                paths.append(p)
    else:
        ap.print_help()
        return 2

    wrote, skipped, failed = process_files(
        paths,
        music_dir,
        cache,
        force=args.force,
        dry_run=args.dry_run,
        refresh=args.refresh_cache,
        audio=None if args.no_audio else AudioGenre(cache, Path(args.models_dir)),
    )
    print(f"done wrote={wrote} skipped={skipped} failed={failed} files={len(paths)}")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
