#!/usr/bin/env bash
# Thin wrapper around Mornye (SpotiFLAC successor) so the Go server can call a
# stable CLI. Usage: drome-download <spotify-url> <music-dir> [--service a b ...] [extra flags...]
#
# Lessons from Mornye-Python automation docs (v2.2+):
#   --json          machine-readable result (don't scrape "Successful: 0")
#   --quality LOSSLESS --no-fallback
#                   reject lossy YouTube/WebM and try the next provider instead
#   --retries       cycle providers again inside one run
#   --timeout       kill stuck Turnstile / provider attempts
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "usage: drome-download <spotify-url> <music-dir> [mornye args...]" >&2
  exit 2
fi

URL="$1"
OUT="$2"
shift 2

# Count only usable library audio. YouTube leftovers often land as *.opus with
# an EBML/WebM header — counting those as success left junk in Artist/Album and
# made the companion treat the track as already downloaded.
count_audio() {
  if [[ ! -d "$OUT" ]]; then
    echo 0
    return
  fi
  python3 - "$OUT" <<'PY'
import sys
from pathlib import Path
root = Path(sys.argv[1])
exts = {".flac", ".m4a", ".mp3", ".ogg", ".opus", ".wav", ".aiff"}
ebml = b"\x1a\x45\xdf\xa3"
ogg = b"OggS"
n = 0
for p in root.rglob("*"):
    if not p.is_file() or p.suffix.lower() not in exts:
        continue
    try:
        size = p.stat().st_size
    except OSError:
        continue
    if size < 200_000:
        continue
    if p.suffix.lower() in {".opus", ".ogg", ".webm"}:
        try:
            with p.open("rb") as f:
                head = f.read(4)
        except OSError:
            continue
        if head == ebml or head != ogg:
            continue
    n += 1
print(n)
PY
}

# Mornye JS extensions need a display for Chromium Turnstile solves.
run_mornye() {
  if command -v xvfb-run >/dev/null 2>&1; then
    xvfb-run -a "$@"
  else
    "$@"
  fi
}

# Mornye uses {track} (not {track_number}). Layout matches the existing
# Navidrome library: Artist/Album/NN - Title.flac
# Drome always post-processes with retag.py so wishlist Spotify metadata wins
# even when Mornye leaves provider IDs as titles.
LOG="$(mktemp)"
JSON="$(mktemp)"
trap 'rm -f "$LOG" "$JSON"' EXIT

before="$(count_audio)"

BIN=mornye
if ! command -v mornye >/dev/null 2>&1; then
  # Fallback for older images still shipping the SpotiFLAC CLI name.
  BIN=spotiflac
fi

QUALITY="${DROME_MORNYE_QUALITY:-LOSSLESS}"
RETRIES="${DROME_MORNYE_RETRIES:-1}"
TIMEOUT="${DROME_MORNYE_TIMEOUT:-180}"

set +e
# Human progress on stderr (Go tails it). JSON document on stdout → $JSON.
# --no-fallback: lossy below LOSSLESS is deleted and the next provider is tried
# (this is what stops YouTube WebM-as-opus from "succeeding").
# --first-artist-only: featured tracks under the primary artist folder.
# --library-scan-dir: skip tracks Mornye can already see in /music (ISRC/tags).
run_mornye "$BIN" "$URL" "$OUT" \
  --use-artist-subfolders \
  --use-album-subfolders \
  --first-artist-only \
  --filename-format "{track} - {title}" \
  --quality "$QUALITY" \
  --no-fallback \
  --retries "$RETRIES" \
  --timeout "$TIMEOUT" \
  --library-scan-dir "$OUT" \
  --json \
  "$@" >"$JSON" 2> >(tee "$LOG" >&2)
rc=${PIPESTATUS[0]}
set -e

# Drop YouTube WebM leftovers mislabeled as .opus so they cannot poison
# "already have" / success counting on a later pass.
python3 - "$OUT" <<'PY' || true
import sys
from pathlib import Path
root = Path(sys.argv[1])
ebml = b"\x1a\x45\xdf\xa3"
for p in root.rglob("*"):
    if not p.is_file() or p.suffix.lower() not in {".opus", ".ogg", ".webm"}:
        continue
    try:
        with p.open("rb") as f:
            head = f.read(4)
    except OSError:
        continue
    if head == ebml or p.suffix.lower() == ".webm":
        try:
            p.unlink()
            print(f"drome-download: removed junk audio {p}", file=sys.stderr)
        except OSError as e:
            print(f"drome-download: could not remove {p}: {e}", file=sys.stderr)
