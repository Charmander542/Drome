import Foundation

// Boop Arcade rules (Core/Games/GameEngine.swift): seeded picks, scoring,
// forgiving answers, Blind Rank, challenge links, party scoring, the Year
// drop reveal and Daily dates. Bigger Hit (BiggerHitEngine.swift) and its
// Deezer lookups (SongPopularity.swift). Cover Peek (CoverPeekEngine.swift).

@main
struct GameEngineTests {
    static var failures = 0

    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        if condition() {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)")
        }
    }

    static func track(_ id: String, _ title: String, _ artist: String,
                      plays: Int = 3, duration: Int = 210,
                      genre: String? = "Indie", year: Int? = 2012) -> GameTrack {
        GameTrack(id: id, title: title, artist: artist, album: "Album", albumId: "al-\(id)",
                  coverArt: nil, year: year, genre: genre, duration: duration, playCount: plays)
    }

    static func library() -> [GameTrack] {
        (0..<60).map { index in
            track("s\(index)", "Song Number \(index)", "Artist \(index % 20)",
                  plays: index % 10 == 0 ? 0 : (index * 7) % 50,
                  genre: index % 2 == 0 ? "Indie" : "Soul",
                  year: 1990 + index % 30)
        }
    }

    static func main() async {
        randomness()
        decks()
        scoring()
        answers()
        blindRank()
        challenges()
        party()
        popularityMatching()
        biggerHit()
        biggerHitDeck()
        yearVerdict()
        dailyDates()
        coverPeekBoard()
        coverPeekDeck()
        coverPlaceholders()
        await popularityService()
        if failures > 0 {
            print("\n\(failures) failure(s)")
            exit(1)
        }
        print("\nAll game engine tests passed")
    }

    static func randomness() {
        var a = GameRandom(seed: 42)
        var b = GameRandom(seed: 42)
        var c = GameRandom(seed: 43)
        let seqA = (0..<5).map { _ in a.next() }
        let seqB = (0..<5).map { _ in b.next() }
        let seqC = (0..<5).map { _ in c.next() }
        check(seqA == seqB, "same seed, same numbers")
        check(seqA != seqC, "different seed, different numbers")

        var s1 = GameRandom(seed: 7)
        var s2 = GameRandom(seed: 7)
        check(s1.shuffled(Array(0..<20)) == s2.shuffled(Array(0..<20)), "seeded shuffle repeats")

        var u = GameRandom(seed: 9)
        check((0..<500).allSatisfy { _ in let x = u.unit(); return x >= 0 && x < 1 }, "unit stays in 0..<1")
        check(GameRandom.seed("abc") == GameRandom.seed("abc") && GameRandom.seed("abc") != GameRandom.seed("abd"),
              "string seeds are stable and distinct")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let morning = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 8))!
        let night = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 23))!
        let tomorrow = calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 8))!
        check(GameRandom.dailySeed(serverKey: "srv", date: morning, calendar: calendar)
              == GameRandom.dailySeed(serverKey: "srv", date: night, calendar: calendar),
              "daily seed holds all day")
        check(GameRandom.dailySeed(serverKey: "srv", date: morning, calendar: calendar)
              != GameRandom.dailySeed(serverKey: "srv", date: tomorrow, calendar: calendar),
              "daily seed changes the next day")
        check(GameRandom.dailySeed(serverKey: "a", date: morning, calendar: calendar)
              != GameRandom.dailySeed(serverKey: "b", date: morning, calendar: calendar),
              "each server has its own daily")
        let first = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 12))!
        check(GameRandom.dailyNumber(date: first, calendar: calendar) == 1, "daily #1 is Dec 1")
        check(GameRandom.dailyNumber(date: morning, calendar: calendar) == 16, "daily #16 is Dec 16")
    }

    static func decks() {
        let messy = [
            track("a", "Hey Jude", "The Beatles"),
            track("b", "Hey Jude (Remastered 2015)", "Beatles"),
            track("c", "Intro", "Someone", duration: 40),
            track("d", "!!!", "Punct"),
            track("e", "Hey Jude", "Wilson Pickett"),
        ]
        let kept = GameDeck.eligible(messy).map(\.id)
        check(kept == ["a", "e"], "eligible drops short, symbol-only and duplicate songs (got \(kept))")

        let tiers = GameDeck.assignRarity([
            track("1", "A", "x", plays: 0), track("2", "B", "x", plays: 1),
            track("3", "C", "x", plays: 5), track("4", "D", "x", plays: 9),
            track("5", "E", "x", plays: 40), track("6", "F", "x", plays: 60),
        ])
        let rarity = Dictionary(uniqueKeysWithValues: tiers.map { ($0.id, $0.rarity) })
        check(rarity["1"] == .fresh, "never played is fresh")
        check(rarity["2"] == .deepCut, "least played is a deep cut")
        check(rarity["6"] == .heavyRotation, "most played is heavy rotation")
        check(rarity["4"] == .regular, "middle is regular")

        let pool = library()
        let picked = GameDeck.pick(pool, count: 7, seed: 99)
        let again = GameDeck.pick(pool, count: 7, seed: 99)
        let other = GameDeck.pick(pool, count: 7, seed: 100)
        check(picked.count == 7, "picks seven")
        check(picked.map(\.id) == again.map(\.id), "same seed, same deck")
        check(picked.map(\.id) != other.map(\.id), "different seed, different deck")
        check(Set(picked.map(\.artist)).count == 7, "one song per artist")
        check(!picked.contains { $0.rarity == .fresh }, "my mix skips never-played songs when it can")
        check(picked.filter { $0.rarity == .deepCut }.count == 2, "my mix has two deep cuts in seven")

        let tiny = [track("t1", "One", "Solo"), track("t2", "Two", "Solo"), track("t3", "Three", "Solo")]
        check(GameDeck.pick(tiny, count: 3, seed: 1).count == 3, "small library repeats an artist rather than cut the game")
        check(GameDeck.pick(pool, count: 0, seed: 1).isEmpty, "zero count is empty, not a crash")

        var random = GameRandom(seed: 5)
        let starts = (0..<200).map { _ in GameDeck.clipStart(duration: 200, fromTop: false, random: &random) }
        check(starts.allSatisfy { $0 >= 56 && $0 <= 124 }, "clips start in the body of the song")
        check(GameDeck.clipStart(duration: 200, fromTop: true, random: &random) == 0, "intro clips start at 0")
        let short = (0..<50).map { _ in GameDeck.clipStart(duration: 75, fromTop: false, random: &random) }
        check(short.allSatisfy { $0 + 16 <= 75 }, "even short songs fit the longest reveal")

        let answer = pool[2]
        let wrong = GameDeck.distractors(for: answer, from: pool, random: &random)
        check(wrong.count == 3, "three wrong choices")
        check(!wrong.contains { $0.artist == answer.artist }, "no wrong choice shares the answer's artist")
        check(Set(wrong.map(\.title)).count == 3, "wrong choices are distinct")
        let byArtist = GameDeck.distractors(for: answer, from: pool, byArtist: true, random: &random)
        check(Set(byArtist.map(\.artist)).count == 3, "artist rounds offer three other artists")
        let album = (1...8).map { track("al\($0)", "Album Song \($0)", "One Band") }
        let sameArtist = GameDeck.distractors(for: album[0], from: album + pool, sameArtist: true, random: &random)
        check(sameArtist.count == 3 && sameArtist.allSatisfy { $0.artist == "One Band" && $0.id != "al1" },
              "one-artist games draw wrong titles from that artist")
    }

    static func scoring() {
        check(SnippetScoring.points(kind: .hook, step: 0, rarity: .heavyRotation, streak: 1, choices: false) == 1000,
              "first-second answer is 1000")
        check(SnippetScoring.points(kind: .hook, step: 0, rarity: .heavyRotation, streak: 1, choices: true) == 600,
              "multiple choice is worth 60%")
        check(SnippetScoring.points(kind: .hook, step: 0, rarity: .deepCut, streak: 1, choices: false) == 1600,
              "deep cuts are worth more")
        check(SnippetScoring.points(kind: .hook, step: 3, rarity: .heavyRotation, streak: 1, choices: false) == 450,
              "later reveals are worth less")
        check(SnippetScoring.points(kind: .hook, step: 9, rarity: .regular, streak: 1, choices: false) == 0,
              "no points past the last reveal")
        check(SnippetScoring.points(kind: .flash, step: 0, rarity: .heavyRotation, streak: 1, choices: false) == 2000,
              "flash doubles")
        check(SnippetScoring.streakMultiplier(1) == 1.0 && SnippetScoring.streakMultiplier(3) == 1.2
              && SnippetScoring.streakMultiplier(20) == 1.5, "streak builds to 1.5x")
        check(SnippetScoring.yearPoints(guess: 1999, actual: 1999) == 1000, "exact year is 1000")
        check(SnippetScoring.yearPoints(guess: 2001, actual: 1999) == 550, "two years off is 550")
        check(SnippetScoring.yearPoints(guess: 2010, actual: 1999) == 0, "a decade off is nothing")
        check(SnippetScoring.dailyPlan.count == 7, "the daily has seven rounds")
        let quick = SnippetScoring.quickPlan(count: 7, hasYears: true)
        check(quick.count == 7 && quick.contains(.year) && quick.contains(.artist) && quick.first == .intro,
              "quick play mixes in an intro, artist and year round")
        check(!SnippetScoring.quickPlan(count: 7, hasYears: false).contains(.year), "no year round without years")
    }

    static func answers() {
        check(GameAnswer.titleMatches("hey jude", "Hey Jude (Remastered 2015)"), "ignores versions and case")
        check(GameAnswer.titleMatches("Hey Jud", "Hey Jude"), "forgives one typo")
        check(GameAnswer.titleMatches("bohemian rapsody", "Bohemian Rhapsody"), "forgives a missing letter in a long title")
        check(GameAnswer.titleMatches("Less I Know the Better", "The Less I Know The Better"), "leading 'the' optional")
        check(GameAnswer.titleMatches("Crazy in Love", "Crazy In Love (feat. Jay-Z)"), "ignores features")
        check(!GameAnswer.titleMatches("Hey", "Hey Jude"), "a fragment isn't the song")
        check(!GameAnswer.titleMatches("Yesterday", "Let It Be"), "a different song is wrong")
        check(!GameAnswer.titleMatches("Hall", "Halo"), "short titles must be exact")
        check(!GameAnswer.titleMatches("", "Halo"), "empty guess is wrong")
        // The article is a whole word, not leading letters.
        check(!GameAnswer.titleMatches("Men", "Amen"), "'Men' isn't 'Amen'")
        check(!GameAnswer.titleMatches("Gain", "Again"), "'Gain' isn't 'Again'")
        check(!GameAnswer.titleMatches("Rapy", "Therapy"), "'Rapy' isn't 'Therapy'")
        check(GameAnswer.titleMatches("Day in the Life", "A Day in the Life"), "leading 'a' optional")
        check(GameAnswer.titleMatches("The Less I Know the Better", "Less I Know the Better"), "extra 'the' on the guess is fine")
        check(GameAnswer.dropLeadingArticle("The") == "The", "a title that's only 'The' stays")

        check(GameAnswer.artistMatches("beatles", "The Beatles"), "artist ignores 'The'")
        check(GameAnswer.artistMatches("Beyonce", "Beyoncé feat. JAY-Z"), "lead artist is enough")
        check(GameAnswer.artistMatches("Simon and Garfunkel", "Simon & Garfunkel"), "& and 'and' match")
        check(GameAnswer.artistMatches("Radiohed", "Radiohead"), "artist forgives a typo")
        check(GameAnswer.artistMatches("Earth Wind and Fire", "Earth, Wind & Fire"), "commas don't matter")
        check(!GameAnswer.artistMatches("Blur", "Bloc Party"), "different artist is wrong")
    }

    static func blindRank() {
        let five = (1...5).map { track("b\($0)", "Track \($0)", "Band \($0)") }
        var game = BlindRank(tracks: five)
        check(game.current?.id == "b1" && !game.isFinished, "starts on the first song")
        check(game.place(inSlot: 2), "first song takes #3")
        check(!game.place(inSlot: 2), "a taken slot is refused")
        check(game.current?.id == "b2", "the refused placement doesn't advance")
        game.place(inSlot: 0)
        game.place(inSlot: 4)
        game.place(inSlot: 1)
        check(!game.isFinished, "one song still to place")
        game.place(inSlot: 3)
        check(game.isFinished && game.current == nil, "five placed ends the game")
        check(game.ranking == ["b2", "b4", "b1", "b5", "b3"], "ranking reads #1 down (got \(game.ranking))")
        check(!game.place(inSlot: 0), "nothing places after the end")

        let restored = BlindRank.finished(tracks: five, ranking: game.ranking)
        check(restored?.ranking == game.ranking && restored?.isFinished == true, "a friend's ranking restores")
        check(BlindRank.finished(tracks: five, ranking: ["b1"]) == nil, "an incomplete ranking is rejected")

        let ids = five.map(\.id)
        check(BlindRank.match(ids, ids) == 100, "identical rankings match 100%")
        check(BlindRank.match(ids, ids.reversed()) == 0, "reversed rankings match 0%")
        check(BlindRank.match(ids, ["b2", "b1", "b3", "b4", "b5"]) == 83, "one neighbour swap is a close match")
        check(BlindRank.match(ids, ["x", "b2", "b3", "b4", "b5"]) == 0, "different songs can't be compared")
        let moves = BlindRank.moves(ids, ["b2", "b1", "b3", "b4", "b5"])
        check(moves["b1"] == 1 && moves["b2"] == -1 && moves["b3"] == 0, "moves show who ranked what higher")
    }

    static func challenges() {
        let challenge = GameChallenge(
            kind: .snippet,
            rounds: [
                .init(id: "song-1", t: 735, kind: .hook, rarity: .deepCut),
                .init(id: "song-2", t: 0, kind: .intro, rarity: .regular),
            ],
            from: "Sam", server: GameChallenge.serverFingerprint("https://music.example"),
            points: [1600, 0], steps: [0, -1], choices: false, label: "Daily #16")
        guard let url = challenge.url else {
            check(false, "challenge builds a link")
            return
        }
        check(url.scheme == "drome" && url.host == "game", "link is drome://game")
        check(GameChallenge.from(url: url) == challenge, "link round-trips")
        check(GameChallenge.from(url: url)?.total == 1600, "total adds the rounds")
        let web = URL(string: "https://boop.example/g?c=\(challenge.encodedToken ?? "")")!
        check(GameChallenge.from(url: web) == challenge, "share-page links carry the same challenge")
        check(GameChallenge.from(url: URL(string: "drome://album?c=\(challenge.encodedToken ?? "")")!) == nil,
              "other drome:// routes aren't challenges")
        check(GameChallenge.decode(token: "not-a-challenge") == nil, "garbage is rejected")
        let fourSongs = GameChallenge(kind: .blindRank,
                                      rounds: (1...4).map { .init(id: "s\($0)", t: 600) },
                                      from: "Sam", server: "x", ranking: ["s1", "s2", "s3", "s4"])
        check(fourSongs.encodedToken.flatMap(GameChallenge.decode(token:)) == nil, "blind rank needs five songs")
        check(GameChallenge.serverFingerprint("HTTPS://Music.Example") == GameChallenge.serverFingerprint("https://music.example"),
              "server fingerprint ignores case")
        check((challenge.url?.absoluteString.count ?? 999) < 600, "a two-round link stays short")
        check(!(challenge.encodedToken.flatMap { Data(base64Encoded: base64($0)) }
            .flatMap { String(data: $0, encoding: .utf8) }?.contains("karaoke") ?? true),
              "a link without karaoke doesn't carry the field")
        karaokeChallenges()
    }

    /// Undoes the URL-safe base64 the links use.
    static func base64(_ token: String) -> String {
        var text = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        return text
    }

    static func karaokeChallenges() {
        let sung = GameChallenge(
            kind: .karaoke,
            rounds: [.init(id: "song-9", t: 0)],
            from: "Sam", server: GameChallenge.serverFingerprint("https://music.example"),
            points: [8734], label: "Hard · key +2",
            karaoke: .init(difficulty: "hard", key: 2, title: "Dreams", artist: "Fleetwood Mac"))
        guard let url = sung.url else {
            check(false, "karaoke challenge builds a link")
            return
        }
        let back = GameChallenge.from(url: url)
        check(back == sung, "karaoke link round-trips")
        check(back?.karaoke?.key == 2 && back?.karaoke?.difficulty == "hard", "difficulty and key travel")
        check(back?.total == 8734, "the score travels ×100")

        func decodes(_ challenge: GameChallenge) -> Bool {
            challenge.encodedToken.flatMap(GameChallenge.decode(token:)) != nil
        }
        var missing = sung
        missing.karaoke = nil
        check(!decodes(missing), "karaoke needs its song details")
        var twoSongs = sung
        twoSongs.rounds.append(.init(id: "song-10", t: 0))
        check(!decodes(twoSongs), "karaoke is one song")
        var noScore = sung
        noScore.points = []
        check(!decodes(noScore), "karaoke carries one score")
        var tooHigh = sung
        tooHigh.points = [10_001]
        check(!decodes(tooHigh), "a score over 100 is rejected")
        var badLevel = sung
        badLevel.karaoke?.difficulty = "impossible"
        check(!decodes(badLevel), "unknown difficulty is rejected")
        var farKey = sung
        farKey.karaoke?.key = 9
        check(!decodes(farKey), "key shifts stay within six semitones")
        var longTitle = sung
        longTitle.karaoke?.title = String(repeating: "a", count: 201)
        check(!decodes(longTitle), "titles are capped")
        var snippetWithKaraoke = GameChallenge(kind: .snippet, rounds: [.init(id: "s1", t: 0)],
                                               from: "Sam", server: "x", points: [100])
        snippetWithKaraoke.karaoke = sung.karaoke
        check(decodes(snippetWithKaraoke), "other games ignore the karaoke field")
    }

    static func party() {
        var board = PartyScoreboard(names: ["Ana", "Ben", "Cy"])
        check(board.canBuzz(0) && board.canBuzz(2), "everyone can buzz at the start")
        board.answered(1, correct: false, points: 0)
        check(!board.canBuzz(1), "a wrong answer locks you out of the round")
        check(board.players[1].score == 0, "score never goes below zero")
        board.answered(0, correct: true, points: 800)
        board.answered(2, correct: false, points: 0)
        check(board.players[0].score == 800, "right answer scores")
        board.nextRound()
        check(board.canBuzz(1), "lockouts clear each round")
        board.answered(2, correct: true, points: 1000)
        board.answered(2, correct: true, points: 600)
        check(board.standings.map(\.name) == ["Cy", "Ana", "Ben"], "standings rank by score")
        var everyone = PartyScoreboard(names: ["A", "B"])
        everyone.answered(0, correct: false, points: 0)
        everyone.answered(1, correct: false, points: 0)
        check(everyone.everyoneLockedOut, "round ends when everyone has missed")
    }

    // MARK: Bigger Hit

    static func hit(_ title: String, _ artist: String, _ rank: Int, short: String? = nil) -> SongPopularity.Hit {
        SongPopularity.Hit(title: title, titleShort: short, artist: artist, rank: rank)
    }

    static func card(_ id: String, _ rank: Int, artist: String? = nil) -> HitCard {
        HitCard(track: track(id, "Song \(id)", artist ?? "Artist \(id)"), rank: rank)
    }

    static func popularityMatching() {
        let best = SongPopularity.bestRank
        let phoebe = [
            hit("Scott Street", "Phoebe Bridgers", 776_875),
            hit("Motion Sickness", "Phoebe Bridgers", 647_787),
            hit("Motion Sickness", "Phoebe Bridgers", 400_903),
            hit("Motion Sickness (Demo - Bonus Track)", "Phoebe Bridgers", 379_154),
            hit("Motion Sickness", "A Cover Band", 900_000),
        ]
        check(best(phoebe, "Motion Sickness", "Phoebe Bridgers") == 647_787,
              "best copy by the same artist, not a cover or another song")
        check(best(phoebe, "Motion Sickness (2017 Remaster)", "phoebe bridgers") == 647_787,
              "version notes and case don't matter")
        let queen = [hit("Bohemian Rhapsody (Live Aid)", "Queen", 590_497, short: "Bohemian Rhapsody"),
                     hit("Bohemian Rhapsody - Remastered 2011", "Queen", 958_949)]
        check(best(queen, "Bohemian Rhapsody (Live Aid)", "Queen") == 958_949, "a live copy scores as the song")
        check(best([hit("Rosyln", "Bon Iver", 566_485)], "Roslyn", "Bon Iver & St. Vincent") == nil,
              "a misspelt title doesn't match")
        check(best([hit("Roslyn", "Bon Iver", 566_485)], "Roslyn", "Bon Iver & St. Vincent") == 566_485,
              "a duet matches either artist")
        check(best([hit("Mr. Brightside", "Killers", 751_025)], "Mr. Brightside", "The Killers") == 751_025,
              "a leading The doesn't matter")
        check(best([hit("Rock & Roll", "Led Zeppelin", 500_000)], "Rock and Roll (Remaster)", "Led Zeppelin") == 500_000,
              "& reads as and")
        check(best([hit("Seasons (Waiting on You)", "Future Islands", 537_333)], "Seasons (Waiting on You)",
                   "Future Islands feat. Someone") == 537_333, "a featured guest in the credit still matches")
        check(best([hit("Song", "Artist", 0)], "Song", "Artist") == nil, "a zero score is no score")
        check(SongPopularity.artistKeys("Simon & Garfunkel").isDisjoint(with: SongPopularity.artistKeys("Paul Simon")),
              "different acts don't match")

        let json = #"{"data":[{"title":"Ivy","title_short":"Ivy","rank":844778,"artist":{"name":"Frank Ocean"}},{"title":"Ivy","rank":464079,"artist":{"name":"Frank Ocean"}},{"title":"No artist"}],"total":3}"#
        if case .hits(let parsed) = SongPopularity.parse(Data(json.utf8)) {
            check(parsed.count == 2 && parsed[0].rank == 844_778 && parsed[0].artist == "Frank Ocean"
                  && parsed[1].titleShort == nil, "parses search results")
        } else {
            check(false, "parses search results")
        }
        check(SongPopularity.parse(Data(#"{"error":{"type":"Exception","message":"Quota limit exceeded","code":4}}"#.utf8)) == .busy,
              "the rate limit means busy")
        check(SongPopularity.parse(Data(#"{"error":{"type":"DataException","message":"no data","code":800}}"#.utf8)) == .failed,
              "other errors fail")
        check(SongPopularity.parse(Data("<html>".utf8)) == .failed, "junk fails")
        check(SongPopularity.parse(Data(#"{"data":[],"total":0}"#.utf8)) == .hits([]), "no results is an empty list")

        let urls = SongPopularity.searchURLs(title: "Dog Days Are Over (2010 Remaster)", artist: "Florence + the Machine")
        let plain = urls.first?.absoluteString ?? ""
        let fielded = urls.last?.absoluteString ?? ""
        check(urls.count == 2, "two searches per song")
        check(plain.contains("Florence%20%2B%20the%20Machine") && !plain.contains("+"), "a plus in a name is sent as a plus")
        check(!plain.contains("Remaster") && plain.contains("Dog%20Days%20Are%20Over"), "searches drop version notes")
        check(fielded.contains("artist:%22Florence%20%2B%20the%20Machine%22"), "the fielded search keeps a band name whole")
        let duet = SongPopularity.searchURLs(title: "Song", artist: "Lead Singer feat. Guest").last?.absoluteString ?? ""
        check(duet.contains("artist:%22Lead%20Singer%22"), "the fielded search drops featured guests")
        check(SongPopularity.searchURLs(title: "", artist: "Someone").isEmpty, "no search without a title")
        check(SongPopularity.cacheKey(title: "Holocene (Live)", artist: "Bon Iver")
              == SongPopularity.cacheKey(title: "holocene", artist: "BON IVER"), "one cache key per song")
        check(SongPopularity.cacheKey(title: "!!!", artist: "Someone").isEmpty, "no cache key without a real title")
    }

    static func biggerHit() {
        let a = card("a", 900_000), b = card("b", 500_000), c = card("c", 950_000)
        var run = BiggerHitRun(top: a, bottom: b)
        check(run.isFreshPair && run.winner == a, "the opening pair hides both scores")
        check(run.pick("a") && run.streak == 1, "picking the bigger song is right")
        check(!run.isRetiring, "winning a fresh pair isn't a defence")
        run.bringIn(c)
        check(run.top == a && run.bottom == c && !run.isFreshPair, "the bigger song stays on top, a new one comes in")
        check(run.pick("c") && run.streak == 2, "the new song can be the bigger one")
        run.bringIn(card("d", 300_000))
        check(run.top == c && run.bottom.id == "d", "the new winner moves to the top")
        check(run.pick("c") && run.defenses == 1, "first defence")
        run.bringIn(card("e", 100_000))
        check(run.pick("c") && run.defenses == 2, "second defence")
        run.bringIn(card("f", 200_000))
        check(run.nextIsFreshPair && run.retires(picking: "c") && !run.retires(picking: "f"),
              "a third defence will retire the song")
        check(run.pick("c") && run.isRetiring, "the song retires after three defences")
        run.bringIn(card("g", 1))
        check(run.top == c && run.bottom.id == "f", "a retiring song isn't paired again")
        run.freshPair(card("h", 600_000), card("i", 610_000))
        check(run.isFreshPair && run.defenses == 0 && run.top.id == "h", "a retirement brings two new songs")
        check(!run.pick("h") && run.isOver, "a wrong pick ends the run")
        check(run.streak == 5, "the streak counts right picks (\(run.streak))")
        check(!run.pick("i"), "no picks after the end")
        check(run.rounds.count == 6 && run.rounds.last?.right == false && run.rounds.last?.bigger.id == "i"
              && run.rounds.last?.picked.id == "h" && run.rounds.last?.fresh == true,
              "the last round remembers both songs and the pick")
        check(run.biggestSeen.id == "c", "remembers the biggest song of the run")

        var tie = BiggerHitRun(top: card("x", 400_000), bottom: card("y", 400_000))
        check(tie.pick("y"), "a tie counts as right")
        tie.bringIn(card("z", 1))
        check(tie.top.id == "y", "on a tie the picked song stays")
        var stranger = BiggerHitRun(top: card("x", 1), bottom: card("y", 2))
        check(!stranger.pick("nope") && !stranger.isOver && stranger.rounds.isEmpty, "a song not on screen can't be picked")
    }

    static func biggerHitDeck() {
        check(BiggerHitDeck.gapBand(streak: 0).lowerBound > BiggerHitDeck.gapBand(streak: 6).lowerBound
              && BiggerHitDeck.gapBand(streak: 6).lowerBound > BiggerHitDeck.gapBand(streak: 20).lowerBound,
              "pairs get closer as the streak grows")
        let standing = card("s", 500_000, artist: "Same Band")
        let deck = [card("near", 505_000), card("same", 800_000, artist: "The Same Band"),
                    card("far", 700_000), card("easy", 50_000), standing]
        var random = GameRandom(seed: 7)
        var seen = Set<String>()
        var bigger = 0
        for _ in 0..<400 {
            guard let index = BiggerHitDeck.pickIndex(from: deck, against: standing, streak: 0, random: &random) else { continue }
            seen.insert(deck[index].id)
            if deck[index].rank > standing.rank { bigger += 1 }
        }
        check(seen == ["far", "easy"], "picks in the gap band, another artist, never itself (got \(seen.sorted()))")
        check(bigger > 140 && bigger < 260, "the new song is bigger about half the time (\(bigger) of 400)")

        let tooEasy = [card("e1", 990_000), card("e2", 980_000)]
        check(BiggerHitDeck.pickIndex(from: tooEasy, against: card("low", 10_000), streak: 20, random: &random)
                .map { tooEasy[$0].id } == "e2", "when every pair is too easy, the hardest one")
        let tooClose = [card("c1", 501_000), card("c2", 520_000)]
        check(BiggerHitDeck.pickIndex(from: tooClose, against: card("mid", 500_000), streak: 0, random: &random)
                .map { tooClose[$0].id } == "c2", "when every pair is too close, the widest, never a near tie")
        check(BiggerHitDeck.pickIndex(from: [card("o1", 100_000, artist: "Same Band")], against: standing,
                                      streak: 0, random: &random) == 0,
              "the same artist rather than nothing")
        check(BiggerHitDeck.pickIndex(from: [standing], against: standing, streak: 0, random: &random) == nil,
              "never pairs a song with itself")
        if let (first, second) = BiggerHitDeck.pairIndices(from: deck, streak: 0, random: &random) {
            check(first != second, "a fresh pair is two songs")
        } else {
            check(false, "a fresh pair is two songs")
        }
        check(BiggerHitDeck.pairIndices(from: [standing], streak: 0, random: &random) == nil, "no pair from one song")
        check(BiggerHitDeck.isPlayable(track("p", "Holocene", "Bon Iver"))
              && !BiggerHitDeck.isPlayable(track("q", "Intro", "The xx"))
              && !BiggerHitDeck.isPlayable(track("r", "Hey Jude (Reprise)", "Someone"))
              && BiggerHitDeck.isPlayable(track("t", "Introvert", "Someone")),
              "skips intros and reprises, whole words only")
        check(BiggerHitDeck.xp(streak: 0) == 10 && BiggerHitDeck.xp(streak: 12) == 240, "XP grows with the streak")
        let share = BiggerHitDeck.shareText(streak: 7, best: 12)
        check(share.contains("7 in a row") && share.contains("best 12") && share.contains("Boop"), "share line")
        check(!BiggerHitDeck.shareText(streak: 12, best: 12).contains("best"), "no best in the share line when this is it")
    }

    /// Counts and answers fake Deezer requests.
    final class FakeDeezer: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String]
        private(set) var urls: [URL] = []
        var delay: UInt64 = 0

        init(_ answers: [String]) { self.answers = answers }

        func respond(_ url: URL) async throws -> Data {
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            let next: String? = lock.withLock {
                urls.append(url)
                guard !answers.isEmpty else { return nil }
                return answers.count > 1 ? answers.removeFirst() : answers[0]
            }
            guard let next, next != "offline" else { throw URLError(.notConnectedToInternet) }
            return Data(next.utf8)
        }

        var count: Int { lock.withLock { urls.count } }
    }

    static func popularityService() async {
        let ivy = #"{"data":[{"title":"Ivy","rank":844778,"artist":{"name":"Frank Ocean"}}]}"#
        let none = #"{"data":[]}"#
        let busy = #"{"error":{"message":"Quota limit exceeded","code":4}}"#
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("drome-popularity-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }

        let deezer = FakeDeezer([ivy, none, none])
        let service = SongPopularityService(fetch: { try await deezer.respond($0) }, fileURL: file, spacing: 0, busyWait: 0.01)
        let first = await service.lookup(title: "Ivy", artist: "Frank Ocean")
        check(first == .rank(844_778), "looks a song up")
        let again = await service.lookup(title: "Ivy (Live)", artist: "frank ocean")
        check(again == .rank(844_778) && deezer.count == 1, "the same song comes from the cache")
        let missing = await service.lookup(title: "Nights", artist: "Frank Ocean")
        check(missing == .missing && deezer.count == 3, "a song Deezer lacks is missing after both searches")
        _ = await service.lookup(title: "Nights", artist: "Frank Ocean")
        check(deezer.count == 3, "misses are remembered too")
        let peek = await service.cached(title: "Ivy", artist: "Frank Ocean")
        check(peek == .rank(844_778), "the cache can be read without asking Deezer")

        let fallback = FakeDeezer([none, ivy])
        let second = SongPopularityService(fetch: { try await fallback.respond($0) }, fileURL: nil, spacing: 0)
        let found = await second.lookup(title: "Ivy", artist: "Frank Ocean")
        check(found == .rank(844_778) && fallback.urls.last?.absoluteString.contains("artist:") == true,
              "the fielded search finds what the plain one missed")

        let offline = FakeDeezer(["offline"])
        let cut = SongPopularityService(fetch: { try await offline.respond($0) }, fileURL: nil, spacing: 0)
        let failed = await cut.lookup(title: "Ivy", artist: "Frank Ocean")
        check(failed == .failed, "offline fails")
        _ = await cut.lookup(title: "Ivy", artist: "Frank Ocean")
        check(offline.count == 4, "failures aren't remembered (\(offline.count) requests)")

        let crowded = FakeDeezer([busy, ivy])
        let patient = SongPopularityService(fetch: { try await crowded.respond($0) }, fileURL: nil, spacing: 0, busyWait: 0.01)
        let waited = await patient.lookup(title: "Ivy", artist: "Frank Ocean")
        check(waited == .rank(844_778) && crowded.count == 2, "waits out the rate limit and asks again")

        await service.flush()
        let relaunched = SongPopularityService(fetch: { try await offline.respond($0) }, fileURL: file, spacing: 0)
        let kept = await relaunched.lookup(title: "Ivy", artist: "Frank Ocean")
        check(kept == .rank(844_778), "answers survive a relaunch")
        let monthLater = SongPopularityService(fetch: { try await offline.respond($0) }, fileURL: file, spacing: 0,
                                               now: { Date().addingTimeInterval(31 * 86_400) })
        let stale = await monthLater.lookup(title: "Ivy", artist: "Frank Ocean")
        check(stale == .failed, "a month-old score is looked up again")
        let weekLater = SongPopularityService(fetch: { try await offline.respond($0) }, fileURL: file, spacing: 0,
                                              now: { Date().addingTimeInterval(8 * 86_400) })
        let staleMiss = await weekLater.lookup(title: "Nights", artist: "Frank Ocean")
        let stillFound = await weekLater.lookup(title: "Ivy", artist: "Frank Ocean")
        check(staleMiss == .failed && stillFound == .rank(844_778), "a miss is retried after a week, a score kept")

        let slow = FakeDeezer([ivy])
        slow.delay = 80_000_000
        let shared = SongPopularityService(fetch: { try await slow.respond($0) }, fileURL: nil, spacing: 0)
        async let one = shared.lookup(title: "Ivy", artist: "Frank Ocean")
        async let two = shared.lookup(title: "Ivy", artist: "Frank Ocean")
        let both = await [one, two]
        check(both == [.rank(844_778), .rank(844_778)] && slow.count == 1, "two asks for one song share a request")

        let paced = FakeDeezer([none])
        let polite = SongPopularityService(fetch: { try await paced.respond($0) }, fileURL: nil, spacing: 0.05)
        let began = Date()
        _ = await polite.lookup(title: "A", artist: "B")
        _ = await polite.lookup(title: "C", artist: "D")
        check(Date().timeIntervalSince(began) >= 0.14, "requests go out spaced apart")
    }

    // MARK: Year drop reveal

    static func yearVerdict() {
        let exact = YearVerdict(guess: 1997, actual: 1997)
        check(exact.tier == .exact && exact.step == 0 && exact.headline == "Spot on", "an exact year is spot on")
        check(exact.detail == "You said 1997", "exact detail has no direction")
        let close = YearVerdict(guess: 1995, actual: 1997)
        check(close.tier == .close && close.step == 1 && close.headline == "2 years off", "two off is close")
        check(close.detail == "You said 1995 · too early", "an early guess says too early")
        let one = YearVerdict(guess: 1998, actual: 1997)
        check(one.headline == "1 year off" && one.detail.hasSuffix("too late"), "one year off, singular, too late")
        let near = YearVerdict(guess: 2004, actual: 1997)
        check(near.tier == .near && near.step == 3, "seven off still scores")
        let far = YearVerdict(guess: 2005, actual: 1997)
        check(far.tier == .far && far.step == -1, "eight off is too far")
        check(SnippetScoring.yearPoints(guess: 2004, actual: 1997) > 0
              && SnippetScoring.yearPoints(guess: 2005, actual: 1997) == 0,
              "the band matches the scoring")

        let window = exact.window
        check(window.contains(1997 - SnippetScoring.yearBand) && window.contains(1997 + SnippetScoring.yearBand),
              "the timeline shows the whole scoring band")
        let wide = YearVerdict(guess: 1960, actual: 2010)
        check(wide.window.contains(1960) && wide.window.contains(2017) && wide.window.lowerBound < 1960,
              "a far guess fits on the timeline with room past it")
        check(wide.position(of: 1960) > 0 && wide.position(of: 1960) < wide.position(of: 2010)
              && wide.position(of: 2010) < 1, "years sit in order inside the ends")
        check(wide.position(of: 1800) == 0 && wide.position(of: 2200) == 1, "positions clamp to the track")
    }

    // MARK: Daily dates

    static func dailyDates() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let us = Locale(identifier: "en_US")
        func day(_ y: Int, _ m: Int, _ d: Int, hour: Int = 12) -> Date {
            calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hour))!
        }
        check(GameRandom.dailyNumber(date: day(2026, 12, 16), calendar: calendar) == 16, "Dec 16 is daily 16")
        check(GameRandom.dailyLabel(number: 16, calendar: calendar, locale: us) == "Dec 16",
              "the daily shows its date, not a number")
        check(GameRandom.dailyLabel(number: 32, calendar: calendar, locale: us) == "Jan 1",
              "the label rolls into the new year")
        var roundTrips = true
        for (y, m, d, h) in [(2026, 12, 1, 0), (2026, 12, 31, 23), (2027, 3, 14, 2), (2027, 11, 7, 1), (2028, 2, 29, 12)] {
            let date = day(y, m, d, hour: h)
            let back = GameRandom.dailyDate(number: GameRandom.dailyNumber(date: date, calendar: calendar), calendar: calendar)
            if !calendar.isDate(back, inSameDayAs: date) { roundTrips = false }
        }
        check(roundTrips, "number → date round-trips, across DST and leap days")
    }

    // MARK: Cover Peek

    static func peekAlbum(_ id: String, _ title: String, _ artist: String,
                          cover: String? = "c", genre: String? = "Indie", year: Int? = 2010,
                          songs: Int? = 10) -> PeekAlbum {
        PeekAlbum(id: id, title: title, artist: artist, coverArt: cover.map { $0 + id }, year: year, genre: genre,
                  songCount: songs)
    }

    static func coverPeekBoard() {
        check(PeekScoring.worth(flipped: 1, wrong: 0) == 1000, "the first tile is free")
        check(PeekScoring.worth(flipped: 4, wrong: 0) == 850, "each tile after it costs 50")
        check(PeekScoring.worth(flipped: 1, wrong: 1) == 700, "a wrong guess costs 300")
        check(PeekScoring.worth(flipped: 16, wrong: 2) == PeekScoring.floor, "a right answer is never worth nothing")
        check(PeekScoring.step(points: 1000) == 0 && PeekScoring.step(points: 850) == 1
              && PeekScoring.step(points: 600) == 3 && PeekScoring.step(points: nil) == -1,
              "results squares follow the points")

        let choices = [peekAlbum("a", "Answer", "X"), peekAlbum("b", "B", "Y"),
                       peekAlbum("c", "C", "Z"), peekAlbum("d", "D", "W")]
        let round = PeekRound(id: 0, album: choices[0], choices: choices)
        var random = GameRandom(seed: 5)
        var board = PeekBoard(round: round)
        check(board.guess("a", random: &random) == nil, "no guessing before a peek")
        check(board.flip(5) && !board.flip(5) && !board.flip(16), "a tile flips once, inside the grid")
        check(board.flip(6) && board.worth == 950, "worth drops as tiles open")
        let wrong = board.guess("b", random: &random)
        if case .wrong(let opened?) = wrong {
            let neighbours: Set<Int> = [1, 2, 4, 7, 9, 10]
            check(neighbours.contains(opened), "a wrong guess opens a tile beside the open ones")
        } else {
            check(false, "a wrong guess opens a tile beside the open ones")
        }
        check(board.opened.count == 3 && board.paid == 2 && board.worth == 650,
              "the free tile doesn't cost, the wrong guess does")
        check(board.guess("b", random: &random) == nil, "a ruled-out choice can't be picked again")
        check(board.guess("c", random: &random) == .wrong(opened: board.opened.last), "a second wrong guess")
        check(board.guess("d", random: &random) == .missed && board.isOver,
              "three wrong leaves only the answer: the round is lost")
        check(!board.flip(0), "nothing flips once the round is over")

        var quick = PeekBoard(round: round)
        quick.flip(0)
        check(quick.guess("a", random: &random) == .right(points: 1000), "one tile and right is 1000")
        var quit = PeekBoard(round: round)
        quit.flip(3)
        quit.giveUp()
        check(quit.ending == .missed && quit.guess("a", random: &random) == nil, "giving up ends the round")

        var corner = GameRandom(seed: 9)
        let next = PeekBoard.freeTile(opened: [0], random: &corner)
        check(next == 1 || next == 4, "the free tile borders the open corner")
        check(PeekBoard.freeTile(opened: Array(0..<16), random: &corner) == nil, "no free tile on an open board")
        check(PeekScoring.shareText(total: 4250, steps: [0, 1, 3, -1]).contains("🟩🟨🟧⬛"), "share grid")
    }

    static func coverPeekDeck() {
        let raw = [
            peekAlbum("1", "Blue", "Joni Mitchell"),
            peekAlbum("2", "Blue (Deluxe Edition)", "Joni Mitchell"),
            peekAlbum("3", "Blue", "Weezer"),
            peekAlbum("4", "Court and Spark", "Joni Mitchell"),
            peekAlbum("5", "No Cover", "Someone", cover: nil),
            peekAlbum("6", "(Untitled)", "Someone"),
            peekAlbum("8", "Big Yellow Taxi - Single", "Joni Mitchell", songs: 1),
            peekAlbum("9", "Unknown Count", "Someone", songs: nil),
        ]
        let usable = PeekDeck.usable(raw)
        check(usable.map(\.id) == ["1", "3", "4", "9"],
              "one copy per album, same title by another artist kept, no coverless, blank-titled or single releases")

        let played = (0..<8).map { peekAlbum("p\($0)", "Played \($0)", "Artist \($0 % 4)") }
        let others = (0..<8).map { peekAlbum("o\($0)", "Other \($0)", "Band \($0)") }
        var random = GameRandom(seed: 21)
        let answers = PeekDeck.answers(played: played, others: others, count: 6, random: &random)
        check(answers.count == 6, "six answers")
        check(Set(answers.map { GameDeck.artistKey($0.artist) }).count == 6, "one album per artist while there's choice")
        check(answers.filter { $0.id.hasPrefix("p") }.count >= 3, "mostly albums the listener plays")
        let tiny = PeekDeck.answers(played: Array(played.prefix(3)), others: [], count: 5, random: &random)
        check(tiny.count == 3, "a tiny library gives what it has")
        let oneArtist = (0..<5).map { peekAlbum("j\($0)", "Record \($0)", "Solo") }
        check(PeekDeck.answers(played: oneArtist, others: [], count: 4, random: &random).count == 4,
              "one artist's albums still fill a game")

        let pool = usable + others + [peekAlbum("7", "Hejira", "Joni Mitchell")]
        let wrong = PeekDeck.distractors(for: raw[0], from: pool + [raw[1]], random: &random)
        check(wrong.count == 3, "three wrong albums")
        check(!wrong.contains { PopularTracks.titleKey($0.title) == "blue" }, "never another copy of the answer")
        check(wrong.contains { $0.artist == "Joni Mitchell" }, "one by the same artist when there is one")
        check(Set(wrong.map { PopularTracks.titleKey($0.title) }).count == 3, "three different titles")
        let lonely = PeekDeck.distractors(for: oneArtist[0], from: oneArtist, random: &random)
        check(lonely.count == 3 && lonely.allSatisfy { $0.artist == "Solo" }, "a one-artist pool still gives choices")
    }

    static func coverPlaceholders() {
        let flat = [UInt8](repeating: 128, count: 64)
        let stripes = (0..<64).map { UInt8($0 % 8 < 4 ? 30 : 220) }
        let checker = (0..<64).map { UInt8(($0 / 8 + $0 % 8) % 2 == 0 ? 20 : 240) }
        let photo = (0..<64).map { UInt8(($0 * 37) % 256) }
        check(PeekDeck.isFlat(gray: flat) && !PeekDeck.isFlat(gray: stripes), "a flat cover is spotted")
        check(PeekDeck.signature(gray: stripes) == PeekDeck.signature(gray: stripes.map { $0 / 2 + 10 }),
              "the hash ignores brightness")
        check(PeekDeck.signature(gray: stripes) != PeekDeck.signature(gray: checker), "different pictures, different hashes")
        let found = PeekDeck.placeholders([("a", "Band A", stripes), ("b", "Band B", checker), ("c", "Band C", stripes),
                                           ("d", "Band D", flat), ("e", "Band E", photo)])
        check(found.ids == ["a", "c", "d"], "shared and flat covers are dropped, real ones kept")
        check(found.signatures == [PeekDeck.signature(gray: stripes)], "a picture shared across artists is remembered")
        let later = PeekDeck.placeholders([("f", "Band F", stripes), ("g", "Band G", checker)], known: found.signatures)
        check(later.ids == ["f"], "a known placeholder is dropped even alone")
        let reissue = PeekDeck.placeholders([("h", "The Band", checker), ("i", "Band", checker)])
        check(reissue.ids == ["h", "i"] && reissue.signatures.isEmpty,
              "one artist's shared art is skipped this game but not remembered")
    }
}
