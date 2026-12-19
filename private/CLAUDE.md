# private/

**Public / private split:** this repo is private. Everything outside `private/` is published (filtered, without history) to the public `Charmander542/Boop` repo, which runs the Apple CI and TestFlight. `private/` holds this machine's acquisition stack: `private/fulfiller/` (Go module `drome-fulfiller`: Mornye songs, qBittorrent books, password-protected status pages on 127.0.0.1:4535), `private/docker-compose.private.yml` and `private/scripts/`. The fulfiller talks to the companion only through `/integrations/*` with `DROME_INTEGRATION_TOKEN`. Never move acquisition code or docs into the public tree.

**Publishing:** `.github/workflows/publish-boop.yml` (only in this repo) pushes a snapshot of everything except `private/` and itself to Boop's `main` on every push to `main`. macOS CI and TestFlight are guarded to run only in Boop (`if: github.repository == 'Charmander542/Boop'`), since private repos pay 10× for macOS minutes.

**Local stack:** `.env` sets `COMPOSE_FILE=docker-compose.yml:private/docker-compose.private.yml`, so `docker compose up -d --build` builds drome-server, drome-fulfiller and jackett. Settings: `private/.env.private.example`.

**Mirror details:** Boop's commits are generic ("Update Boop (date)") so private commit subjects never go public. The publish job fails if the snapshot contains Mornye / SpotiFLAC / qBittorrent / Jackett / Torznab / Prowlarr. It pushes with the `BOOP_DEPLOY_KEY` secret (a write deploy key on Boop). Boop has its own `ASC_*` and `CI_DEV_CERT_*` secrets; the dev cert is "Created via API" H877LR3FUL (shared with Drome while it still uploads). `server-tests.yml` (Ubuntu) runs in both repos and tests the fulfiller only where `private/` exists.
