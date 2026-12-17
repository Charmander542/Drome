import Foundation

// Boop Arcade rules (Core/Games/GameEngine.swift): seeded picks, scoring,
// forgiving answers, Blind Rank, challenge links, party scoring.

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

    static func main() {
        randomness()
        decks()
        scoring()
        answers()
        blindRank()
        challenges()
        party()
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
}
