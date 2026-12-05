#!/usr/bin/env python3
"""Place an existing recording under another album without re-downloading.

Copies the source audio into {albumArtist}/{album}/, retags for the new album
(including optional cover art + ISRC), and mirrors into the remote MP3 library
when --remote-music-dir is set:

  * If Music-Remote already has an MP3 for the source path, copy + retag that
    (cheap; preserves the pre-transcoded bitrate).
  * Otherwise leave the new FLAC for the nightly pretranscode cron.

Also copies a sibling .lrc sidecar when present.
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
import urllib.request
from pathlib import Path

from mutagen import File as MutagenFile
from mutagen.flac import FLAC, Picture
from mutagen.id3 import APIC, ID3
from mutagen.mp4 import MP4, MP4Cover

# Reuse retag helpers when installed as drome-retag sibling, else import local.
sys.path.insert(0, str(Path(__file__).resolve().parent))
try:
    from retag import (  # type: ignore
        AUDIO_EXTS,
        folder_identity,
        is_placeholder,
        move_replace,
        primary_artist,
        sanitize_path,
        target_path,
        write_tags,
    )
except ImportError:
    # Installed as /usr/local/bin/drome-place-recording next to drome-retag.
    import importlib.machinery
    import importlib.util

    retag_path = Path("/usr/local/bin/drome-retag")
    if not retag_path.is_file():
        raise
    # spec_from_file_location returns None for an extensionless script, so
    # name the source loader explicitly.
    loader = importlib.machinery.SourceFileLoader("drome_retag", str(retag_path))
    spec = importlib.util.spec_from_loader("drome_retag", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    AUDIO_EXTS = mod.AUDIO_EXTS
    folder_identity = mod.folder_identity
    is_placeholder = mod.is_placeholder
    move_replace = mod.move_replace
    primary_artist = mod.primary_artist
    sanitize_path = mod.sanitize_path
    target_path = mod.target_path
    write_tags = mod.write_tags


def write_isrc(path: Path, isrc: str) -> None:
    if not isrc:
        return
    try:
        audio = MutagenFile(path, easy=True)
        if audio is None:
            return
        try:
            audio["isrc"] = [isrc]
            audio.save()
        except Exception:
            pass
    except Exception:
        pass


def embed_cover(path: Path, image: bytes, mime: str) -> None:
    if not image:
        return
    ext = path.suffix.lower()
    try:
        if ext == ".flac":
            audio = FLAC(path)
            pic = Picture()
            pic.type = 3
            pic.mime = mime or "image/jpeg"
            pic.desc = "Cover"
            pic.data = image
            audio.clear_pictures()
            audio.add_picture(pic)
            audio.save()
        elif ext == ".mp3":
            try:
                tags = ID3(path)
            except Exception:
                tags = ID3()
            tags.delall("APIC")
            tags.add(
                APIC(
                    encoding=3,
                    mime=mime or "image/jpeg",
                    type=3,
                    desc="Cover",
                    data=image,
                )
            )
            tags.save(path)
        elif ext in {".m4a", ".mp4"}:
            audio = MP4(path)
            fmt = MP4Cover.FORMAT_JPEG
            if "png" in (mime or "").lower():
                fmt = MP4Cover.FORMAT_PNG
            audio["covr"] = [MP4Cover(image, imageformat=fmt)]
            audio.save()
    except Exception as err:
        print(f"cover embed warning: {err}", file=sys.stderr)


def fetch_cover(url: str) -> tuple[bytes, str]:
    if not url:
        return b"", ""
    req = urllib.request.Request(url, headers={"User-Agent": "drome-place-recording/1.0"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = resp.read()
        mime = (resp.headers.get_content_type() or "image/jpeg").split(";")[0].strip()
        if len(data) < 100 or len(data) > 8_000_000:
            return b"", ""
        return data, mime


def copy_sidecar_lrc(source: Path, dest: Path) -> str | None:
    src_lrc = source.with_suffix(".lrc")
    if not src_lrc.is_file():
        return None
    dest_lrc = dest.with_suffix(".lrc")
    if dest_lrc.resolve() == src_lrc.resolve():
        return None
    shutil.copy2(src_lrc, dest_lrc)
    return str(dest_lrc)


def remote_mp3_for(source_root: Path, remote_root: Path, src: Path) -> Path | None:
    try:
        rel = src.relative_to(source_root)
    except ValueError:
        return None
    candidate = remote_root / rel.with_suffix(".mp3")
    return candidate if candidate.is_file() else None


def place_one(
    *,
    source: Path,
    music_dir: Path,
    remote_music_dir: Path | None,
    title: str,
    artist: str,
    album_artist: str,
    album: str,
    upc: str,
    isrc: str,
    trackno: int | None,
    cover_url: str,
    dry_run: bool,
) -> dict:
    primary = primary_artist(album_artist) if album_artist else primary_artist(artist)
    new_album = " ".join((album or "").split())
    if is_placeholder(primary):
        primary = primary_artist(artist) if artist else "Unknown Artist"
    if is_placeholder(new_album):
        raise RuntimeError("album name required to place a recording copy")

    dest = target_path(
        music_dir, primary, new_album, title or source.stem, trackno, source.suffix.lower()
    )
    inherited_aa, inherited_upc, inherited_mbid = folder_identity(dest.parent)
    if inherited_aa:
        primary = inherited_aa
        dest = target_path(
            music_dir, primary, new_album, title or source.stem, trackno, source.suffix.lower()
        )
    if inherited_upc:
        upc = inherited_upc
    mbid = inherited_mbid or ""

    # Same path → already under this album.
    if dest.resolve() == source.resolve():
        return {
            "action": "already_present",
            "source": str(source),
            "dest": str(dest),
            "remote": None,
            "lrc": None,
        }

    cover_bytes, cover_mime = (b"", "")
    if cover_url and not dry_run:
        cover_bytes, cover_mime = fetch_cover(cover_url)

    if dry_run:
        remote_src = None
        if remote_music_dir:
            remote_src = remote_mp3_for(music_dir, remote_music_dir, source)
        return {
            "action": "would_copy",
            "source": str(source),
            "dest": str(dest),
            "remote": str(remote_src) if remote_src else None,
            "lrc": str(source.with_suffix(".lrc")) if source.with_suffix(".lrc").is_file() else None,
        }

    dest.parent.mkdir(parents=True, exist_ok=True)
    # Copy into a temp name inside the album folder, then move_replace for
    # title-key dedup (drops an older wrong copy of the same title).
    tmp = dest.parent / f".drome-place-{dest.name}"
    shutil.copy2(source, tmp)
    write_tags(
        tmp,
        title=title or source.stem,
        artist=artist or primary,
        album_artist=primary,
        album=new_album,
        trackno=trackno,
        upc=upc,
        mbid=mbid,
    )
    write_isrc(tmp, isrc)
    if cover_bytes:
        embed_cover(tmp, cover_bytes, cover_mime)
    dest = move_replace(tmp, dest, music_dir)
    # Tags again after move in case move_replace renamed.
    write_tags(
        dest,
        title=title or source.stem,
        artist=artist or primary,
        album_artist=primary,
        album=new_album,
        trackno=trackno,
        upc=upc,
        mbid=mbid,
    )
    write_isrc(dest, isrc)
    if cover_bytes:
        embed_cover(dest, cover_bytes, cover_mime)

    lrc = copy_sidecar_lrc(source, dest)

    remote_dest = None
    if remote_music_dir and remote_music_dir.is_dir():
        remote_src = remote_mp3_for(music_dir, remote_music_dir, source)
        if remote_src is not None:
            try:
                rel_dest = dest.relative_to(music_dir)
            except ValueError:
                rel_dest = None
            if rel_dest is not None:
                rdest = remote_music_dir / rel_dest.with_suffix(".mp3")
                rdest.parent.mkdir(parents=True, exist_ok=True)
                rtmp = rdest.parent / f".drome-place-{rdest.name}"
                shutil.copy2(remote_src, rtmp)
                write_tags(
                    rtmp,
                    title=title or source.stem,
                    artist=artist or primary,
                    album_artist=primary,
                    album=new_album,
                    trackno=trackno,
                    upc=upc,
                    mbid=mbid,
                )
                write_isrc(rtmp, isrc)
                if cover_bytes:
                    embed_cover(rtmp, cover_bytes, cover_mime)
                if rdest.exists() and rdest.resolve() != rtmp.resolve():
                    rdest.unlink(missing_ok=True)
                rtmp.replace(rdest)
                remote_dest = str(rdest)

    return {
        "action": "copied",
        "source": str(source),
        "dest": str(dest),
        "remote": remote_dest,
        "lrc": lrc,
        "albumArtist": primary,
        "album": new_album,
        "upc": upc,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--source", required=True, type=Path)
    ap.add_argument("--music-dir", required=True, type=Path)
    ap.add_argument("--remote-music-dir", default="", type=Path)
    ap.add_argument("--title", default="")
    ap.add_argument("--artist", default="")
    ap.add_argument("--album-artist", default="")
    ap.add_argument("--album", default="")
    ap.add_argument("--upc", default="")
    ap.add_argument("--isrc", default="")
    ap.add_argument("--trackno", type=int, default=0)
    ap.add_argument("--cover-url", default="")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    if not args.source.is_file():
        print(f"source missing: {args.source}", file=sys.stderr)
        return 2
    if args.source.suffix.lower() not in AUDIO_EXTS:
        print(f"unsupported audio: {args.source}", file=sys.stderr)
        return 2
    if not args.music_dir.is_dir():
        print(f"music dir missing: {args.music_dir}", file=sys.stderr)
        return 2

    remote = args.remote_music_dir if str(args.remote_music_dir).strip() else None
    if remote is not None and not remote.is_dir():
        # Optional — pretranscode cron will catch new FLACs later.
        remote = None

    trackno = args.trackno if args.trackno > 0 else None
    # Prefer track number already in the source filename.
    m = re.match(r"^(\d+)\s*[-.]\s*", args.source.stem)
    if m and trackno is None:
        trackno = int(m.group(1))

    result = place_one(
        source=args.source,
        music_dir=args.music_dir,
        remote_music_dir=remote,
        title=args.title,
        artist=args.artist,
        album_artist=args.album_artist,
        album=args.album,
        upc=args.upc,
        isrc=args.isrc,
        trackno=trackno,
        cover_url=args.cover_url,
        dry_run=args.dry_run,
    )
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
