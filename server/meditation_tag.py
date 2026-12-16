#!/usr/bin/env python3
"""Tag a Meditation folder so Navidrome / Drome see packs and sessions.

Layout (like the Audiobooks library):

    Meditation/<Category>/<Pack>/<files>     e.g. SLEEP/Temple Rain/...
    Meditation/<Pack>/<files>

Each pack folder becomes an album; the category ("MEDITATE", "SLEEP") sets
the genre and the artist line. Titles come from the file names, including
the export style "<Pack>-untitled-<ms>min[-SC-830-VOICE]-<id>.mp3":

* VOICE / AMBIENCE / MUSIC… markers become "<Pack> (Voice)" and
  "<Pack> (Ambience)", which Drome pairs into one layered session. A pack
  with no voice (or nothing but voices) has nothing to layer, so its marked
  files are named like unmarked ones.
* A pack that has every session in several lengths (10 / 15 / 20 min)
  becomes "Session N · 10 min", "Session N · 15 min", …
* Otherwise one length per file: "<Pack> · 1 hr", "<Pack> · 8 hr".

Files that already carry an album tag the helper didn't write are left
alone. Its own tags are marked (TXXX DROME_AUTOTAG) and recomputed, so new
files dropped into a pack renumber cleanly. Only changed files are written.

Usage: meditation_tag.py <root> [--dry-run]
Prints JSON: {"files": N, "tagged": N, "skipped": N, "errors": [...]}.
"""

import json
import os
import re
import sys

from mutagen import File as MutagenFile
from mutagen.easyid3 import EasyID3
from mutagen.easymp4 import EasyMP4

AUDIO_EXT = {".mp3", ".m4a", ".m4b", ".aac", ".flac", ".ogg", ".opus", ".wav"}
MARK = "dromeautotag"
EasyID3.RegisterTXXXKey(MARK, "DROME_AUTOTAG")
try:
    EasyMP4.RegisterFreeformKey(MARK, "DROME_AUTOTAG", mean="com.drome")
except Exception:  # older mutagen
    pass

EXPORT_RE = re.compile(
    r"^(?P<pack>.+?)-untitled-(?P<num>\d+)min(?:-(?P<extra>.*?))?-(?P<id>\d+)$",
    re.IGNORECASE,
)
ROLE_WORDS = {
    "voice": "Voice", "vocal": "Voice", "vocals": "Voice", "guided": "Voice",
    "narration": "Voice", "spoken": "Voice",
    "ambience": "Ambience", "ambiance": "Ambience", "ambient": "Ambience",
    "background": "Background", "music": "Music", "instrumental": "Music",
    "soundscape": "Soundscape",
    "mixed": "Mixed", "mix": "Mixed",
}
# Roles that play under a voice.
BED_ROLES = {"Ambience", "Background", "Music", "Soundscape"}


def category_genre(category):
    if not category:
        return "Meditation"
    lower = category.lower()
    if "sleep" in lower:
        return "Sleep"
    if "meditat" in lower:
        return "Meditation"
    return category.strip().title()


def nice_name(name):
    name = name.strip()
    return name.title() if name.isupper() else name


