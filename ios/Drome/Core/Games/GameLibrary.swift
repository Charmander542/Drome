#if os(iOS) || os(macOS)
import Foundation

/// Where a game's songs come from.
enum GameSource: Hashable, Sendable {
    /// Mostly songs you play, with a couple of deep cuts.
    case myMix
    case heavyRotation
    case deepCuts
    /// Anything on the server, played or not.
    case anything
    case genre(String)
    case artist(id: String, name: String)
    case playlist(id: String, name: String)
    case album(id: String, name: String)

    var title: String {
        switch self {
        case .myMix: return "My Mix"
        case .heavyRotation: return "Heavy Rotation"
        case .deepCuts: return "Deep Cuts"
        case .anything: return "Anything Goes"
        case .genre(let name): return name
        case .artist(_, let name): return name
        case .playlist(_, let name): return name
        case .album(_, let name): return name
        }
    }

    var subtitle: String {
        switch self {
        case .myMix: return "Songs you play, plus a few deep cuts"
        case .heavyRotation: return "Your most played"
        case .deepCuts: return "The ones you barely play. Worth more."
        case .anything: return "Anything on the server. Hard mode."
        case .genre: return "Genre"
        case .artist: return "Artist"
        case .playlist: return "Playlist"
        case .album: return "Album"
        }
    }

    var symbol: String {
        switch self {
        case .myMix: return "sparkles"
        case .heavyRotation: return "flame.fill"
        case .deepCuts: return "water.waves"
        case .anything: return "dice.fill"
        case .genre: return "guitars.fill"
        case .artist: return "person.wave.2.fill"
        case .playlist: return "music.note.list"
        case .album: return "square.stack.fill"
        }
    }

    var mix: GameDeck.Mix {
        switch self {
        case .heavyRotation: return .heavyRotation
        case .deepCuts: return .deepCuts
        case .anything, .genre: return .anything
        default: return .myMix
        }
    }
}

/// One Snippet round: the song, the twist, and four choices (answer
/// included) for multiple choice.
struct SnippetRound: Identifiable, Equatable, Sendable {
    let id: Int
    var track: GameTrack
    var kind: SnippetRoundKind
    var choices: [GameTrack]
}

/// Turns the listener's library into Arcade decks.
enum GameLibrary {
    static func track(from song: Song) -> GameTrack? {
        guard !song.isPreview, let duration = song.duration, duration > 0 else { return nil }
        if let genre = song.genre,
           NonMusicCatalog.isBookGenre(genre) || NonMusicCatalog.isMeditationGenre(genre) {
            return nil
        }
        return GameTrack(
            id: song.id,
            title: song.title,
            artist: song.displayArtist,
            album: song.album,
            albumId: song.albumId,
            coverArt: song.coverArt ?? song.albumId,
            year: song.year,
            genre: song.genre,
            duration: duration,
            playCount: song.playCount ?? 0)
    }

    static func tracks(from songs: [Song]) -> [GameTrack] {
        songs.compactMap(track(from:))
    }

    // MARK: Pools

    /// Today's Daily pool: songs at seeded positions in the library index,
    /// so phones with a complete index draw the same songs. Falls back to
    /// random songs on a thin or missing index (then it's just yours).
    @MainActor
    static func dailyCandidates(session: AppSession, seed: UInt64) async -> [GameTrack] {
        let library = session.library
        let serverKey = session.account.serverKey
        let fromIndex: [GameTrack] = await Task.detached(priority: .userInitiated) {
            guard let count = try? library.gameSongCount(serverKey: serverKey), count >= 40 else { return [] }
            var random = GameRandom(seed: seed)
            var positions = Set<Int>()
            let want = min(count, 90)
            var guardCount = 0
            while positions.count < want, guardCount < want * 8 {
                positions.insert(random.int(below: count))
                guardCount += 1
            }
            let songs = (try? library.gameSongs(serverKey: serverKey, positions: positions.sorted())) ?? []
            return tracks(from: songs)
        }.value
        if fromIndex.count >= 28 { return fromIndex }
        let random = (try? await session.client.randomSongs(size: 120)) ?? []
        return tracks(from: random).sorted { $0.id < $1.id }
    }

