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

The companion is a small Go server that keeps a household wishlist next to
your Navidrome server. Paste a Spotify track, album or playlist link into
**Library → Wishlist** in the app (or tap "Add to Wishlist" on a song you
don't have), and the companion:

1. Reads the title, artist and album from Spotify's public page / oEmbed
   (no API key needed)
2. Keeps it on the wishlist until a matching song turns up in your library,
   checking Navidrome and the music folder every few minutes
3. Clears the wish when it arrives (and, for a wished-for playlist, adds the
   song to the matching Navidrome playlist)

How songs get into your library is up to you: buy them, rip them, or copy them
in. The companion never fetches music itself. If you run your own tooling, it
can read the wishlist and mark wishes done through the token-protected
`/integrations/*` routes; see [`docs/wishlist-protocol.md`](docs/wishlist-protocol.md).

Books work the same way: search Hardcover / Google Books in the app, add a
book to your wishlist, and the wish clears when a matching folder shows up in
your book library.

### Deploy next to an existing Navidrome

```bash
cp .env.example .env   # everything is optional except the Navidrome URL
docker compose up -d --build
curl http://127.0.0.1:4534/health
```

In the app, set Settings → Connections → Wishlist companion to
`http://<server>:4534`. Connect (multi-device pairing) uses the same companion.
Each device signs in with the same Navidrome login.

### Environment

| Variable | Purpose |
|---|---|
| `DROME_NAVIDROME_URL` | Where this container reaches Navidrome (default `http://navidrome:4533`) |
| `DROME_MUSIC_HOST_DIR` | Your music folder on the host, mounted at `/music` (the server only writes lyrics sidecars there) |
| `DROME_WISHLIST_CHECK_INTERVAL` | How often wishes are checked against the library (default `5m`) |
| `DROME_SPOTIFY_CLIENT_ID` / `SECRET` | Optional. In-app Spotify search and fuller playlist / album reads |
| `DROME_SPOTIFY_MARKET` | ISO country for Search (default `US`) |
| `DROME_NAVIDROME_SCAN_USER` / `_PASSWORD` | Optional. Starts library scans and keeps wished-for playlists up to date |
| `DROME_INTEGRATION_TOKEN` | Optional. Turns on `/integrations/*` for your own tools (empty = off) |
| `DROME_BOOKS_HOST_DIR` | Optional. Your book library, checked for wished-for books |
| `DROME_LYRICS_SYNC` | Write an LRCLIB `.lrc` sidecar when a wished-for song arrives (default `true`) |
| `DROME_LYRICS_BACKFILL` | One-shot walk of the library for missing sidecars (default `true`) |

Auth reuses Subsonic `u` / `t` / `s` query params — same credentials as Navidrome login.

### Remote access without Tailscale

Guests use Tailscale Funnel against an MP3-only Navidrome mirror (fast file
serves). See [`docs/remote-mp3-funnel.md`](docs/remote-mp3-funnel.md).

Cloudflare Tunnel (optional custom domain): [`docs/cloudflare-remote-access.md`](docs/cloudflare-remote-access.md).
