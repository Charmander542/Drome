#!/usr/bin/env python3
"""Apply Spotify wishlist metadata to freshly downloaded audio files.

Navidrome groups albums by Album Artist + Album (+ UPC / MusicBrainz album id).
Guest features belong on the track Artist tag only — never in Album Artist or
the on-disk folder path.

Layout:  {primary_artist}/{album}/{NN} - {title}.ext
Tags:    albumartist=primary, artist=may include features, shared album/upc/mbid
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
from collections import Counter
from pathlib import Path

from mutagen import File as MutagenFile
from mutagen.mp4 import MP4

AUDIO_EXTS = {".flac", ".m4a", ".mp3", ".ogg", ".opus", ".wav", ".aiff"}
# Hand-kept custom cuts (different title/artist credits than the stock album
# track). Never unlink these during duplicate collapse / guest-folder merges.
PROTECTED_AUDIO_MARKERS = (
    "father stretch my hands og",
    # Genius/Rap Boulevard mashup (Pt.1–3 w/ Kendrick) — distinct from album cuts.
    "father stretch my hands part. 1, part. 2",
    "father stretch my hands parts 1-3",
)

GARBAGE_TITLE = re.compile(
    r"^(?:\[[0-9a-fA-F]{5,}\]|B0[0-9A-Z]{8,}|[0-9a-fA-F]{6,}|\{[^}]*\})$"
)


def is_protected_audio(path: Path) -> bool:
    name = path.name.lower()
    stem = path.stem.lower()
    return any(marker in name or marker in stem for marker in PROTECTED_AUDIO_MARKERS)
FEAT_SPLIT = re.compile(
    r"\s+(?:feat\.?|ft\.?|featuring|with)\s+", re.IGNORECASE
)
GUEST_JOIN = re.compile(r",\s+")
YEAR_SUFFIX = re.compile(r"\s*[\(\[]?(?:19|20)\d{2}[\)\]]?\s*$")
# Edition/version suffixes that otherwise create a second "Starboy" album.
EDITION_SUFFIX = re.compile(
    r"""
    \s*[\(\[]?\s*(?:
        deluxe(?:\s+edition)? |
        expanded(?:\s+edition)? |
        (?:super\s+)?deluxe |
        bonus\s+track\s+version |
        digital\s+(?:deluxe|version) |
        remaster(?:ed)?(?:\s+edition)? |
        anniversary(?:\s+edition)? |
        explicit\s+version |
        clean\s+version |
        extended\s+edition
    )\s*[\)\]]?\s*$
    """,
    re.IGNORECASE | re.VERBOSE,
)
# Band-name continuations after a comma — not Spotify guest credits.
BAND_COMMA_CONTINUATION = re.compile(
    r"^(New|Old|Young|Little|Big)\s+\S+", re.IGNORECASE
)


def looks_garbage(value: str | None) -> bool:
    if not value:
        return True
    s = value.strip()
    if len(s) < 2:
        return True
    if GARBAGE_TITLE.match(s):
        return True
    if " " not in s and re.fullmatch(r"[0-9A-Za-z._-]{6,16}", s):
        hexish = sum(c.isdigit() or c in "abcdefABCDEF" for c in s)
        if hexish >= len(s) * 0.6:
            return True
    return False


PLACEHOLDER_META = {
    "unknown",
    "unknown album",
    "unknown artist",
    "untitled",
    "n/a",
    "none",
    "null",
}


def is_placeholder(value: str | None) -> bool:
    if looks_garbage(value):
        return True
    return value.strip().lower() in PLACEHOLDER_META


def normalize_name(value: str | None) -> str:
    s = (value or "").lower()
    s = re.sub(r"\([^)]*\)|\[[^\]]*\]", " ", s)
    s = re.sub(r"[^a-z0-9]+", " ", s)
    return " ".join(s.split())


def name_score(got: str | None, want: str | None) -> float:
    g, w = normalize_name(got), normalize_name(want)
    if not w:
        return 0.0
    if g == w:
        return 1.0
    if g and (g in w or w in g):
        return 0.8
    wt, gt = set(w.split()), set(g.split())
    if not wt or not gt:
        return 0.0
    return len(wt & gt) / len(wt)


def sanitize_path(name: str) -> str:
    name = name.strip() or "Unknown"
    for ch in '<>:"/\\|?*':
        name = name.replace(ch, "_")
    name = name.rstrip(" .")
    return name[:180] or "Unknown"


def is_guest_join(name: str) -> bool:
    """True for Spotify-style multi-artist joins ('Lil Wayne, JAY-Z'), false for
    single artists that happen to contain a comma ('Tyler, The Creator',
    'Earth, Wind & Fire', 'Black Country, New Road')."""
    s = (name or "").strip()
    segs = GUEST_JOIN.split(s)
    if len(segs) < 2:
        return False
    rest = ", ".join(segs[1:])
    if "&" in rest or re.search(r"\band\b", rest, re.I):
        return False
    second = segs[1].strip()
    if re.match(r"^(The|A)\s+\S+", second, re.I):
        return False
    if BAND_COMMA_CONTINUATION.match(second):
        return False
    return True


def primary_artist(name: str) -> str:
    """Primary / album artist only. Strip feat./ft. credits; peel Spotify
    guest joins; keep band names with internal commas."""
    s = (name or "").strip()
    if not s:
        return "Unknown Artist"
    parts = FEAT_SPLIT.split(s, maxsplit=1)
    s = parts[0].strip()
    if is_guest_join(s):
        return GUEST_JOIN.split(s, maxsplit=1)[0].strip() or s
    return s


def normalize_album_name(album: str) -> str:
    """Collapse year/edition path noise so sibling folders merge.

    'Starboy' and 'Starboy (Deluxe)' must share one identity so Mornye's
    deluxe download cannot leave a second album beside the standard release.
    """
    a = YEAR_SUFFIX.sub("", album or "").strip()
    a = EDITION_SUFFIX.sub("", a).strip().lower()
    return re.sub(r"\s+", " ", a)


def normalize_album_key(artist: str, album: str) -> str:
    return f"{primary_artist(artist).strip().lower()}|{normalize_album_name(album)}"


def title_key(path: Path) -> str:
    stem = path.stem
    m = re.match(r"^\d+\s*[-.]\s*(.+)$", stem)
    title = (m.group(1) if m else stem).strip()
    # Feat. suffixes must not keep two copies of the same recording.
    title = FEAT_SPLIT.split(title, maxsplit=1)[0].strip()
    return title.lower()


def easy_get(audio, key: str) -> str:
    if audio is None:
        return ""
    try:
        val = audio.get(key)
        if not val:
            return ""
        return str(val[0]).strip()
    except Exception:
        return ""


def easy_get_all(audio, key: str) -> list[str]:
    if audio is None:
        return []
    try:
        val = audio.get(key)
        if not val:
            return []
        return [str(v).strip() for v in val if str(v).strip()]
    except Exception:
        return []


def read_title(audio) -> str:
    if audio is None:
        return ""
    if isinstance(audio, MP4):
        return (audio.tags.get("\xa9nam") or [""])[0] if audio.tags else ""
    for key in ("title", "TITLE", "TIT2"):
        if key in audio:
            val = audio[key]
            return str(val[0]) if val else ""
    return ""


# Mornye/provider release fields that differ per track and split one folder
# into multiple Navidrome albums (seen with Starboy date=2023 vs 2016).
RELEASE_SPLITTER_KEYS = (
    "catalognumber",
    "asin",
    "musicbrainz_releasegroupid",
    "musicbrainz_releasetrackid",
    "musicbrainz_albumartistid",
    "media",
    "packaging",
    "releasestatus",
    "releasecountry",
    "releasetype",
    "releasequality",
    "organization",
    "label",
    "publisher",
    "originaldate",
    "originalyear",
    "releasedate",
    "disambiguation",
    "itunesadvisory",
    "barcode",  # kept via upc when we write; raw barcode alone still splits
)


def drop_splitter_tags(audio) -> None:
    """Strip provider release-identity tags that split one album in Navidrome."""
    for key in RELEASE_SPLITTER_KEYS:
        try:
            if key in audio:
                del audio[key]
        except Exception:
            pass


def _year_from_tag(val: str) -> str:
    m = re.search(r"(19|20)\d{2}", val or "")
    return m.group(0) if m else ""


def folder_release_year(folder: Path, preferred: str = "") -> str:
    """Pick one album year for every track in the folder."""
    pref = _year_from_tag(preferred)
    if pref:
        return pref
    years: Counter[str] = Counter()
    scored: list[tuple[int, str]] = []  # (tracktotal, year)
    for path in folder.iterdir():
        if path.suffix.lower() not in AUDIO_EXTS:
            continue
        try:
            audio = MutagenFile(path, easy=True)
        except Exception:
            continue
        year = _year_from_tag(easy_get(audio, "date") or easy_get(audio, "year"))
        if not year:
            year = _year_from_tag(
                easy_get(audio, "originaldate") or easy_get(audio, "originalyear")
            )
        if year:
            years[year] += 1
            total = 0
            raw = easy_get(audio, "tracktotal") or easy_get(audio, "totaltracks")
            try:
                total = int(str(raw).split("/")[0])
            except ValueError:
                total = 0
            scored.append((total, year))
    if not years:
        return ""
    # Prefer year from the fullest release (tracktotal), then majority vote.
    if scored:
        scored.sort(key=lambda row: (row[0], -int(row[1])), reverse=True)
        if scored[0][0] > 1:
            return scored[0][1]
    return years.most_common(1)[0][0]


def folder_track_total(folder: Path) -> int:
    n = sum(
        1
        for path in folder.iterdir()
        if path.is_file() and path.suffix.lower() in AUDIO_EXTS
    )
    best = n
    for path in folder.iterdir():
        if path.suffix.lower() not in AUDIO_EXTS:
            continue
        try:
            audio = MutagenFile(path, easy=True)
            raw = easy_get(audio, "tracktotal") or easy_get(audio, "totaltracks")
            total = int(str(raw).split("/")[0])
            if total > best:
                best = total
        except Exception:
            continue
    return best


def write_tags(
    path: Path,
    *,
    title: str,
    artist: str | list[str],
    album_artist: str,
    album: str,
    trackno: int | None,
    upc: str,
    mbid: str,
    isrc: str = "",
) -> None:
    audio = MutagenFile(path, easy=True)
    if audio is None:
        raise RuntimeError(f"unsupported audio: {path}")

    if title:
        audio["title"] = [title]

    if isinstance(artist, list):
        arts = [a for a in artist if a]
    else:
        arts = [artist] if artist else []
    if arts:
        audio["artist"] = arts

    if album_artist and not is_placeholder(album_artist):
        try:
            audio["albumartist"] = [album_artist]
        except Exception:
            pass
        # Never leave a stale "Various Artists" sort on a single-artist album.
        try:
            sort_val = easy_get(audio, "albumartistsort")
            if not sort_val or sort_val.lower() in {"various artists", "various"}:
                audio["albumartistsort"] = [album_artist]
        except Exception:
            pass

    if album and not is_placeholder(album):
        audio["album"] = [album]

    drop_splitter_tags(audio)
    # Per-track Mornye comments/URLs keep Navidrome from collapsing albums.
    for key in ("description", "comment", "url"):
        try:
            if key in audio:
                del audio[key]
        except Exception:
            pass

    if trackno and trackno > 0:
        try:
            audio["tracknumber"] = [str(trackno)]
        except Exception:
            pass

    if upc:
        for key in ("upc", "barcode"):
            try:
                audio[key] = [upc]
            except Exception:
                pass

    if isrc:
        try:
            audio["isrc"] = [isrc]
        except Exception:
            pass

    if mbid:
        try:
            audio["musicbrainz_albumid"] = [mbid]
        except Exception:
            pass
    else:
        # Drop conflicting per-track MBIDs so Navidrome doesn't split the album.
        try:
            if "musicbrainz_albumid" in audio:
                del audio["musicbrainz_albumid"]
        except Exception:
            pass

    audio.save()


def target_path(
    music_dir: Path,
    album_artist: str,
    album: str,
    title: str,
    trackno: int | None,
    ext: str,
) -> Path:
    folder = (
        music_dir
        / sanitize_path(album_artist or "Unknown Artist")
        / sanitize_path(album or "Unknown Album")
    )
    folder.mkdir(parents=True, exist_ok=True)
    if trackno and trackno > 0:
        base = f"{trackno:02d} - {sanitize_path(title)}"
    else:
        base = sanitize_path(title)
    return folder / f"{base}{ext}"


def move_replace(source: Path, dest: Path, music_dir: Path) -> Path:
    """Move source → dest. Same album+title under primary artist replaces the
    existing file — never create a second folder/file set for guests."""
    dest.parent.mkdir(parents=True, exist_ok=True)

    def title_key(p: Path) -> str:
        stem = p.stem
        m = re.match(r"^\d+\s*[-.]\s*(.+)$", stem)
        return (m.group(1) if m else stem).strip().lower()

    try:
        if dest.exists() and dest.resolve() != source.resolve():
            if title_key(dest) == title_key(source):
                if is_protected_audio(dest):
                    # Hand-kept custom cut already on disk — never overwrite it.
                    source.unlink(missing_ok=True)
                    return dest
                dest.unlink(missing_ok=True)
            else:
                # Different track already at this exact path — keep both.
                n = 2
                stem, ext = dest.stem, dest.suffix
                while dest.exists():
                    dest = dest.parent / f"{stem} ({n}){ext}"
                    n += 1
        # Also drop any other file in the destination album folder with the
        # same title (e.g. guest-folder move left a differently numbered copy).
        if dest.parent.is_dir():
            key = title_key(source)
            for other in dest.parent.iterdir():
                if not other.is_file() or other.suffix.lower() not in AUDIO_EXTS:
                    continue
                try:
                    if other.resolve() == source.resolve():
                        continue
                    if title_key(other) == key and other.name != dest.name:
                        if is_protected_audio(other):
                            continue
                        other.unlink(missing_ok=True)
                except OSError:
                    continue
    except OSError:
        pass

    shutil.move(str(source), str(dest))
    for parent in source.parents:
        if parent == music_dir or not parent.is_relative_to(music_dir):
            break
        try:
            parent.rmdir()
        except OSError:
            break
    return dest


def folder_identity(folder: Path) -> tuple[str, str, str]:
    """Reuse albumartist / UPC / MBID already on disk so new tracks merge."""
    if not folder.is_dir():
        return "", "", ""
    artists: Counter[str] = Counter()
    upcs: Counter[str] = Counter()
    mbids: Counter[str] = Counter()
    for path in folder.iterdir():
        if path.suffix.lower() not in AUDIO_EXTS:
            continue
        try:
            audio = MutagenFile(path, easy=True)
        except Exception:
            continue
        aa = easy_get(audio, "albumartist")
        if aa:
            artists[aa] += 1
        for key in ("upc", "barcode"):
            v = easy_get(audio, key)
            if v:
                upcs[v] += 1
        v = easy_get(audio, "musicbrainz_albumid")
        if v:
            mbids[v] += 1
    album_artist = artists.most_common(1)[0][0] if artists else ""
    upc = upcs.most_common(1)[0][0] if upcs else ""
    mbid = mbids.most_common(1)[0][0] if len(mbids) == 1 else ""
    return album_artist, upc, mbid


def unify_album_folder(
    folder: Path,
    *,
    album_artist: str,
    album: str,
    upc: str,
    mbid: str,
    year: str = "",
) -> None:
    """Force every file in the album folder onto one Navidrome album identity.

    Navidrome splits same-folder tracks when date/tracktotal/label/release
    tags disagree (Starboy landed as two albums: date 2023+tracktotal 2 vs
    date 2016+tracktotal 18). Strip provider release junk and stamp one year
    + tracktotal across the folder.
    """
    if not folder.is_dir():
        return
    canon_year = folder_release_year(folder, year)
    canon_total = folder_track_total(folder)
    for path in folder.iterdir():
        if path.suffix.lower() not in AUDIO_EXTS:
            continue
        try:
            audio = MutagenFile(path, easy=True)
            if audio is None:
                continue
            drop_splitter_tags(audio)
            if album_artist and not is_placeholder(album_artist):
                try:
                    audio["albumartist"] = [album_artist]
                except Exception:
                    pass
            if album and not is_placeholder(album):
                audio["album"] = [album]
            if upc:
                for key in ("upc", "barcode"):
                    try:
                        audio[key] = [upc]
                    except Exception:
                        pass
            try:
                if mbid:
                    audio["musicbrainz_albumid"] = [mbid]
                elif "musicbrainz_albumid" in audio:
                    # Conflicting per-track MBIDs split one album in Navidrome.
                    del audio["musicbrainz_albumid"]
            except Exception:
                pass
            if canon_year:
                try:
                    audio["date"] = [canon_year]
                except Exception:
                    pass
                try:
                    if "year" in audio:
                        audio["year"] = [canon_year]
                except Exception:
                    pass
            if canon_total > 0:
                try:
                    audio["tracktotal"] = [str(canon_total)]
                except Exception:
                    pass
            # Provider comments embed per-track Spotify URLs and split identity.
            for key in ("description", "comment", "url"):
                try:
                    if key in audio:
                        del audio[key]
                except Exception:
                    pass
            audio.save()
        except Exception:
            continue


def merge_sibling_album_folders(music_dir: Path, primary: str, album: str) -> list[str]:
    """Pull tracks from guest-join / alternate artist folders into primary/album.

    SpotiFLAC often writes under 'Drake, Wizkid, Kyla/Album' while retag moves
    new files into 'Drake/Album'. Without a live merge, Navidrome keeps both
    until the daily cleanup job.
    """
    actions: list[str] = []
    if is_placeholder(primary) or is_placeholder(album):
        return actions
    keep = music_dir / sanitize_path(primary) / sanitize_path(album)
    if not keep.is_dir():
        return actions
    want_key = normalize_album_key(primary, album)
    for artist_dir in music_dir.iterdir():
        if not artist_dir.is_dir() or artist_dir.name.startswith("."):
            continue
        for album_dir in artist_dir.iterdir():
            if not album_dir.is_dir():
                continue
            try:
                if album_dir.resolve() == keep.resolve():
                    continue
            except OSError:
                continue
            if normalize_album_name(album_dir.name) != normalize_album_name(album):
                continue
            folder_primary = primary_artist(artist_dir.name)
            if normalize_album_key(folder_primary, album_dir.name) != want_key:
                continue
            for src in list(album_dir.iterdir()):
                if not src.is_file() or src.suffix.lower() not in AUDIO_EXTS:
                    continue
                dest = keep / src.name
                key = title_key(src)
                if dest.exists():
                    try:
                        if is_protected_audio(dest):
                            actions.append(f"KEEP protected {dest} (skip drop {src})")
                            src.unlink(missing_ok=True)
                            continue
                        if is_protected_audio(src):
                            actions.append(f"KEEP protected {src} (replace {dest})")
                            dest.unlink(missing_ok=True)
                        elif dest.stat().st_size >= src.stat().st_size:
                            actions.append(f"DROP duplicate {src} (keeping {dest})")
                            src.unlink(missing_ok=True)
                            continue
                        else:
                            dest.unlink(missing_ok=True)
                    except OSError:
                        continue
                else:
                    # Same title under a different filename — prefer the keep copy.
                    collision = False
                    for existing in keep.iterdir():
                        if existing.is_file() and title_key(existing) == key:
                            try:
                                if is_protected_audio(existing):
                                    actions.append(
                                        f"KEEP protected {existing} (skip drop {src})"
                                    )
                                    src.unlink(missing_ok=True)
                                    collision = True
                                    break
                                if is_protected_audio(src):
                                    actions.append(
                                        f"KEEP protected {src} (replace {existing})"
                                    )
                                    existing.unlink(missing_ok=True)
                                    dest = keep / src.name
                                    break
                                if existing.stat().st_size >= src.stat().st_size:
                                    actions.append(
                                        f"DROP duplicate {src} (keeping {existing})"
                                    )
                                    src.unlink(missing_ok=True)
                                    collision = True
                                    break
                                existing.unlink(missing_ok=True)
                                dest = keep / src.name
                            except OSError:
                                collision = True
                                break
                    if collision:
                        continue
                try:
                    shutil.move(str(src), str(dest))
                    actions.append(f"MERGE {src} -> {dest}")
                except OSError as err:
                    actions.append(f"MERGE failed {src}: {err}")
            for parent in [album_dir, artist_dir]:
                if parent == music_dir or not parent.is_relative_to(music_dir):
                    break
                try:
                    parent.rmdir()
                except OSError:
                    break
    return actions


def process_file(
    path: Path,
    *,
    music_dir: Path,
    kind: str,
    title: str,
    artist: str,
    album_artist: str,
    album: str,
    trackno: int | None,
    upc: str,
    mbid: str,
    dry_run: bool,
    isrc: str = "",
) -> str:
    current_title = ""
    existing_artists: list[str] = []
    existing_album = ""
    existing_aa = ""
    try:
        audio = MutagenFile(path, easy=True)
        current_title = read_title(MutagenFile(path)) if audio is None else easy_get(audio, "title") or read_title(audio)
        existing_artists = easy_get_all(audio, "artist")
        existing_album = easy_get(audio, "album")
        existing_aa = easy_get(audio, "albumartist")
    except Exception:
        current_title = path.stem

    if kind == "track":
        if title and current_title and not looks_garbage(current_title):
            if name_score(current_title, title) < 0.45:
                raise RuntimeError(
                    f"refusing to retag {path.name!r} titled {current_title!r} as {title!r}"
                )
        new_title = title or current_title or path.stem
    else:
        new_title = title if looks_garbage(current_title) and title else (current_title or title or path.stem)
        if looks_garbage(new_title) and title:
            new_title = title

    if kind == "playlist":
        # Keep each file's own album/title — the wishlist row is the playlist, not an album.
        new_title = current_title or path.stem
        new_album = existing_album if not is_placeholder(existing_album) else ""
        if is_placeholder(new_album):
            parent = path.parent.name
            new_album = parent if not is_placeholder(parent) else ""
        primary = primary_artist(existing_aa or (existing_artists[0] if existing_artists else "") or artist)
        if is_placeholder(primary):
            primary = primary_artist(artist) if artist else ""
    else:
        primary = primary_artist(album_artist) if album_artist else primary_artist(artist)
        new_album = album if not is_placeholder(album) else ""
        if is_placeholder(new_album) and not is_placeholder(existing_album):
            new_album = existing_album
        if is_placeholder(new_album) and kind == "album" and not is_placeholder(title):
            new_album = title
        if is_placeholder(new_album):
            parent = path.parent.name
            if not is_placeholder(parent):
                new_album = parent
    if is_placeholder(primary):
        primary = existing_aa if not is_placeholder(existing_aa) else (
            existing_artists[0] if existing_artists and not is_placeholder(existing_artists[0]) else primary_artist(artist)
        )
    new_album = " ".join((new_album or "").split())

    dest = target_path(
        music_dir, primary, new_album, new_title, trackno, path.suffix.lower()
    )
    inherited_aa, inherited_upc, inherited_mbid = folder_identity(dest.parent)
    if inherited_aa:
        primary = inherited_aa
        dest = target_path(
            music_dir, primary, new_album, new_title, trackno, path.suffix.lower()
        )
    if inherited_upc:
        upc = inherited_upc
    if inherited_mbid:
        mbid = inherited_mbid
    elif kind == "track":
        mbid = ""

    # Track artist may include features. Prefer embedded multi-artist tags on
    # album downloads; for single-track wishlist jobs use the Spotify string.
    if kind == "track":
        track_artist: str | list[str] = artist or primary
    else:
        track_artist = existing_artists if existing_artists else (artist or primary)
    action = f"{path} -> {dest} (albumartist={primary!r})"
    if dry_run:
        return action

    write_tags(
        path,
        title=new_title,
        artist=track_artist,
        album_artist=primary,
        album=new_album,
        trackno=trackno,
        upc=upc,
        mbid=mbid,
        isrc=isrc,
    )
    if path.resolve() != dest.resolve():
        dest = move_replace(path, dest, music_dir)
        write_tags(
            dest,
            title=new_title,
            artist=track_artist,
            album_artist=primary,
            album=new_album,
            trackno=trackno,
            upc=upc,
            mbid=mbid,
            isrc=isrc,
        )
    # Wishlist expands albums into per-track jobs — unify on every track write
    # so mid-album tag splits don't wait for the daily cleaner.
    if kind in ("album", "track") and not is_placeholder(new_album):
        unify_album_folder(
            dest.parent, album_artist=primary, album=new_album, upc=upc, mbid=mbid
        )
        merges = merge_sibling_album_folders(music_dir, primary, new_album)
        if merges:
            action = action + " | " + "; ".join(merges[:6])
    return action


def canonical_ids(files: list[Path], preferred_upc: str) -> tuple[str, str]:
    """Pick one UPC + MusicBrainz album id for the whole album batch."""
    upcs: Counter[str] = Counter()
    mbids: Counter[str] = Counter()
    for path in files:
        try:
            audio = MutagenFile(path, easy=True)
        except Exception:
            continue
        for key in ("upc", "barcode"):
            v = easy_get(audio, key)
            if v:
                upcs[v] += 1
        v = easy_get(audio, "musicbrainz_albumid")
        if v:
            mbids[v] += 1
    upc = preferred_upc.strip() if preferred_upc else ""
    if not upc and upcs:
        upc = upcs.most_common(1)[0][0]
    mbid = mbids.most_common(1)[0][0] if mbids else ""
    # If multiple MBIDs fight, drop them so Navidrome groups by albumartist+album+upc.
    if len(mbids) > 1:
        mbid = ""
    return upc, mbid


def select_track_files(files: list[Path], title: str, artist: str) -> list[Path]:
    """Pick the download that matches the wishlist track, not merely the newest file."""
    if len(files) <= 1:
        return files
    ranked: list[tuple[float, float, Path, str]] = []
    for path in files:
        try:
            audio = MutagenFile(path, easy=True)
            got_title = easy_get(audio, "title") or path.stem
            got_artist = easy_get(audio, "artist")
            mtime = path.stat().st_mtime
        except OSError:
            continue
        except Exception:
            got_title, got_artist, mtime = path.stem, "", path.stat().st_mtime
        score = name_score(got_title, title)
        if artist:
            score += 0.2 * name_score(got_artist, artist)
        if looks_garbage(got_title):
            score += 0.25
        ranked.append((score, mtime, path, got_title))
    if not ranked:
        return files
    ranked.sort(key=lambda row: (row[0], row[1]), reverse=True)
    best_score, _, best, best_title = ranked[0]
    if title and best_score < 0.45 and not looks_garbage(best_title):
        fresh = [row for row in ranked if looks_garbage(row[3])]
        if fresh:
            fresh.sort(key=lambda row: row[1], reverse=True)
            return [fresh[0][2]]
        raise RuntimeError(
            f"downloaded file {best.name!r} is titled {best_title!r}, not {title!r}"
        )
    return [best]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--music-dir", required=True)
    ap.add_argument("--kind", choices=("track", "album", "playlist"), required=True)
    ap.add_argument("--title", default="")
    ap.add_argument("--artist", default="", help="Track artists; may include features")
    ap.add_argument("--album-artist", default="", help="Primary only — used for path + albumartist tag")
    ap.add_argument("--album", default="")
    ap.add_argument("--upc", default="", help="Album UPC/barcode shared across all tracks")
    ap.add_argument("--isrc", default="", help="Recording ISRC for identity / tags")
    ap.add_argument("--since-epoch", type=float, required=True, help="Only touch files mtime >= this")
    ap.add_argument("--files-json", default="", help="Optional explicit file list JSON array")
    ap.add_argument("--dry-run", action="store_true")
    # Ignore unknown flags so a newer companion binary cannot crash retag
    # (the Mama's Boy incident: Go passed --isrc before Python accepted it).
    args, unknown = ap.parse_known_args()
    if unknown:
        print(f"retag: ignoring unknown args: {unknown}", file=sys.stderr)

    music_dir = Path(args.music_dir)
    if not music_dir.is_dir():
        print(f"music dir missing: {music_dir}", file=sys.stderr)
        return 2

    files: list[Path] = []
    if args.files_json:
        for raw in json.loads(args.files_json):
            p = Path(raw)
            if p.is_file():
                files.append(p)
    else:
        since = args.since_epoch - 2.0
        for p in music_dir.rglob("*"):
            if p.suffix.lower() not in AUDIO_EXTS or not p.is_file():
                continue
            try:
                if p.stat().st_mtime >= since:
                    files.append(p)
            except OSError:
                continue

    if not files:
        print("no recent audio files to retag", file=sys.stderr)
        return 3

    if args.kind == "track" and not args.files_json and len(files) > 1:
        files = select_track_files(files, args.title, args.artist)

    files.sort(key=lambda p: p.name.lower())
    upc, mbid = canonical_ids(files, args.upc)
    album_artist = args.album_artist or primary_artist(args.artist)
    # Single-track wishlist jobs must not keep provider MusicBrainz album IDs —
    # those differ per file and make Navidrome create a new album every time.
    if args.kind == "track":
        mbid = ""
    if args.kind == "playlist":
        # Mixed albums in one job — don't share one identity across files.
        upc, mbid, album_artist = "", "", ""

    results = []
    for i, path in enumerate(files, start=1):
        trackno = i if args.kind == "album" and len(files) > 1 else (1 if args.kind == "track" else None)
        # Prefer track number already in the filename ("02 - Title").
        m = re.match(r"^(\d+)\s*[-.]\s*", path.stem)
        if m:
            trackno = int(m.group(1))
        title = args.title if args.kind == "track" else ""
        album = args.album or (args.title if args.kind == "album" else "")
        results.append(
            process_file(
                path,
                music_dir=music_dir,
                kind=args.kind,
                title=title,
                artist=args.artist,
                album_artist=album_artist,
                album=album,
                trackno=trackno,
                upc=upc,
                mbid=mbid,
                dry_run=args.dry_run,
                isrc=args.isrc if args.kind == "track" else "",
            )
        )

    print(json.dumps({"count": len(results), "albumArtist": album_artist, "upc": upc, "files": results}, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