    /// Songs the listener actually plays: most played and top-rated albums,
    /// starred songs, and a random spread for deep cuts.
    @MainActor
    static func personalCandidates(session: AppSession) async -> [GameTrack] {
        let client = session.client
        async let frequent = (try? await client.albumList(type: .frequent, size: 24, timeout: 10)) ?? []
        async let highest = (try? await client.albumList(type: .highest, size: 12, timeout: 10)) ?? []
        async let starred = try? await client.starred()
        async let random = (try? await client.randomSongs(size: 80)) ?? []

        var albumIDs: [String] = []
        for album in await frequent + highest where !albumIDs.contains(album.id) {
            albumIDs.append(album.id)
        }
        var songs: [Song] = []
        await withTaskGroup(of: [Song].self) { group in
            for id in albumIDs.prefix(18) {
                group.addTask { (try? await client.album(id: id, timeout: 10))?.songs ?? [] }
            }
            for await batch in group { songs += batch }
        }
        songs += await starred?.songs ?? []
        songs += await random
        var seen = Set<String>()
        let unique = songs.filter { seen.insert($0.id).inserted }
        return tracks(from: unique).sorted { $0.id < $1.id }
    }

    /// The listener's most played artists, ranked the way Home ranks its
    /// circles (this phone's history plus the server's play counts).
    @MainActor
    static func favoriteArtists(session: AppSession, limit: Int = 12) async -> [FavoriteArtist] {
        let db = session.database
        let userKey = session.account.userKey
        async let frequent = (try? await session.client.albumList(type: .frequent, size: 100, timeout: 10)) ?? []
        let local = await Task.detached(priority: .userInitiated) {
            (try? db.playHistoryArtistAlbums(userKey: userKey)) ?? []
        }.value
        let server = await frequent.map {
            FavoriteArtists.Plays(
                artistId: $0.artistId, artist: $0.artist, albumId: $0.id, album: $0.name,
                genre: $0.genre, cover: $0.coverArt, count: $0.playCount ?? 0)
        }
        return FavoriteArtists.rank(local: local, server: server, listen: .shared, limit: limit)
    }

    @MainActor
    static func candidates(for source: GameSource, session: AppSession) async -> [GameTrack] {
        let client = session.client
        switch source {
        case .myMix, .heavyRotation, .deepCuts:
            return await personalCandidates(session: session)
        case .anything:
            return tracks(from: (try? await client.randomSongs(size: 150)) ?? [])
        case .genre(let name):
            return tracks(from: (try? await client.randomSongs(size: 120, genre: name)) ?? [])
        case .artist(let id, let name):
            let library = session.library
            let serverKey = session.account.serverKey
            let indexed: [Song] = await Task.detached(priority: .userInitiated) {
                (try? library.songs(matchingArtistId: id, name: name, serverKey: serverKey)) ?? []
            }.value
            if indexed.count >= 5 { return tracks(from: indexed).sorted { $0.id < $1.id } }
            return tracks(from: (try? await client.topSongs(artistName: name, count: 40, timeout: 10)) ?? [])
        case .playlist(let id, _):
            return tracks(from: (try? await client.playlist(id: id))?.songs ?? [])
        case .album(let id, _):
            return tracks(from: (try? await client.album(id: id, timeout: 10))?.songs ?? [])
        }
    }

    /// Wrong answers come from a wider pool than one playlist or album, so
    /// small sources still get four choices.
    @MainActor
    static func padForChoices(_ pool: [GameTrack], session: AppSession) async -> [GameTrack] {
        let artists = Set(pool.map { GameDeck.artistKey($0.artist) })
        guard artists.count < 12 else { return pool }
        let extra = tracks(from: (try? await session.client.randomSongs(size: 60)) ?? [])
        var seen = Set(pool.map(\.id))
        return pool + extra.filter { seen.insert($0.id).inserted }
    }

    // MARK: Snippet decks

