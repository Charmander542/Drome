import Foundation

// Stand-ins for the app types CleanMode.swift touches, so it compiles alone.
#if CLEAN_MODE_TESTS
struct Song {
    var id: String
    var path: String?
    var explicitStatus: String?
    var preview: String?
    var isPreview: Bool { !(preview ?? "").isEmpty }
}

enum LRCParser {
    struct Word { var text: String }
    struct Line { var text: String; var words: [Word] }
}

struct LyricsDocument { var lines: [LRCParser.Line] }

final class DromeWishlistClient {
    func explicitSongPaths() async throws -> [String] { [] }
}
#endif

@main
enum CleanModeTests {
    static var failures = 0

    static func check(_ ok: Bool, _ label: String) {
        if !ok { failures += 1; print("FAIL: \(label)") }
    }

    static func main() {
        // Masking keeps punctuation and length.
        check(CleanMode.mask("What the fuck, man") == "What the ****, man", "mask fuck")
        check(CleanMode.mask("Motherfuckin' bitches") == "************' *******", "mask compound")
        check(CleanMode.mask("Damn, it's hot as hell") == "Damn, it's hot as hell", "damn/hell kept")
        check(CleanMode.mask("First class, assume, Shiitake") == "First class, assume, Shiitake", "no false hits")
        check(CleanMode.mask("Kick ASS") == "Kick ***", "case-insensitive")
        check(CleanMode.containsSwear("bullshit"), "contains")
        check(!CleanMode.containsSwear("Hit me baby one more time"), "clean line")

        // Documents: line text and word text both masked.
        let doc = LyricsDocument(lines: [
            LRCParser.Line(text: "Oh shit here we go",
                           words: ["Oh", "shit", "here", "we", "go"].map { LRCParser.Word(text: $0) }),
        ])
        let masked = CleanMode.masked(doc)
        check(masked.lines[0].text == "Oh **** here we go", "line masked")
        check(masked.lines[0].words[1].text == "****", "word masked")

        // Path keys drop the extension and leading slash only.
        check(CleanMode.pathKey("/A/B/01 - Song.flac") == "A/B/01 - Song", "path key")
        check(CleanMode.pathKey("A/B.C/01 - Mr. Brightside.m4a") == "A/B.C/01 - Mr. Brightside", "dots kept")

        // Explicit sources and the skip rule.
        UserDefaults.standard.set("skipExplicit", forKey: "drome.cleanMode")
        CleanMode.store(paths: ["A/B/01 - Rude"])
        check(CleanMode.skips(Song(id: "1", path: "A/B/01 - Rude.flac")), "companion list")
        check(!CleanMode.skips(Song(id: "2", path: "A/B/02 - Nice.flac")), "unknown plays")
        check(CleanMode.skips(Song(id: "3", path: nil, explicitStatus: "explicit")), "navidrome tag")
        check(!CleanMode.skips(Song(id: "1", path: "A/B/01 - Rude.flac", explicitStatus: "clean")), "clean tag wins")
        check(!CleanMode.skips(Song(id: "1", path: "A/B/01 - Rude.flac", preview: "x")), "previews play")
        let lrclib = LyricsDocument(lines: [LRCParser.Line(text: "this whole line is long enough and then some bitch", words: [])])
        CleanMode.noteLyrics(lrclib, songId: "4")
        check(CleanMode.skips(Song(id: "4", path: "X/Y/z.flac")), "learned from lyrics")
        UserDefaults.standard.set("hideWords", forKey: "drome.cleanMode")
        check(!CleanMode.skips(Song(id: "4", path: "X/Y/z.flac")), "hide-words never skips")
        check(CleanMode.masksLyrics, "hide-words masks")
        UserDefaults.standard.removeObject(forKey: "drome.cleanMode")
        check(!CleanMode.masksLyrics && CleanMode.level == .off, "default off")

        print(failures == 0 ? "clean mode tests passed" : "\(failures) failure(s)")
        exit(failures == 0 ? 0 : 1)
    }
}
