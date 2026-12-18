# Private: drome-fulfiller

This folder is only in the private repo. The publish workflow leaves it out
of the public Boop mirror.

`drome-fulfiller` reads the public companion's wishlist through
`/integrations/*` (bearer `DROME_INTEGRATION_TOKEN`), fetches songs with Mornye
and books through qBittorrent, then tells the companion when each wish is
done. Its status pages (download progress, retries, book releases) are on
`http://127.0.0.1:4535`, behind Basic auth with `DROME_FULFILLER_PASSWORD`.

```bash
# .env loads both compose files (see private/.env.private.example)
docker compose up -d --build
curl -s http://127.0.0.1:4535/health
```

Tests: `cd private/fulfiller && go test ./...`

## Tempo, loudness & mood tags (Vibe Tuner)

After every download the companion writes three standard tags that Navidrome
passes to Boop, so the Vibe Tuner can tell a sad ballad from a party track:

| Tag | What it holds | Measured with |
|---|---|---|
| `BPM` | tempo | Essentia's beat tracker |
| `REPLAYGAIN_TRACK_GAIN` / `_PEAK` | loudness (also used for volume leveling) | ffmpeg's EBU R128 meter, −18 LUFS reference |
| `MOOD` | happy, sad, relaxed, aggressive, party, danceable, instrumental, acoustic, electronic | Essentia's mood models |

**Songs already in your library:** run this once after deploying. It walks the
same music folder Navidrome scans, and it's resumable: stop it any time, run it
again, and it picks up where it left off.

```bash
docker compose exec drome-fulfiller drome-audio-tag --status   # how much is done
docker compose exec drome-fulfiller drome-audio-tag --all      # tag everything still missing
```

For a big library, run it in the background and follow the log:

```bash
docker compose exec -d drome-fulfiller sh -c 'drome-audio-tag --all >> /data/audio-tag.log 2>&1'
tail -f data/drome-fulfiller/audio-tag.log
docker compose exec drome-fulfiller drome-audio-tag --stop     # stop it; --all resumes later
```

- A few seconds per song, 2–4 songs at a time at low priority, so a library of
  several thousand songs takes a night. Try a handful first:
  `drome-audio-tag --all --limit 20 --dry-run -v`.
- BPM and ReplayGain tags a file already has are kept (`--force` redoes them).
  MOOD values you set yourself are kept.
- However it stops (Ctrl-C, `--stop`, a container restart, a power cut), no
  song is left half-written. Tags that fit in a file's spare tag room go in as
  one small write, and a file that has to grow gets the tags on a copy that
  replaces it in one step.
- `FAIL` lines name songs it couldn't read or write, usually files the
  companion's user (uid 1000) can't write. Fix the ownership, then run
  `drome-audio-tag --all --retry-failed`.
- Each file keeps its modified time, so the download pipeline and the MP3 mirror
  don't mistake old songs for new ones. That's also why Navidrome needs a
  **full** scan to see the new tags: the pass starts one when it finishes if
  `DROME_NAVIDROME_SCAN_USER` / `_PASSWORD` are set; otherwise start a Full Scan
  from Navidrome's Activity menu.
- Tempo and mood need Essentia, which only ships for x86_64. On ARM servers only
  loudness is written.
- The mood models are CC BY-NC-SA 4.0 (non-commercial use; see [NOTICE](NOTICE)).
  `DROME_AUDIO_MOODS=false` turns them off.


## Essentia

The fulfiller image installs Essentia (https://essentia.upf.edu), Copyright (C)
Music Technology Group, Universitat Pompeu Fabra, licensed under the GNU Affero
General Public License v3.0, and downloads its pre-trained Discogs-EffNet
embedding and mood / danceability / voice-instrumental / acoustic / electronic
classifier models, also by the Music Technology Group, licensed under Creative
Commons BY-NC-SA 4.0 (non-commercial use only). `audio_tag.py` uses them to
write BPM and MOOD tags. The models are fetched at image build.
