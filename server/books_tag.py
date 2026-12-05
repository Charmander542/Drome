#!/usr/bin/env python3
"""Audiobook tag helper for Drome's book importer.

  drome-books-tag inspect FILE...           -> JSON [{"album": .., "albumartist": .., "artist": ..}]
  drome-books-tag tag --album A --author B FILE...
      Sets album/albumartist (and artist when empty), genre=Audiobook and
      track n/N in the given order so Navidrome groups the files as one book.
"""
from __future__ import annotations

import argparse
import json
import sys

from mutagen import File as MutagenFile


def first(tags, key):
    try:
        v = tags.get(key)
    except Exception:
        return ""
    if isinstance(v, list):
        v = v[0] if v else ""
    return str(v or "").strip()


def inspect(paths):
    out = []
    for p in paths:
        try:
            f = MutagenFile(p, easy=True)
        except Exception:
            f = None
        tags = f.tags if f is not None and f.tags is not None else {}
        out.append({
            "album": first(tags, "album"),
            "albumartist": first(tags, "albumartist"),
            "artist": first(tags, "artist"),
        })
    json.dump(out, sys.stdout)


def tag(paths, album, author):
    total = len(paths)
    for i, p in enumerate(paths, 1):
        f = MutagenFile(p, easy=True)
        if f is None:
            print(f"skip (unknown format): {p}", file=sys.stderr)
            continue
        if f.tags is None:
            f.add_tags()
        f.tags["album"] = album
        f.tags["albumartist"] = author
        if not first(f.tags, "artist"):
            f.tags["artist"] = author
        f.tags["genre"] = "Audiobook"
        if total > 1:
            f.tags["tracknumber"] = f"{i}/{total}"
            if not first(f.tags, "title"):
                f.tags["title"] = f"Part {i}"
        try:
            del f.tags["discnumber"]
        except KeyError:
            pass
        f.save()


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    pi = sub.add_parser("inspect")
    pi.add_argument("files", nargs="+")
    pt = sub.add_parser("tag")
    pt.add_argument("--album", required=True)
    pt.add_argument("--author", required=True)
    pt.add_argument("files", nargs="+")
    a = ap.parse_args()
    if a.cmd == "inspect":
        inspect(a.files)
    else:
        tag(a.files, a.album, a.author)


if __name__ == "__main__":
    main()
