# Boop

A native iOS streaming client for a self-hosted Navidrome server, plus a Go
companion backend for the wishlist.

Boop was originally called Drome. Internal identifiers (Xcode targets, bundle
IDs, the `drome://` URL scheme, `DROME_*` server settings) keep the old name.

## License

Boop is licensed under the [GNU General Public License v3.0](LICENSE).

Some Made for you UI (templated mix covers) is adapted from
[Aura](https://github.com/adrbn/aura) (GPL-3.0). See [NOTICE](NOTICE).

## Companion server

The iOS app can paste Spotify track/album links into **Library → Wishlist**.
The companion:

1. Resolves metadata from Spotify's public page / oEmbed (no API key required)
2. Queues a Mornye download into your Navidrome music library (`Artist/Album/NN - Title.flac`)
3. Marks the entry acquired (Navidrome picks it up on the next scheduled scan)

### Deploy next to an existing Navidrome

```bash
cd /path/to/Drome
cp .env.example .env   # credentials optional
docker compose up -d --build
```

App wishlist URL (on this LAN): `http://192.168.8.193:4534`

Health check: `curl http://127.0.0.1:4534/health`

Wishlist **Downloads** (in the iOS app under Library → Wishlist) polls live
progress for single-song and playlist SpotiFLAC jobs. The same data is also on
the companion API:

```bash
# JSON snapshot of the queue, active job, playlist import progress, live SpotiFLAC log
curl -s "http://127.0.0.1:4534/wishlist/downloads?u=USER&t=TOKEN&s=SALT"
```

Connect (multi-device) uses the **same** companion on `:4534`. After pulling
Connect changes, rebuild so `/connect/devices` exists:

```bash
docker compose up -d --build
curl -s -o /dev/null -w "%{http_code}\n" "http://127.0.0.1:4534/connect/devices"
# expect 401 (auth required), not 404
```

Both iPhone and Apple TV need the companion URL set (Settings → Wishlist companion /
pairing). Same Navidrome login on each device.

### Tempo, loudness & mood tags (Vibe Tuner)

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
docker compose exec drome-server drome-audio-tag --status   # how much is done
docker compose exec drome-server drome-audio-tag --all      # tag everything still missing
```

For a big library, run it in the background and follow the log:

```bash
docker compose exec -d drome-server sh -c 'drome-audio-tag --all >> /data/audio-tag.log 2>&1'
tail -f data/drome-server/audio-tag.log
docker compose exec drome-server drome-audio-tag --stop     # stop it; --all resumes later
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

### Environment

| Variable | Purpose |
|---|---|
| `DROME_NAVIDROME_URL` | Where this container reaches Navidrome (default `http://navidrome:4533`) |
| `DROME_SPOTIFY_CLIENT_ID` / `SECRET` | Required for in-app Spotify search; also improves link metadata |
| `DROME_SPOTIFY_MARKET` | ISO country for Search (default `US`; needed with client-credentials) |
| `DROME_MUSIC_DIR` | Shared library mount (default `/music`) |
| `DROME_AUTO_DOWNLOAD` | Queue Mornye on every wishlist add (`true`/`false`) |
| `DROME_SPOTIFLAC_SERVICES` | Provider priority (`tidal,qobuz,amazon,deezer,youtube`) |
| `DROME_SPOTIFY_SINGLE_ALTERNATES` | On Spotify Singles misses, download nearest non-exclusive recording (`true`/`false`) |
| `DROME_NAVIDROME_SCAN_USER` / `_PASSWORD` | Lets background downloads append tracks to Navidrome playlists (also rewrites `Playlists/*.m3u8`) |
| `MORNYE_REGISTRIES` | Extension registry JSON URLs (required; Mornye has no built-in providers) |
| `DROME_SPOTIFLAC_EXTENSIONS` | Extensions to install on boot (`utilities,tidal-web,…`) |
| `DROME_NAVIDROME_SCAN_USER` / `PASSWORD` | Optional; triggers immediate library scan |
| `DROME_LYRICS_SYNC` | After each download, write an LRCLIB `.lrc` sidecar next to the file (default `true`; prefers word-synced) |
| `DROME_LYRICS_BACKFILL` | One-shot walk of the existing library for missing/upgradable sidecars (default `true`; marks done in `lyrics-backfill-v1.done`) |
| `DROME_AUDIO_TAG` | After each download, write BPM / ReplayGain / MOOD tags (default `true`). Existing songs: `drome-audio-tag --all` |
| `DROME_AUDIO_MOODS` | Use Essentia's mood models for MOOD tags (default `true`; CC BY-NC-SA 4.0) |
| `DROME_TICKETMASTER_API_KEY` | Optional. Ticketmaster Discovery API key (free Consumer Key from developer.ticketmaster.com) for Listen ▸ Concerts: one key gives everyone on the server shows near them. Without it the app uses the listener's own key, else MusicBrainz |

Auth reuses Subsonic `u` / `t` / `s` query params — same credentials as Navidrome login.

### Remote access without Tailscale

Guests use Tailscale Funnel against an MP3-only Navidrome mirror (fast file
serves). See [`docs/remote-mp3-funnel.md`](docs/remote-mp3-funnel.md).

Cloudflare Tunnel (optional custom domain): [`docs/cloudflare-remote-access.md`](docs/cloudflare-remote-access.md).
