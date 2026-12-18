#!/usr/bin/env python3
"""Patch Mornye's "already in library" filename fallback to respect folders.

Mornye's --library-scan-dir looks a track up by ISRC, then by
artist|title|album tags, then by bare filename stem ("01 - Violet") anywhere
under the library. That last step ignores the artist/album folders, so
Connor Price's "Violet" (track 1) was skipped as already present because of
Hole/Live Through This/01 - Violet.flac, and Drome saw "Successful: 0".

Keep the stem fallback but only accept a file that lives under the track's
own album folder or one of its artists' folders.
"""
from __future__ import annotations

import sys
from pathlib import Path

import mornye.core.playlist_sync as target

MARKER = "# --- drome stem-fallback folder check (patched in) ---"
OLD_CALL = "return find_existing(index, stem, transcode_to)"
NEW_CALL = "return _drome_find_existing_in_folder(index, track, stem, transcode_to)"

HELPER = f'''

{MARKER}
def _drome_find_existing_in_folder(index, track, stem, transcode_to=None):
    raw = index.get(stem.casefold(), [])
    names = {{_fold(track.first_artist), _fold(track.artists), _fold(track.album)}}
    names.update(_fold(a) for a in (track.artist_names or []))
    names.update(_fold(a) for a in (getattr(track, "album_artist_names", None) or []))
    names.discard("")
    keep = [
        p for p in raw
        if isinstance(p, Path)
        and (_fold(p.parent.name) in names or _fold(p.parent.parent.name) in names)
    ]
    if not keep:
        return None
    return find_existing({{stem.casefold(): keep}}, stem, transcode_to)
'''


def main() -> int:
    path = Path(target.__file__)
    src = path.read_text(encoding="utf-8")
    if MARKER in src:
        print(f"already patched: {path}")
        return 0
    start = src.index("def find_existing_track(")
    end = src.index("\ndef ", start + 1)
    body = src[start:end]
    if body.count(OLD_CALL) != 2:
        print(f"unexpected find_existing_track shape in {path}; refusing to patch", file=sys.stderr)
        return 1
    src = src[:start] + body.replace(OLD_CALL, NEW_CALL) + src[end:] + HELPER
    path.write_text(src, encoding="utf-8")
    print(f"patched {path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
