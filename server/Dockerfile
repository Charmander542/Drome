# Build the Go companion binary, then ship it in a slim Python image with the
# karaoke tools (Demucs vocal separation, lyric alignment, melody tracking)
# and the meditation tagger.
FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -ldflags="-s -w" -o /out/drome-server .

FROM python:3.12-slim-bookworm
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates ffmpeg curl \
 && rm -rf /var/lib/apt/lists/* \
 && pip install --no-cache-dir "mutagen" \
 && useradd --create-home --uid 1000 --user-group drome \
 && mkdir -p /data /music \
 && chown drome:drome /data /music

COPY --from=build /out/drome-server /usr/local/bin/drome-server
COPY meditation_tag.py /usr/local/bin/drome-meditation-tag
# Optional karaoke force-align (Demucs + MMS_FA). ~2GB PyTorch CPU wheels; disable with DROME_LYRICS_ALIGN=false.
COPY scripts/align_lyrics.py /usr/local/share/drome/align_lyrics.py
# Karaoke instrumentals (Demucs two-stem + ffmpeg AAC); same torch/demucs install as align.
COPY scripts/separate_vocals.py /usr/local/share/drome/separate_vocals.py
COPY scripts/requirements-lyrics-align.txt /tmp/requirements-lyrics-align.txt
RUN pip install --no-cache-dir torch torchaudio --index-url https://download.pytorch.org/whl/cpu \
 && pip install --no-cache-dir -r /tmp/requirements-lyrics-align.txt \
 && rm -f /tmp/requirements-lyrics-align.txt
# Karaoke scoring: the artist's sung melody from the vocals stem. SwiftF0
# (MIT, ONNX Runtime, 0.1 MB model) is the pitch tracker; without it
# karaoke_melody.py falls back to its built-in numpy YIN (less accurate).
RUN { pip install --no-cache-dir "swift-f0==0.3.0" "onnxruntime>=1.19" \
      && python3 -c "from swift_f0 import SwiftF0; SwiftF0()"; } \
 || echo "warning: SwiftF0 unavailable on $(uname -m); karaoke melodies will use the built-in YIN tracker"
COPY scripts/karaoke_melody.py /usr/local/share/drome/karaoke_melody.py
RUN chmod 755 /usr/local/bin/drome-meditation-tag \
 && sed -i '1s|^#!.*|#!/usr/bin/env python3|' /usr/local/bin/drome-meditation-tag

USER drome
ENV DROME_DB_PATH=/data/drome.db \
    DROME_LISTEN_ADDR=:4534 \
    DROME_MUSIC_DIR=/music \
    DROME_LYRICS_ALIGN_SCRIPT=/usr/local/share/drome/align_lyrics.py \
    HOME=/home/drome
EXPOSE 4534
VOLUME ["/data", "/music"]
ENTRYPOINT ["drome-server"]