def length_label(seconds):
    minutes = seconds / 60.0
    if minutes >= 55:
        hours = round(minutes / 30.0) / 2.0
        return ("%g hr" % hours) if hours else "1 hr"
    if minutes >= 10:
        return "%d min" % (int(minutes // 5) * 5)
    return "%d min" % max(1, round(minutes))


def bucket(seconds):
    """Length class used to spot 'same session, several lengths' packs."""
    minutes = seconds / 60.0
    if minutes >= 55:
        return int(round(minutes / 30.0))  * 1000
    if minutes >= 10:
        return int(minutes // 5) * 5
    return int(round(minutes))


def parse_file(stem):
    """→ (sort_key, role or None, fallback title)."""
    m = EXPORT_RE.match(stem)
    if m:
        role = None
        for token in re.split(r"[-_\s]+", m.group("extra") or ""):
            role = ROLE_WORDS.get(token.lower(), role)
        return (int(m.group("id")), stem), role, None
    # "Title - Voice" / "Title (Ambience)" style names keep their marker.
    clean = re.sub(r"[_]+", " ", stem).strip()
    return (10**12, clean.lower()), None, clean


def read_tags(path):
    try:
        audio = MutagenFile(path, easy=True)
    except Exception as exc:  # unreadable
        return None, str(exc)
    if audio is None:
        return None, "not an audio file"
    if audio.tags is None:
        try:
            audio.add_tags()
        except Exception:
            pass
    return audio, None


def plan_pack(pack_dir, files, category, errors):
    pack = nice_name(os.path.basename(pack_dir))
    genre = category_genre(category)
    artist = nice_name(category) if category else "Meditation"
    entries = []
    for name in files:
        path = os.path.join(pack_dir, name)
        audio, err = read_tags(path)
        if audio is None:
            errors.append("%s: %s" % (path, err))
            continue
        tags = audio.tags or {}
        own = bool(tags.get(MARK)) if hasattr(tags, "get") else False
        has_album = bool(tags.get("album")) if hasattr(tags, "get") else False
        if has_album and not own:
            continue  # tagged by someone else — leave it
        key, role, fallback = parse_file(os.path.splitext(name)[0])
        length = float(getattr(audio.info, "length", 0) or 0)
        entries.append({"path": path, "audio": audio, "key": key, "role": role,
                        "fallback": fallback, "length": length})
    if not entries:
        return []
    entries.sort(key=lambda e: e["key"])

    # Markers only make layers when the pack has a voice and something to
    # play under it. Sleep sounds exported as "…-AMBIENCE-…" with no voice
    # are plain files, usually one sound in several lengths ("<Pack> · 1 hr",
    # "<Pack> · 8 hr"), not "<Pack> 1 (Ambience)", "<Pack> 2 (Ambience)".
    roles = {e["role"] for e in entries if e["role"]}
    if "Voice" not in roles or not roles & BED_ROLES:
        for e in entries:
            e["role"] = None

    layered = [e for e in entries if e["role"]]
    plain = [e for e in entries if not e["role"]]

    # Voice / ambience layers: "<Pack> (Voice)". Several of one role → number.
    role_counts = {}
    for e in layered:
        role_counts[e["role"]] = role_counts.get(e["role"], 0) + 1
    role_seen = {}
    for e in layered:
        role_seen[e["role"]] = role_seen.get(e["role"], 0) + 1
        base = pack if role_counts[e["role"]] == 1 else "%s %d" % (pack, role_seen[e["role"]])
        e["title"] = "%s (%s)" % (base, e["role"])

    exported = [e for e in plain if e["fallback"] is None]
    named = [e for e in plain if e["fallback"] is not None]
    for e in named:
        e["title"] = e["fallback"]

    buckets = {bucket(e["length"]) for e in exported}
    if len(buckets) >= 2 and len(exported) > len(buckets):
        # Every session in several lengths: group consecutive ids into
        # sessions, starting a new one when a length repeats or the set is full.
        session, current = 0, set()
        for e in exported:
            b = bucket(e["length"])
            if not current or b in current or len(current) >= len(buckets):
                session += 1
                current = set()
            current.add(b)
            e["session"] = session
            e["title"] = "Session %d · %s" % (session, length_label(e["length"]))
        exported.sort(key=lambda e: (e["session"], e["length"]))
    elif len(exported) == 1 and not layered:
        exported[0]["title"] = pack
    else:
        labels = {}
        for e in exported:
            label = length_label(e["length"])
            labels[label] = labels.get(label, 0) + 1
        seen = {}
        for e in exported:
            label = length_label(e["length"])
            seen[label] = seen.get(label, 0) + 1
            suffix = "" if labels[label] == 1 else " %d" % seen[label]
            e["title"] = "%s · %s%s" % (pack, label, suffix)
        exported.sort(key=lambda e: (e["length"], e["key"]))

    ordered = layered + exported + named
    total = len(ordered)
    for i, e in enumerate(ordered, 1):
        e["want"] = {
            "title": e["title"], "album": pack, "artist": artist,
            "albumartist": artist, "genre": genre,
            "tracknumber": "%d/%d" % (i, total), MARK: "1",
        }
    return ordered


def apply(entry, dry_run):
    audio, want = entry["audio"], entry["want"]
    tags = audio.tags
    changed = False
    for key, value in want.items():
        try:
            current = tags.get(key)
        except Exception:
            current = None
        if current != [value]:
            try:
                tags[key] = [value]
                changed = True
            except Exception:
                if key != MARK:
                    raise
    if changed and not dry_run:
        audio.save()
    return changed


def main(argv):
    if len(argv) < 2:
        print("usage: meditation_tag.py <root> [--dry-run]", file=sys.stderr)
        return 2
    root = os.path.abspath(argv[1])
    dry_run = "--dry-run" in argv[2:]
    result = {"files": 0, "tagged": 0, "skipped": 0, "errors": [], "titles": {}}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if not d.startswith("."))
        files = sorted(f for f in filenames
                       if not f.startswith(".") and os.path.splitext(f)[1].lower() in AUDIO_EXT)
        if not files:
            continue
        rel = os.path.relpath(dirpath, root)
        parts = [] if rel == "." else rel.split(os.sep)
        category = parts[0] if len(parts) >= 2 else ""
        result["files"] += len(files)
        planned = plan_pack(dirpath, files, category, result["errors"])
        result["skipped"] += len(files) - len(planned)
        for e in planned:
            try:
                if apply(e, dry_run):
                    result["tagged"] += 1
            except Exception as exc:
                result["errors"].append("%s: %s" % (e["path"], exc))
            if dry_run:
                result["titles"][os.path.relpath(e["path"], root)] = e["want"]["title"]
    if not dry_run:
        result.pop("titles")
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
