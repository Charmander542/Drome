import Foundation

// Compiles against DailyMixNamer.swift — do not mirror helpers here.
// Run: ios/scripts/run-daily-mix-namer-tests.sh

@main
enum DailyMixNamerTests {
    static var failures = 0
    typealias T = DailyMixNamer.Track

    static func expect(_ cond: Bool, _ message: String) {
        if cond {
            print("PASS  \(message)")
        } else {
            failures += 1
            print("FAIL  \(message)")
        }
    }

    static func expectEqual<V: Equatable>(_ got: V, _ want: V, _ message: String) {
        expect(got == want, "\(message) — got \(got), want \(want)")
    }

    static func name(_ tracks: [T], hint: String? = nil, leads: [String] = []) -> DailyMixNamer.Name? {
        DailyMixNamer.name(tracks: tracks, genreHint: hint, leadArtists: leads, currentYear: 2026)
    }

    static func repeated(_ n: Int, _ artist: String?, _ genre: String?, _ years: [Int?]) -> [T] {
        (0..<n).map { T(artist: artist, genre: genre, year: years[$0 % years.count]) }
    }

    static func main() {
        print("=== dominant artist + era + genre ===")
        let kendrick = repeated(6, "Kendrick Lamar", "Rap", [2016, 2017, 2018])
            + repeated(4, "SZA", "R&B", [2017, 2018])
            + repeated(4, "Travis Scott", "Rap", [2018, 2019])
        let k = name(kendrick)
        expectEqual(k?.title, "Mostly Kendrick Lamar and late-2010s rap", "user's example shape")
        expectEqual(k?.coverTitle, "Late-2010s Rap", "cover headline is the descriptor")

        print("=== no dominant artist ===")
        let spread = ["A", "B", "C", "D", "E", "F", "G", "H"].flatMap {
            repeated(2, $0, "Indie Rock", [2005, 2007])
        }
        expectEqual(name(spread, leads: ["Arcade Fire"])?.title,
                    "Mid-2000s indie rock with A", "descriptor led, top-ranked artist named")

        print("=== missing / junk tags fall back to artists ===")
        let untagged = repeated(10, "Bon Iver", nil, [nil])
        expectEqual(name(untagged)?.title, "Mostly Bon Iver", "no genre/year → artist only")
        expectEqual(name(untagged)?.coverTitle, "Bon Iver", "cover falls back to artist")
        let junk = repeated(10, "Bon Iver", "Unknown", [0, 9999])
        expectEqual(name(junk)?.title, "Mostly Bon Iver", "junk genre and years ignored")
        let numericGenre = repeated(10, "Bon Iver", "13", [nil])
        expectEqual(name(numericGenre)?.title, "Mostly Bon Iver", "numeric ID3 genre ignored")

        print("=== genre hint used when songs are untagged ===")
        let few = ["A", "B", "C", "D", "E", "F"].flatMap { repeated(1, $0, nil, [nil]) }
        expectEqual(name(few, hint: "Jazz", leads: ["Bill Evans"])?.title,
                    "Jazz with A", "cluster genre hint")
        expectEqual(name(few, hint: "Mix", leads: ["Bill Evans"])?.title,
                    "A and similar", "'Mix' bucket is not a genre")

        print("=== nothing usable ===")
        expect(name([]) == nil, "empty → nil (caller uses Daily Mix N)")

        print("=== small packs can't claim Mostly ===")
        let tiny = repeated(4, "Phoebe Bridgers", nil, [nil])
        expectEqual(name(tiny, leads: ["Phoebe Bridgers"])?.title,
                    "Phoebe Bridgers and similar", "under 6 songs → no 'Mostly'")

        print("=== length cap ===")
        let longName = "Godspeed You! Black Emperor & Friends"
        let long = repeated(10, longName, "Post-Rock", [1997, 1998, 1999, 2000])
        if let t = name(long)?.title {
            expect(t.count <= DailyMixNamer.maxTitleLength, "title within cap: \(t)")
        } else {
            expect(true, "overlong everything → nil is acceptable")
        }

        print("=== casing ===")
        let rnb = ["A", "B", "C", "D", "E", "F"].flatMap { repeated(2, $0, "R&B", [2012, 2013]) }
        expectEqual(name(rnb)?.title, "Early-2010s R&B with A", "R&B keeps its casing")
        let edm = ["A", "B", "C", "D", "E", "F"].flatMap { repeated(2, $0, "EDM", [nil]) }
        expectEqual(name(edm)?.title, "EDM with A", "acronym kept")
        let kpop = ["A", "B", "C", "D", "E", "F"].flatMap { repeated(2, $0, "k-pop", [nil]) }
        expectEqual(name(kpop)?.title, "K-Pop with A", "proper token restored")

        print("=== era buckets ===")
        func era(_ years: [Int]) -> String? {
            DailyMixNamer.era(years.map { T(artist: "x", genre: nil, year: $0) }, currentYear: 2026)
        }
        expectEqual(era([2016, 2017, 2018, 2019, 2017]), "late-2010s", "late")
        expectEqual(era([2014, 2015, 2016, 2015, 2014]), "mid-2010s", "mid")
        expectEqual(era([1990, 1991, 1992, 1993, 1991]), "early-1990s", "early")
        expectEqual(era([2011, 2014, 2018, 2012, 2016]), "2010s", "whole decade")
        expectEqual(era([1975, 1988, 2003, 2015, 2022]), nil, "spread across decades")
        expectEqual(era([2016, 2017, 2018]), nil, "too few years")
        let withOldie = [2016, 2017, 2018, 2019, 2017, 2018, 2016] + [1969]
        expectEqual(era(withOldie), "late-2010s", "one outlier trimmed")

        print("=== deterministic ===")
        expectEqual(name(kendrick), name(kendrick), "same input → same name")

        print(failures == 0 ? "\nAll passed" : "\n\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
