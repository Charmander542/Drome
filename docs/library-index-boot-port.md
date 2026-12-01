# Port plan: Aura “full corpus at boot” → Drome

Compare Aura’s launch-time `LibraryIndex` with Drome’s existing library caching, then a concrete port that reuses Drome types, eagerly refreshes at `AppSession` activate, and does **not** block Home first paint.

Sources: Aura at `/tmp/aura-src-ee0a` (adrbn/aura); Drome `ios/Drome/`.

---

## 1. Aura `LibraryIndex`

### What it stores

In-memory **full corpus** for the current server key, plus a disk JSON snapshot:

| Layer | Contents |
|--------|----------|
| Disk `Stored` | `stamp`, `[Song]`, `[Album]`, `[Artist]` |
| Memory `Corpus` | same entities + prebuilt `LocalSearch.Doc` arrays, `Vocabulary`, genre/year facets for operator chips |

```12:46:/tmp/aura-src-ee0a/Aura/Aura/Services/LibraryIndex.swift
    private struct Stored: Codable {
        var stamp: String
        var songs: [Song]
        var albums: [Album]
        var artists: [Artist]
    }
    // ...
    private struct Corpus: Sendable {
        let key: String
        let songs: [Song], albums: [Album], artists: [Artist]
        let songDocs: [LocalSearch.Doc], albumDocs: [LocalSearch.Doc], artistDocs: [LocalSearch.Doc]
        let vocabulary: LocalSearch.Vocabulary
        let genres: [String], years: [Int]
```

Server identity key: `url|username|musicFolderIds` (`currentKey`, lines 66–69). Cap: skip build if scan `count > 150_000` (lines 97–100).

### When `refreshIfNeeded` runs

Single-flight (`refreshTask`); safe to call from many places:

| Trigger | File:line |
|---------|-----------|
| App open (during splash / settle) | `AuraApp.swift:131–136` — comment: “Ready before the first search, not started by it.” |
| Search prefetch | `SearchIndex.prefetchIfNeeded` → `LibraryIndex.refreshIfNeeded()` (`SearchIndex.swift:42–43`) |
| Mac app open | `AuraMacApp.swift:49` |
| TV setup / TV app | `TVSetupView.swift:96`, `AuraTVApp.swift:30` |
| After library scan finishes (Mac Settings) | `MacSettingsView.swift:405`, `421` |

**No dedicated progress UI for index build.** Aura only exposes `isReady` so Search shortens debounce (120 ms vs 350 ms) while the corpus loads (`SearchView.swift:239`, `MacSearchView.swift:203`). Library download/export progress in Settings is a different feature (`DownloadManager.downloadEntireLibrary`).

### Rebuild triggers (stamp + TTL)

```84:112:/tmp/aura-src-ee0a/Aura/Aura/Services/LibraryIndex.swift
    func refreshIfNeeded() {
        // 1) Load disk JSON off-main → hydrate corpus if key matches
        // 2) getScanStatus; abort if scanning or count > 150_000
        // 3) stamp = "\(lastScan)|\(count)"
        // 4) skip if saved.stamp == stamp
        // 5) if disk exists AND mtime < 6h, skip even when stamp differs
        // 6) else download() → write JSON → Corpus
    }
```

Constants: `pageSize = 500`, `rebuildEvery = 6 * 3600` (lines 56–59).

### Disk format

- Path: Caches/`LibraryIndex`/`{sha256(key).prefix(24)}.json`
- Codec: `JSONEncoder` / `JSONDecoder` of `Stored`, atomic write
- Lines 72–78, 107–109

### Download strategy

```117:154:/tmp/aura-src-ee0a/Aura/Aura/Services/LibraryIndex.swift
    // parallel: getArtists
    // songs: search3(query:"", songCount:500, songOffset:) paged 4-wide
    // albums: getAlbumList2(alphabeticalByName, size:500) paged 4-wide
```

Empty song list → treat as unsupported server → `nil` (no index).

### How Home / Search / Library read it

| Surface | Behavior |
|---------|----------|
| **Home** | Does **not** read `LibraryIndex`. Uses its own rails + `getScanStatus` elsewhere for scan UI. |
| **Search** | `SearchIndex.search`: if connected and `LibraryIndex.search` returns non-nil → local `LocalSearch` (operators, typo correction); else `search3` network; on failure → downloads/cache offline (`SearchIndex.swift:86–166`). Chips from `LibraryIndex.chips` (`SearchView.swift:276`). |
| **Library lists** | Separate views; index is search-oriented, not letter-window browse. |

