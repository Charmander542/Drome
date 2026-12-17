# Build the Go companion binary, then ship it in a Python image with Mornye
# (SpotiFLAC's successor) so wishlist adds can download FLAC into the shared
# Navidrome music library.
FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -ldflags="-s -w" -o /out/drome-server .

FROM python:3.12-slim-bookworm
ENV DEBIAN_FRONTEND=noninteractive
# Mornye provider extensions need Node + Chromium + a virtual display for
# Cloudflare Turnstile / signed-session solves. libmpv2 satisfies python-mpv.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates ffmpeg curl \
      nodejs \
      chromium \
      xvfb \
      xauth \
      fonts-liberation \
      libmpv2 \
 && rm -rf /var/lib/apt/lists/* \
 && pip install --no-cache-dir "pydoll-python==2.27.0" "mornye==2.2.8" "mutagen" \
 && useradd --create-home --uid 1000 --user-group drome \
 && mkdir -p /data /music /music-remote \
 && chown drome:drome /data /music /music-remote

COPY patches/patch_spotiflac_amazon_finalize.py /tmp/patch_spotiflac_amazon_finalize.py
RUN python3 /tmp/patch_spotiflac_amazon_finalize.py && rm -f /tmp/patch_spotiflac_amazon_finalize.py
COPY patches/patch_mornye_library_stem_match.py /tmp/patch_mornye_library_stem_match.py
RUN python3 /tmp/patch_mornye_library_stem_match.py && rm -f /tmp/patch_mornye_library_stem_match.py

COPY --from=build /out/drome-server /usr/local/bin/drome-server
COPY download-entry.sh /usr/local/bin/drome-download
COPY entrypoint.sh /usr/local/bin/drome-entrypoint
COPY retag.py /usr/local/bin/drome-retag
COPY place_recording_copy.py /usr/local/bin/drome-place-recording
COPY books_tag.py /usr/local/bin/drome-books-tag
COPY meditation_tag.py /usr/local/bin/drome-meditation-tag
COPY genre_tag.py /usr/local/bin/drome-genre-tag
COPY list-playlist.py /usr/local/bin/drome-list-playlist
COPY scripts/cleanup_library.py /usr/local/bin/drome-cleanup-library
COPY scripts/bootstrap-spotiflac-extensions.py /usr/local/bin/drome-bootstrap-spotiflac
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
# Tempo / loudness / mood tags (drome-audio-tag). Essentia only publishes
# x86_64 Linux wheels; on other CPUs the tagger still writes ReplayGain
# (ffmpeg) and skips tempo + mood. Models: MTG-UPF, CC BY-NC-SA 4.0 (NOTICE).
ARG ESSENTIA_VERSION=2.1b6.dev1389
COPY essentia-models.sha256 /tmp/essentia-models.sha256
RUN if [ "$(uname -m)" = "x86_64" ]; then \
      pip install --no-cache-dir "essentia-tensorflow==${ESSENTIA_VERSION}" \
      && mkdir -p /usr/local/share/drome/essentia-models \
      && cd /usr/local/share/drome/essentia-models \
      && base=https://essentia.upf.edu/models \
      && curl -fsSLO "$base/feature-extractors/discogs-effnet/discogs-effnet-bs64-1.pb" \
      && curl -fsSLO "$base/feature-extractors/discogs-effnet/discogs-effnet-bs64-1.json" \
      && for head in mood_happy mood_sad mood_relaxed mood_aggressive mood_party danceability voice_instrumental mood_acoustic mood_electronic; do \
           curl -fsSLO "$base/classification-heads/$head/$head-discogs-effnet-1.pb" \
           && curl -fsSLO "$base/classification-heads/$head/$head-discogs-effnet-1.json" || exit 1; \
         done \
      && grep -v '^#' /tmp/essentia-models.sha256 | sha256sum -c - \
      && { python3 -c "import essentia.standard" \
           || echo "warning: essentia failed to import; drome-audio-tag will write loudness only"; }; \
    else \
      echo "essentia: no wheel for $(uname -m); drome-audio-tag will write loudness only"; \
    fi \
 && rm -f /tmp/essentia-models.sha256
COPY audio_tag.py /usr/local/bin/drome-audio-tag
RUN chmod 755 /usr/local/bin/drome-download /usr/local/bin/drome-entrypoint /usr/local/bin/drome-retag /usr/local/bin/drome-place-recording /usr/local/bin/drome-books-tag /usr/local/bin/drome-meditation-tag /usr/local/bin/drome-genre-tag /usr/local/bin/drome-audio-tag /usr/local/bin/drome-list-playlist /usr/local/bin/drome-cleanup-library /usr/local/bin/drome-bootstrap-spotiflac \
 && sed -i '1s|^#!.*|#!/usr/bin/env python3|' /usr/local/bin/drome-retag /usr/local/bin/drome-place-recording /usr/local/bin/drome-genre-tag /usr/local/bin/drome-audio-tag /usr/local/bin/drome-list-playlist /usr/local/bin/drome-cleanup-library /usr/local/bin/drome-bootstrap-spotiflac

USER drome
ENV DROME_DB_PATH=/data/drome.db \
    DROME_LISTEN_ADDR=:4534 \
    DROME_MUSIC_DIR=/music \
    DROME_REMOTE_MUSIC_DIR=/music-remote \
    DROME_SPOTIFLAC_BIN=/usr/local/bin/drome-download \
    DROME_SPOTIFLAC_LIST_BIN=/usr/local/bin/drome-list-playlist \
    DROME_RETAG_BIN=/usr/local/bin/drome-retag \
    DROME_GENRE_BIN=/usr/local/bin/drome-genre-tag \
    DROME_AUDIO_TAG_BIN=/usr/local/bin/drome-audio-tag \
    DROME_AUDIO_MODELS_DIR=/usr/local/share/drome/essentia-models \
    DROME_AUTO_DOWNLOAD=true \
    DROME_DOWNLOAD_MAX_ATTEMPTS=5 \
    DROME_CLEANUP_ENABLED=true \
    DROME_CLEANUP_INTERVAL=24h \
    DROME_CLEANUP_MERGE=true \
    DROME_CLEANUP_ON_START=true \
    DROME_CLEANUP_BIN=/usr/local/bin/drome-cleanup-library \
    CHROME_PATH=/usr/bin/chromium \
    MORNYE_EXT_ALLOW_ANY_WRITE=1 \
    MORNYE_DATA_DIR=/home/drome/.mornye \
    MORNYE_REGISTRIES=https://raw.githubusercontent.com/mornyeapp/Mornye-Extension/main/registry.json,https://raw.githubusercontent.com/mornyeapp/Mornye-Extension/main/registry-python.json \
    DROME_SPOTIFLAC_EXTENSIONS=utilities,tidal-web,qobuz-web,amazon,deezer,ytmusic-spotiflac \
    DROME_LYRICS_ALIGN_SCRIPT=/usr/local/share/drome/align_lyrics.py \
    HOME=/home/drome
EXPOSE 4534
VOLUME ["/data", "/music", "/music-remote"]
ENTRYPOINT ["drome-entrypoint"]
