# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Boop (internal codename: Drome) is a native iOS streaming client for self-hosted Navidrome music servers, plus a Go companion backend for playlist wishlist management. It supports multiple platforms: iOS and iPadOS (Drome target), macOS (DromeMac, product "Boop"), tvOS (DromeTV), watchOS (DromeWatch), and includes widgets and iMessage integration.

**iPad and Mac layout:** `ios/Drome/UI/Wide/` is the sidebar layout (after Aura's Mac app): a `NavigationSplitView` sidebar, the shared pages in the detail column, an Up Next pane and a player bar along the foot. `RootView` uses it on the Mac and on an iPad in a regular-width window; iPhones and narrow iPad splits keep `MainTabView`.

**Mac target:** DromeMac compiles the whole `ios/Drome` folder (minus CarPlay, Siri, widgets, the Watch bridge, iMessage, onboarding and `MainTabView`; see its exclusion list in the project) plus `ios/DromeMac/`. `ios/DromeMac/Platform/` maps UIKit names onto AppKit (`UIImage` = `NSImage`, `UIColor` = `NSColor`, the image renderer, `UIApplication`, scenes / windows, `AVAudioSession`, iOS-only SwiftUI modifiers) under `#if os(macOS)`, so shared files build unchanged. In shared code, import UIKit as `#if canImport(UIKit) import UIKit #else import AppKit #endif`; a feature file guarded `#if os(iOS)` is invisible to the Mac, so use `#if os(iOS) || os(macOS)` for anything the Mac should have. A UIKit-only bridge gets a Mac version in an `#if os(macOS) … #else … #endif` pair.

**iCloud sync:** `ios/Drome/Shared/CloudSync.swift` keeps a listener's devices in step through iCloud's key-value store; the iPhone, iPad, Mac and Apple TV apps share one store because they share one bundle ID. What travels: settings on the allowlist in `CloudSettingsPolicy` (`CloudSyncModels.swift`; anything not listed stays on the device, so add a new setting there if it should follow the listener), Tune Your Taste picks and early skips per account (`CloudTaste`), and podcast subscriptions and episode positions (`CloudPodcasts`). The library, playlists, ratings, plays and audiobook positions already sync through Navidrome. Settings → Connections → Sync with iCloud turns it off on a device.

**Naming:** the app is branded **Boop** (home-screen label "Boop"); user-visible text should say Boop. The old name **Drome** is kept on purpose in internal identifiers: Xcode target and scheme names, the `ios/Drome/` folders, bundle IDs (`drome.app*`), the `drome://` URL scheme, the `group.drome.app` app group, Application Support folder names, `DROME_*` server settings, `X-Drome-*` headers, `#DROME-MANAGED` playlist markers, and Swift type names. Don't rename those without a migration plan.

The iOS app uses SwiftUI with a modular architecture separating Core (business logic), UI (views), and Shared (utilities). The Go backend handles Spotify link resolution, music downloads, and device pairing.

## Build System & Commands

**iOS App** — Uses Xcode with multiple build targets.

```bash
# Build iOS app (Debug scheme)
xcodebuild -scheme Drome -configuration Debug

# Build for tvOS
xcodebuild -scheme DromeTV -configuration Debug

# Build the Mac app (macOS 26+)
xcodebuild -scheme DromeMac -configuration Debug -destination generic/platform=macOS

# Build for watchOS (Simulator)
xcodebuild -scheme "Drome (Watch Sim)" -configuration Debug

# List all available schemes
xcodebuild -list -project ios/Drome.xcodeproj
```

**Running the iOS app:**

```bash
# Launch on simulator
xcodebuild -scheme Drome -configuration Debug -destination generic/platform=iOS

# Install on connected device (signing must be configured)
xcodebuild -scheme Drome -configuration Debug -destination generic/platform=iOS install
```

**Go Backend** — Companion server for wishlist/downloads.

```bash
# Build Go server
cd server && go build -o drome-server

# Run tests in server
cd server && go test ./... -v

# Run specific test
cd server && go test -run TestNamePattern -v

# Docker compose for full stack
docker compose up -d --build
```

## Testing

**Unit Tests** — Compiled with `swiftc` (not XCTest framework).

```bash
# Library identity tests
ios/scripts/run-library-identity-tests.sh

# Playback resilience tests  
ios/scripts/run-playback-resilience-tests.sh

# New picks policy tests
ios/scripts/run-new-picks-policy-tests.sh

# Taste steering tests (skips + Tune Your Taste)
ios/scripts/run-taste-steering-tests.sh

# Meditation / audiobook albums kept out of music (NonMusicCatalog)
ios/scripts/run-non-music-catalog-tests.sh

# Meditation sessions: voice + background layers, export stamps, one sound in several lengths
ios/scripts/run-meditation-pairing-tests.sh

# Vibe Tuner engine (listener seeds, genre lanes, energy, per-vibe skips)
ios/scripts/run-vibe-engine-tests.sh

# Vibe Tuner: one person per station (credit names, photo fingerprints)
ios/scripts/run-person-match-tests.sh

# Season / holiday / weather Made for you cards (MixMoments)
ios/scripts/run-mix-moments-tests.sh

# Home: Your favorite artists ranking + Random albums (never meditation)
ios/scripts/run-home-shelves-tests.sh

# ReplayGain levelling (Navidrome placeholders, album gain from track gains) + tagged BPM crossfades
ios/scripts/run-replay-gain-tests.sh

# Arcade games engine (Snippet scoring, decks, answer matching, Blind Rank, challenge links incl. karaoke, party, Bigger Hit + Deezer popularity matching, Year drop reveal, Daily dates, Cover Peek boards / decks / placeholder covers)
ios/scripts/run-games-tests.sh

# Karaoke scoring (pitch tracker, melody files, note judging, lag calibration, vibrato / slides, rap mode, party turns, voice match)
ios/scripts/run-karaoke-tests.sh

# Listen cards (book/episode picks, descriptions, HTML cleanup, caching)
ios/scripts/run-listen-cards-tests.sh

# Radio directory (stream cleanup, dedupe, shelves, labels)
ios/scripts/run-radio-directory-tests.sh

# Concerts (artist matching, Ticketmaster / MusicBrainz / companion parsing, dates, distance)
ios/scripts/run-concerts-tests.sh

# Recommended podcasts and audiobooks (Apple genres, title / author matching, chart parsing, pick pipelines)
ios/scripts/run-listen-recs-tests.sh

# Audiobook read-along (EPUB / ZIP reading, sentence lines, lining speech up with the text, saved timings, per-book store)
ios/scripts/run-read-along-tests.sh

# Clean mode (masking swear words in lyrics, skipping explicit songs)
ios/scripts/run-clean-mode-tests.sh

# iCloud sync (which settings travel, taste / podcast merges)
ios/scripts/run-cloud-sync-tests.sh

# Lyrics timing tests
ios/scripts/test-lyrics-timing.sh
```

**CI** — `.github/workflows/apple-build.yml` compiles iOS (iPhone + iPad), tvOS and macOS unsigned on GitHub's Intel `macos-26-intel` runners (Xcode 26.6; the Apple-silicon pool often has no capacity) and runs every `ios/scripts/run-*-tests.sh`. The job log's "Errors" group lists every compiler error. iOS 27-only SDK calls are fenced with `#if compiler(>=6.4)` so the Xcode 26 runners can build them. A branch ending in `-macos` builds only the Mac app (quick Mac-only fixes); a branch ending in `-shots` runs `.github/workflows/apple-screenshots.yml` instead, which launches the iPad and Mac apps offline on the UI-test fixture library (`-UITestWalk -UITestSkipOnboarding`, plus `-UITestOpenNowPlaying`, `-UITestOpenAlbum`, `-UITestOpenArtist` or `-UITestOpenPlaylist` to open those pages; `ios/scripts/ci-screenshots-*.sh`) and uploads screenshots of the sidebar layout as an artifact. `.github/workflows/testflight.yml` archives the iPhone / iPad, Mac and Apple TV apps and uploads them to TestFlight: run it from the Actions tab, or push a branch ending in `-testflight`. The three apps share one bundle ID (`drome.app`) and one App Store record, so they're one purchase. Signing is automatic through the App Store Connect API key in the `ASC_KEY_ID` / `ASC_ISSUER_ID` / `ASC_KEY_P8` secrets, and the build number is one more than the highest on App Store Connect (`ios/scripts/asc-next-build.py`). The Mac app is sandboxed for this (`ios/DromeMac/DromeMac.entitlements`). CI signs archives with one shared development certificate (`CI_DEV_CERT_P12` / `CI_DEV_CERT_PASSWORD`); the upload re-signs with Apple's cloud-managed distribution certificate.

**UI Tests** — Use XCTest with the DecisionTree approach for complex user flows.

```bash
# Run UI tests
xcodebuild -scheme Drome -configuration Debug test

# Run specific UI test
xcodebuild -scheme Drome -configuration Debug test -testNamePattern "OnboardingWalk"
```

**Go Tests** — Standard Go testing.

```bash
cd server && go test ./... -v

# Audio tagger (BPM / ReplayGain / MOOD tags); ffmpeg / Essentia parts skip when missing
python3 server/audio_tag_test.py

# Meditation tagger titles (layers vs lengths); mutagen is stubbed when missing
python3 server/meditation_tag_test.py

# Karaoke melody (pitch → notes → key) + separator melody / voice extras; numpy / ffmpeg / SwiftF0 parts skip when missing
python3 server/karaoke_melody_test.py
```

## Code Architecture

### iOS App Structure

```
ios/Drome/
├── App/                    # AppDelegate, DromeApp, AppEnvironment (DI container)
├── Core/                   # Business logic layer
│   ├── API/                # Network clients (SubsonicClient, WishlistClient, LRCLIBClient)
│   ├── Auth/               # Authentication & LibraryIdentity
│   ├── Database/           # GRDB-based local database (AppDatabase)
│   ├── Models/             # Subsonic & Podcast data models
│   ├── Player/             # PlayerEngine, AudioFX, PlaybackResilience, StreamCache
│   ├── Services/           # Business logic (DownloadManager, ImageLoader, etc.)
│   └── Connect/            # Multi-device pairing protocol
├── Shared/                 # Shared utilities across app
│   ├── LibraryIndex.swift  # Searchable index of library
│   ├── PlaylistOrderStore  # User playlist ordering
│   ├── ImageLoader.swift   # Image caching & async loading
│   └── PlaybackPreferences # Playback state persistence
└── UI/                     # Feature-organized UI layer
    ├── Player/             # Now playing, mini player, full player
    ├── Library/            # Albums, artists, playlists, search
    ├── Home/               # Home rail, made-for-you mixes
    ├── Search/             # Search with recent searches store
    ├── Components/         # Reusable UI components
    └── Settings/           # Configuration & onboarding
```

### Data Flow

**Music Playback:**
PlayerEngine (Core/Player) → AVFoundation audio session → StreamCache buffers URL streams from SubsonicClient → PlaybackResilience handles network failures and recovery.

**Local Data:**
AppDatabase (GRDB) stores:
- User preferences (PlaybackPreferences, etc.)
- Playlist ordering (PlaylistOrderStore)
- Downloaded tracks metadata
- Recent search history (RecentSearchesStore)

**Remote Data:**
SubsonicClient communicates with Navidrome using Subsonic protocol (u/t/s auth params).
WishlistClient communicates with companion Go backend for wishlist/download operations.

**Image Loading:**
ImageLoader with StreamCache-backed HTTP caching for album art and covers.
New CachedAsyncImage component wraps AsyncImage with disk cache support.

### Architecture Patterns

**Reactive State:** Most views use @StateObject, @EnvironmentObject, @ObservedRealmResults, or manual @State with onReceive.

**Networking:** URLSession-based with custom ServerTrustDelegate for self-signed certificates.

**Audio:** AVPlayer for playback with custom session management (AudioFocus) and effects (AudioFX).

**Database:** GRDB with type-safe queries. Single AppDatabase instance per app lifetime.

**Caching:** Three-tier approach:
  1. In-memory StreamCache for recent HTTP requests
  2. ImageCache (new) for image files
  3. GRDB for structured data

## Important Files & Their Purpose

| File | Purpose |
|------|---------|
| `ios/Drome/Core/Player/PlayerEngine.swift` | Core audio playback state machine (~250KB) |
| `ios/Drome/Core/Database/AppDatabase.swift` | GRDB database setup and queries |
| `ios/Drome/Shared/ImageLoader.swift` | Async image loading with caching |
| `ios/Drome/Core/API/SubsonicClient.swift` | Navidrome/Subsonic protocol implementation |
| `ios/Drome/App/AppEnvironment.swift` | Dependency injection container |
| `server/download.go` | Spotify → Mornye download orchestration |
| `server/handlers.go` | HTTP endpoint handlers for wishes/downloads |

## Development Notes

**Local Testing:** Most Swift code can be tested standalone with `swiftc`. Complex Player or database logic benefits from unit tests in `ios/scripts/test-*.swift`.

**UI Changes:** SwiftUI views are live-previewed. Test in simulator for real behavior (network calls, database state, audio playback).

**Network Issues:** Subsonic protocol requires auth (u=user, t=token, s=salt). Self-signed certificates are accepted via ServerTrustDelegate.

**Audio Background Modes:** App has entitlements for audio playback and CarPlay. PlayerEngine handles remote command center integration.

**Multi-Target:** Code shared across iOS/tvOS/Watch must be platform-agnostic. Use conditional compilation (#if os(iOS)) sparingly.

**Companion Backend:** Requires Docker environment for full testing (Navidrome + Mornye + Go server). See `docker-compose.yml` and `.env.example`.

## File Conventions

- Swift files use 4-space indentation
- Class/struct names are PascalCase
- Function/property names are camelCase
- Computed properties and simple methods prefer multi-line expressions
- Tests are stored in `ios/scripts/` and compiled with `swiftc -parse-as-library`

## Common Tasks

| Task | Command |
|------|---------|
| Add new Subsonic endpoint | Edit `Core/API/SubsonicClient.swift` → add method following enum-based routing pattern |
| Add local setting | Add property to `Shared/PlaybackPreferences.swift` → persist via AppDatabase @AppStorage |
| Add image caching | Use new `CachedAsyncImage` component in `Components/CachedAsyncImage.swift` |
| Fix playback bug | Check `Core/Player/PlayerEngine.swift` state machine + `PlaybackResilience.swift` for recovery logic |
| Add download feature | Extend `Core/Services/DownloadManager.swift` → communicate via WishlistClient |
| Debug database issue | Check `Core/Database/AppDatabase.swift` for query and use GRDB's `.debugPrint()` |

## Git Workflow

- Recent work is on main; feature branches use `cursor/` prefix (e.g., `cursor/near-end-stall-advance-97c2`)
- Commits are squashed into main via PRs
- Each PR is reviewed before merge; no direct pushes to main

## External Dependencies

- **GRDB.swift** (local in `ios/Vendor/GRDB.swift`)
- **Subsonic protocol** (implemented in Core/API)
- **Navidrome** (music server, requires network)
- **Mornye** (audio downloader, run via companion server)
- **LyricSync** (LRCLIB API for synced lyrics)
- **Spotify OAuth** (wishlist link resolution via oEmbed)
