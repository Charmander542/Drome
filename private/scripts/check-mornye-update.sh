#!/usr/bin/env bash
# Weekly Mornye version check: Dockerfile pin vs latest on PyPI.
# Writes data/mornye-update.{status,log,notice}. Exit 0 when current;
# exit 2 when a newer release is available (notice left for Charlie).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DOCKERFILE="${ROOT}/private/fulfiller/Dockerfile"
DATA="${ROOT}/data"
STATUS_FILE="${DATA}/mornye-update.status"
LOG_FILE="${DATA}/mornye-update.log"
NOTICE_FILE="${DATA}/mornye-update.notice"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

mkdir -p "$DATA"

log() {
  printf '%s %s\n' "$STAMP" "$*" | tee -a "$LOG_FILE"
}

if [[ ! -f "$DOCKERFILE" ]]; then
  log "error: missing Dockerfile at $DOCKERFILE"
  exit 1
fi

pinned="$(
  sed -nE 's/.*"mornye==([^"]+)".*/\1/p' "$DOCKERFILE" | head -n1
)"
if [[ -z "$pinned" ]]; then
  log "error: could not parse mornye== pin from $DOCKERFILE"
  exit 1
fi

latest="$(
  curl -fsSL --max-time 30 https://pypi.org/pypi/mornye/json \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["info"]["version"])'
)"
if [[ -z "$latest" ]]; then
  log "error: empty PyPI version for mornye"
  exit 1
fi

running=""
if command -v docker >/dev/null 2>&1 \
  && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx drome-fulfiller; then
  running="$(
    docker exec drome-fulfiller pip show mornye 2>/dev/null \
      | awk -F': ' '/^Version:/{print $2; exit}'
  )" || true
fi

cmp="$(
  PINNED="$pinned" LATEST="$latest" python3 - <<'PY'
import os

def parts(v: str):
    out = []
    for bit in v.split("."):
        try:
            out.append(int(bit))
        except ValueError:
            out.append(bit)
    return tuple(out)

p, l = os.environ["PINNED"], os.environ["LATEST"]
if parts(l) > parts(p):
    print("newer")
elif parts(l) == parts(p):
    print("same")
else:
    print("older")
PY
)"

{
  echo "checked_at=$STAMP"
  echo "pinned=$pinned"
  echo "latest=$latest"
  echo "running=${running:-unknown}"
  echo "result=$cmp"
} >"$STATUS_FILE"

case "$cmp" in
  same)
    rm -f "$NOTICE_FILE"
    msg="mornye up to date (pinned=$pinned latest=$latest"
    [[ -n "$running" ]] && msg+=" running=$running"
    msg+=")"
    log "$msg"
    exit 0
    ;;
  older)
    rm -f "$NOTICE_FILE"
    log "warning: pinned mornye $pinned is ahead of PyPI latest $latest (running=${running:-unknown})"
    exit 0
    ;;
  newer)
    cat >"$NOTICE_FILE" <<EOF
Mornye update available
  Dockerfile pin : $pinned
  PyPI latest    : $latest
  Container now  : ${running:-unknown}
  Checked        : $STAMP

Bump private/fulfiller/Dockerfile (mornye==$latest), then:
  docker compose up -d --build --force-recreate drome-fulfiller
EOF
    log "UPDATE AVAILABLE: pinned=$pinned latest=$latest running=${running:-unknown} — see $NOTICE_FILE"
    exit 2
    ;;
  *)
    log "error: unexpected compare result '$cmp'"
    exit 1
    ;;
esac