`LocalSearch` (operators / vocabulary) lives in `Aura/Aura/Services/LocalSearch.swift` — orthogonal to “full corpus at boot,” but the corpus exists so that engine can run on-device.

---

## 2. Drome today

### `LibraryIndex` (SQLite, letter windows)

```16:20:ios/Drome/Shared/LibraryIndex.swift
/// Fast local library index (play:sub-style).
/// Network pages are upserted into SQLite; SwiftUI only queries one letter at
/// a time.
```

- Tables: `library_songs` / `library_albums` / `library_artists` + `library_sync` (`is_complete`, `item_count`, `updated_at`) — `AppDatabase.swift:264–316`
- API: `replace*` / `append*`, letter queries, `search` via `sort_key LIKE`, `isComplete`, legacy import from JSON catalog
- **No scan stamp.** Completeness is per-kind boolean, not Aura’s `lastScan|count`
- Held on `AppSession.library` (`AppEnvironment.swift:435`, `579`)

### `LibraryListCatalog` (JSON Application Support)

`ios/Drome/Shared/LibraryListCatalog.swift`

- Memory + disk catalogs for playlists / albums / artists / songs
- Songs/albums/artists are **legacy**; SQLite is source of truth after `importLegacyJSONIfNeeded`
- Playlists still live here (Home, Watch, Siri, Library hydration)
- Invalidate on pull-to-refresh library scan (`LibraryView.refreshLibrary`)

### `LibraryMirrorSync` (boot light sync — **not** full corpus)

```1:40:ios/Drome/Core/Services/LibraryMirrorSync.swift
/// Background refresh of the local library mirror so browse/search stay offline-first
/// ... Does not block Home launch.
// append 40 newest albums (isComplete: false)
// append nativeSongs(0..<200) when available
```

Scheduled from `AppSession.init` after **2.5 s** delay so Home list fetches aren’t starved (`AppEnvironment.swift:652–658`). Pattern twin: `PodcastFeedSync` (scene `.active`, no spinner).

### `LibraryView` hydration

```148:152:ios/Drome/UI/Library/LibraryView.swift
        .task {
            await importLegacyLibraryIndexIfNeeded()
            await hydratePlaylistsFromCache()
            await ensureActiveTabReady(forceNetwork: false)
        }
```

- Paint from SQLite letter windows when `count > 0`; background-fill only if `!isComplete`
- Network full fill is **tab-driven** (open Albums/Songs/Artists), not launch-driven
- Songs prefer `nativeSongs` paging; fallback album-walk / empty `search`
- Pull-to-refresh: `runLibraryScan` + clear SQLite + `LibraryListCatalog.invalidate` + reload (`refreshLibrary` ~2023+)

### Search offline / local path

```1405:1418:ios/Drome/UI/Search/SearchView.swift
            case .library:
                await runLocalSearch(trimmed)          // SQLite LIKE via LibraryIndex.search
                // then after 200ms debounce (≥2 chars):
                async let music: Void = runNetworkSearch(trimmed)
```

`runLocalSearch` (`1483–1504`) uses whatever is already in SQLite — **partial** until Library tab (or mirror) filled the index. No Aura stamp/TTL rebuild; no `LocalSearch` operators.

### Home

Paints from `LibraryListCatalog.playlists` + `HomeRailCache.newest` before network (`HomeView.loadHome` ~213–251). Does not wait on library mirror. 60 s TTL skip unless force refresh.

### Gaps vs Aura “full corpus at boot”

| Aura | Drome now |
|------|-----------|
| Full songs+albums+artists at open | Light 40 albums + 200 songs after 2.5 s |
| Stamp `lastScan\|count` + 6 h mtime TTL | Only `library_sync.is_complete` / `updated_at` |
| In-memory corpus for instant fuzzy search | SQLite LIKE over whatever rows exist |
| Cap 150k; skip huge libs | Soft caps while paging (50k albums / 80k songs in LibraryView) |
| Progress UI for index | None (and Aura has none either — only `isReady` debounce) |

---