    /// Rounds for a plan. Year rounds need a year; when the picked song has
    /// none it trades places with one that does, or plays as a normal round.
    static func snippetRounds(
        candidates: [GameTrack],
        choicePool: [GameTrack],
        plan: [SnippetRoundKind],
        seed: UInt64,
        mix: GameDeck.Mix,
        neutralRarity: Bool,
        sameArtist: Bool = false
    ) -> [SnippetRound] {
        var picked = GameDeck.pick(candidates, count: plan.count, seed: seed, mix: mix, perArtist: 1)
        guard !picked.isEmpty else { return [] }
        var kinds = Array(plan.prefix(picked.count))
        for (index, kind) in kinds.enumerated() where kind == .year && picked[index].year == nil {
            if let swap = picked.indices.first(where: { $0 > index && picked[$0].year != nil && kinds[$0] != .year }) {
                picked.swapAt(index, swap)
            } else {
                kinds[index] = .hook
            }
        }
        var random = GameRandom(seed: seed ^ 0xA5A5_5A5A_F00D_BEEF)
        let pool = GameDeck.eligible(choicePool)
        return picked.enumerated().map { index, track in
            var track = track
            let kind = kinds[index]
            track.clipStart = GameDeck.clipStart(duration: track.duration, fromTop: kind == .intro, random: &random)
            if neutralRarity { track.rarity = .heavyRotation }
            var wrong = GameDeck.distractors(
                for: track, from: pool, byArtist: kind.answersArtist,
                sameArtist: sameArtist, random: &random)
            if wrong.count < 3 {
                // A tiny album: top up with other artists rather than show two choices.
                let more = GameDeck.distractors(
                    for: track, from: pool.filter { candidate in !wrong.contains { $0.id == candidate.id } },
                    count: 3 - wrong.count, byArtist: kind.answersArtist, avoiding: wrong, random: &random)
                wrong += more
            }
            let choices = random.shuffled([track] + wrong)
            return SnippetRound(id: index, track: track, kind: kind, choices: choices)
        }
    }

    /// Rebuilds a friend's Snippet from a challenge: same songs, clip starts,
    /// twists and point values. Choices are drawn fresh from this library.
    @MainActor
    static func snippetRounds(
        challenge: GameChallenge,
        session: AppSession
    ) async -> [SnippetRound] {
        let resolved = await resolve(challenge.rounds, session: session)
        guard !resolved.isEmpty else { return [] }
        let pool = await padForChoices(resolved, session: session)
        var random = GameRandom(seed: GameRandom.seed(challenge.encodedToken ?? challenge.from))
        let eligible = GameDeck.eligible(pool)
        // A one-artist game (an artist, an album) keeps its choices to that
        // artist, or every round would have one obvious answer.
        let sameArtist = resolved.count > 1 && Set(resolved.map { GameDeck.artistKey($0.artist) }).count == 1
        return resolved.enumerated().map { index, track in
            var kind = challenge.rounds[index].kind ?? .hook
            // This library's copy may have no year; a year round would be a dead end.
            if kind == .year, track.year == nil { kind = .hook }
            var wrong = GameDeck.distractors(
                for: track, from: eligible, byArtist: kind.answersArtist,
                sameArtist: sameArtist, random: &random)
            if wrong.count < 3 {
                let more = GameDeck.distractors(
                    for: track, from: eligible.filter { candidate in !wrong.contains { $0.id == candidate.id } },
                    count: 3 - wrong.count, byArtist: kind.answersArtist, avoiding: wrong, random: &random)
                wrong += more
            }
            return SnippetRound(id: index, track: track, kind: kind, choices: random.shuffled([track] + wrong))
        }
    }

    /// Challenge rounds → tracks, in order. Missing songs drop the whole
    /// challenge (a different server); callers show "not on your server".
    @MainActor
    static func resolve(_ rounds: [GameChallenge.Round], session: AppSession) async -> [GameTrack] {
        let library = session.library
        let serverKey = session.account.serverKey
        var result: [GameTrack] = []
        for round in rounds {
            var song: Song? = await Task.detached(priority: .userInitiated) {
                try? library.song(serverKey: serverKey, id: round.id)
            }.value
            if song == nil {
                song = try? await session.client.song(id: round.id)
            }
            guard let song, var track = track(from: song) else { return [] }
            track.clipStart = Double(round.t) / 10
            track.rarity = round.rarity ?? .regular
            result.append(track)
        }
        return result
    }
}
#endif
