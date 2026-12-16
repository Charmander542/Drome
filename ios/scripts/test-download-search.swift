import Foundation

// Offline Downloads search: typo tolerance, prefixes while typing, ranking.
// Compiled with the real DownloadSearch.swift + LyricsFuzzySearch.swift.

@main
struct DownloadSearchTests {
    struct Item {
        var id: String
        var title: String
        var artist: String
        var album: String
    }

    static let items: [Item] = [
        Item(id: "s1", title: "Let It Be", artist: "The Beatles", album: "Let It Be"),
        Item(id: "s2", title: "Karma Police", artist: "Radiohead", album: "OK Computer"),
        Item(id: "s3", title: "Bohemian Rhapsody", artist: "Queen", album: "A Night at the Opera"),
        Item(id: "s4", title: "Thunderstruck", artist: "AC/DC", album: "The Razors Edge"),
        Item(id: "s5", title: "Stairway to Heaven", artist: "Led Zeppelin", album: "Led Zeppelin IV"),
        Item(id: "s6", title: "Shake It Off", artist: "Taylor Swift", album: "1989"),
        Item(id: "s7", title: "HUMBLE.", artist: "Kendrick Lamar", album: "DAMN."),
        Item(id: "s8", title: "Smells Like Teen Spirit", artist: "Nirvana", album: "Nevermind"),
        Item(id: "s9", title: "Don't Stop Me Now", artist: "Queen", album: "Jazz"),
        Item(id: "b1", title: "Project Hail Mary", artist: "Andy Weir", album: ""),
    ]

    static let entries: [DownloadSearch.Entry<String>] = items.map {
        DownloadSearch.Entry(id: $0.id, fields: [
            DownloadSearch.Field($0.title, weight: 1),
            DownloadSearch.Field($0.artist, weight: 0.85),
            DownloadSearch.Field($0.album, weight: 0.7),
        ])
    }

    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if condition {
            print("  ok  \(message)")
        } else {
            failures += 1
            print("  FAIL \(message)")
        }
    }

    static func top(_ query: String) -> String? {
        DownloadSearch.rank(entries, query: query).first
    }

    static func hits(_ query: String) -> [String] {
        DownloadSearch.rank(entries, query: query)
    }

    static func main() {
        print("exact and prefix")
        check(top("karma police") == "s2", "exact title")
        check(top("radiohead") == "s2", "exact artist")
        check(top("rad") == "s2", "prefix while typing")
        check(hits("be").contains("s1"), "two-letter prefix finds Beatles / Let It Be")
        check(top("nirvan") == "s8", "unfinished artist")

        print("typos")
        check(top("beatels") == "s1", "transposed letters (beatels)")
        check(top("radiohed") == "s2", "dropped letter (radiohed)")
        check(top("tayler swift") == "s6", "wrong vowel (tayler swift)")
        check(top("bohemian rapsody") == "s3", "missing letter in a long word")
        check(top("kendrik lamar") == "s7", "kendrik → Kendrick")
        check(top("stairway to heven") == "s5", "heven → Heaven")
        check(top("project hale mary") == "b1", "book title with a typo")

        print("punctuation and spacing")
        check(top("acdc") == "s4", "acdc finds AC/DC")
        check(top("ledzeppelin") == "s5", "run-together artist")
        check(top("dont stop me now") == "s9", "apostrophe dropped")
        check(top("humble") == "s7", "trailing period ignored")

        print("ranking and misses")
        let queen = hits("queen")
        check(queen.count == 2 && Set(queen) == ["s3", "s9"], "artist search returns both Queen songs")
        check(top("let it be") == "s1", "title + album hit ranks first")
        check(hits("zzzz").isEmpty, "nonsense finds nothing")
        check(hits("xylophone").isEmpty, "unrelated word finds nothing")
        check(!hits("karma").contains("s6"), "no loose matches from other songs")
        check(hits("   ").count == items.count, "blank query keeps everything")

        print(failures == 0 ? "\nAll download search tests passed." : "\n\(failures) failure(s).")
        exit(failures == 0 ? 0 : 1)
    }
}