## 3. Concrete port plan

**Goal:** At session activate, eagerly ensure SQLite holds a **complete** songs/albums/artists corpus when the server scan stamp changes (or TTL expires), without delaying Home first paint.

**Do not** replace Drome’s SQLite letter-window model with Aura’s giant in-memory JSON. Reuse `LibraryIndex` + `library_*` tables. Port Aura’s **orchestration** (stamp, TTL, single-flight, parallel paging, boot kickoff).

### 3.1 Reuse / extend types

| Keep | Change |
|------|--------|
| `LibraryIndex` replace/append/search/letters | Add stamp metadata on `library_sync` (or new `library_corpus_meta` row) |
| `Song` / `Album` / `Artist` models | unchanged |
| `SubsonicClient.albumList`, `artists`, `nativeSongs`, `scanStatus` | Add `search(..., songOffset:)` for non-native song paging (Aura path) |
| `LibraryListCatalog` playlists | unchanged; do not re-inflate full song JSON catalogs |
| `LibraryMirrorSync` name/API shape | Expand `run` into full corpus; keep `@MainActor` single-flight + “no Home block” |

Optional later (out of scope for boot corpus): port `LocalSearch` + chips; wire `SearchView` to prefer it when `isComplete`.

### 3.2 Eager refresh at `AppSession` activate

Keep the existing delayed Task in `AppSession.init` (`AppEnvironment.swift:652–658`):

1. **Do not** await corpus work before Home paints.
2. Keep ≥2–2.5 s deferral (or yield until Home’s first `loadHome` painted-from-cache / started network) so rails win the connection budget.
3. Call upgraded `LibraryMirrorSync.refreshIfNeeded(session:)` (same call site).
4. Optionally also call from `DromeApp` scene `.active` (like `PodcastFeedSync`) once per cold start only — avoid competing with Home on every foreground; stamp check is cheap if short-circuited.

### 3.3 Stamp + TTL logic (Aura semantics on SQLite)

In `LibraryMirrorSync.run` (or a new `LibraryCorpusSync`):

1. `guard inflight == nil` (already).
2. `let status = try await session.client.scanStatus()`; return if `scanning == true`.
3. Optional: if `(status.count ?? 0) > 150_000`, keep light-sync only (or skip) — match Aura memory caution; SQLite can go higher if desired, but start with Aura’s cap.
4. `stamp = "\(status.lastScan ?? "")|\(status.count ?? -1)"`.
5. Read stored stamp for `serverKey`. If equal → return (corpus considered current).
6. If stamp differs but last successful **full** rebuild `updated_at` within 6 h → return (Aura mtime TTL). Still allow light newest-album append if desired.
7. Else download full corpus → `replaceSongs` / `replaceAlbums` / `replaceArtists` with `isComplete: true` → persist stamp.

Force rebuild paths: Library pull-to-refresh already clears SQLite; after clear, next `refreshIfNeeded` or tab load fills again — also clear stamp on `clearAll`.

### 3.4 Download strategy (prefer Drome APIs)

Parallel inside one background task:

| Kind | Preferred | Fallback |
|------|-----------|----------|
| Artists | `client.artists()` → flatten | — |
| Albums | paged `albumList(.alphabeticalByName, size: 500)` (4-wide like Aura) | existing LibraryView pager |
| Songs | paged `nativeSongs` (Drome strength) | paged `search("", songCount:500, songOffset:)` once client supports offset; else album-walk already in `LibraryView` |

Write progress into SQLite incrementally (`replace` first page, then `append`) so Search/Library can use partial corpus mid-build. Mark `isComplete` only when each kind finishes.

### 3.5 Progress UI

Aura has **no** LibraryIndex progress chrome — only `isReady` for search debounce.

Port that minimally:

- Add `LibraryMirrorSync.isReady(serverKey:)` / `@Published` progress on a small observable if Settings/Library want a subtitle later.
- In `SearchView.scheduleSearch`, optionally shorten local-path wait when `session.library` reports songs+albums+artists complete (mirror Aura 120 vs 350 ms) — **optional polish**, not required for boot corpus.

Do **not** add a Home-blocking spinner or splash wait.

### 3.6 Don’t block Home first paint

Invariant checklist:

- `HomeView.loadHome` keeps painting cache before network (already).
- Corpus sync never runs on the Home critical path; only delayed Task / scene follow-up.
- Cap concurrent Subsonic calls during first ~3 s after activate (existing deferral + optional `connectivity` / `setStreamingPriority`-style park while Home requests in flight).
- Library tab: if SQLite already complete from boot sync, `ensureActiveTabReady` paints letters with `forceNetwork: false` and skips fill (`loadAlbumsCatalog` / `loadFullSongCatalog` early returns when count > 0).

### 3.7 Consumers after port

| Consumer | Change |
|----------|--------|
| Search `runLocalSearch` | Automatically better once SQLite is complete at boot — no API change required |
| LibraryView | Fewer cold tab fills; still owns letter UI + pull-to-refresh clear |
| Home | Unchanged |
| CarPlay / Siri playlist cache | Unchanged (playlists catalog) |

---

## 4. Exact files / functions to change

### Must change

| File | Function / area | What |
|------|-----------------|------|
| `ios/Drome/Core/Services/LibraryMirrorSync.swift` | `refreshIfNeeded`, `run` | Replace light sync with stamp/TTL gate + full artists/albums/songs download; keep single-flight; log counts like Aura |
| `ios/Drome/App/AppEnvironment.swift` | `AppSession.init` Task ~652–658 | Keep delay; optionally pass `force: false`; comment that this is Aura-style full corpus, not light mirror |
| `ios/Drome/Core/Database/AppDatabase.swift` | new migration e.g. `v9_library_corpus_stamp` | Store `scan_stamp` (and maybe `last_full_rebuild_at`) — either columns on `library_sync` or one meta table keyed by `server_key` |
| `ios/Drome/Shared/LibraryIndex.swift` | new helpers | `corpusStamp(serverKey:)`, `setCorpusStamp(_:serverKey:)`, clear stamp in `clearAll`; optionally `isCorpusReady` = all three kinds complete |
| `ios/Drome/Core/API/SubsonicClient.swift` | `search(...)` | Add `songOffset` (and optionally album/artist offsets) for Aura-compatible empty-query paging on non-native servers |
| `ios/Drome/UI/Library/LibraryView.swift` | `refreshLibrary` / `clearAll` path | Ensure stamp cleared with index so next boot rebuilds |

### Should change (coordination)

| File | Why |
|------|-----|
| `ios/Drome/UI/Search/SearchView.swift` | Optional: use corpus-ready for debounce; prefer local-only when complete + offline |
| `ios/Drome/App/DromeApp.swift` | Optional: scene `.active` → `LibraryMirrorSync.refreshIfNeeded` if session exists (stamp no-op when fresh) |
| `ios/Drome/Core/Services/PodcastFeedSync.swift` | Doc comment only — sibling pattern |
| `ios/Drome/Shared/UITestLibraryFixtures.swift` | Mark fixtures complete + stamp so UITests don’t trigger huge sync |

### Do not change for this port

| File | Why |
|------|-----|
| `HomeView` / `HomeRailCache` | Already Aura-style rails; must stay independent of corpus |
| `LibraryListCatalog` song/album/artist JSON | Legacy; keep playlist path only |
| Aura `LocalSearch.swift` | Separate feature (operators/typos); can follow once corpus is reliable |

### Suggested implementation order

1. Migration + stamp helpers on `LibraryIndex` / `AppDatabase`.
2. Expand `LibraryMirrorSync.run` with stamp gate + full download (artists → albums → songs), incremental SQLite writes.
3. Add `songOffset` to `SubsonicClient.search`.
4. Wire clear-stamp on library refresh; keep 2.5 s deferred kickoff in `AppSession`.
5. Manual verify: cold launch → Home paints from cache immediately; after ~seconds SQLite `isComplete` true for all kinds; Search local hits full catalog offline; Library tabs open without network fill.
6. Optional Search debounce / scene `.active` polish.

### Acceptance criteria

- Cold launch with warm Home cache: first paint ≤ current Home path (no new await on corpus).
- After sync: `library_sync.is_complete = 1` for songs, albums, artists; stamp matches `getScanStatus`.
- Second launch within 6 h with unchanged stamp: no full re-download.
- After server scan changes stamp: background rebuild without user opening Library.
- Pull-to-refresh Library still forces clear + refill.
- No new modal/spinner blocking Home or RootView.