PY

after="$(count_audio)"
clean="$(sed 's/\x1b\[[0-9;]*[A-Za-z]//g' "$LOG" | tr -d '\r')"

# Prefer Mornye's --json document (schema_version >= 1) over banner scraping.
# status downloaded|skipped = ok; failed = not. Lossy formats are rejected even
# if a buggy provider marked them downloaded (belt + suspenders with --no-fallback).
json_verdict="$(python3 - "$JSON" <<'PY'
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
lossy = {"mp3", "opus", "ogg", "webm", "aac"}
try:
    raw = path.read_text(encoding="utf-8", errors="replace").strip()
except OSError:
    print("no-json"); raise SystemExit(0)
if not raw:
    print("no-json"); raise SystemExit(0)
# Mornye may print progress lines before the document; take the last JSON object.
doc = None
for chunk in reversed(raw.splitlines()):
    chunk = chunk.strip()
    if not chunk.startswith("{"):
        continue
    try:
        doc = json.loads(chunk)
        break
    except json.JSONDecodeError:
        continue
if doc is None:
    try:
        doc = json.loads(raw)
    except json.JSONDecodeError:
        print("no-json"); raise SystemExit(0)
if not isinstance(doc, dict) or int(doc.get("schema_version") or 0) < 1:
    print("no-json"); raise SystemExit(0)
tracks = doc.get("tracks") or []
ok = fail = 0
details = []
for t in tracks:
    st = (t.get("status") or "").lower()
    fmt = (t.get("format") or "").lower().lstrip(".")
    err = (t.get("error") or "").strip()
    title = t.get("title") or t.get("id") or "?"
    if st in {"downloaded", "skipped"}:
        if fmt in lossy:
            fail += 1
            details.append(f"{title}: rejected lossy format {fmt or '?'}")
        else:
            ok += 1
    else:
        fail += 1
        details.append(f"{title}: {err or st or 'failed'}")
summary = doc.get("summary") or {}
# If tracks[] empty, fall back to summary counts.
if not tracks and summary:
    ok = int(summary.get("downloaded") or 0) + int(summary.get("skipped") or 0)
    fail = int(summary.get("failed") or 0)
print(f"json ok={ok} fail={fail}")
for d in details[-5:]:
    print(d)
PY
)"

if [[ "$json_verdict" == no-json* ]] || [[ -z "$json_verdict" ]]; then
  # Older Mornye / parse miss — keep legacy heuristics.
  if [[ "$rc" -ne 0 ]]; then
    exit "$rc"
  fi
  if echo "$clean" | grep -Eq 'Successful[[:space:]]*:[[:space:]]*0'; then
    detail="$(echo "$clean" | grep -E 'All providers failed|Failed:' | tail -1 | sed 's/^[[:space:]]*//')"
    if [[ -z "$detail" ]]; then
      detail="Mornye reported 0 successful downloads"
    fi
    echo "drome-download: $detail" >&2
    exit 1
  fi
  if [[ "$after" -le "$before" ]]; then
    detail="$(echo "$clean" | grep -E 'All providers failed|Failed:|No registry|not installed|Extension' | tail -1 | sed 's/^[[:space:]]*//')"
    if [[ -z "$detail" ]]; then
      detail="no audio files written under $OUT (before=$before after=$after)"
    fi
    echo "drome-download: $detail" >&2
    exit 1
  fi
  exit 0
fi

echo "drome-download: $json_verdict" >&2
ok_n="$(echo "$json_verdict" | awk '/^json ok=/{print $2}' | sed 's/ok=//')"
fail_n="$(echo "$json_verdict" | awk '/^json ok=/{print $3}' | sed 's/fail=//')"
ok_n="${ok_n:-0}"
fail_n="${fail_n:-0}"

# Success if Mornye got at least one non-lossy track, or a new usable file appeared.
if [[ "$ok_n" -gt 0 ]]; then
  exit 0
fi
if [[ "$after" -gt "$before" ]]; then
  exit 0
fi

detail="$(echo "$json_verdict" | tail -n +2 | tail -1)"
if [[ -z "$detail" ]]; then
  detail="$(echo "$clean" | grep -E 'All providers failed|Failed:' | tail -1 | sed 's/^[[:space:]]*//')"
fi
if [[ -z "$detail" ]]; then
  detail="0 successful downloads (json ok=0 fail=${fail_n})"
fi
echo "drome-download: $detail" >&2
if [[ "$rc" -ne 0 ]]; then
  exit "$rc"
fi
exit 1
