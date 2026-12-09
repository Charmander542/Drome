import Foundation

// Compiles against the real NewInLibrary.swift — do not mirror helpers here.
// Run: ios/scripts/run-new-in-library-tests.sh

@main
enum NewInLibraryTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ message: String) {
        print(cond ? "PASS  \(message)" : "FAIL  \(message)")
        if !cond { failures += 1 }
    }

    static func d(_ s: String) -> Date { NewInLibrary.date(s)! }

    static func main() {
        // Dates.
        expect(NewInLibrary.date("2026-12-01T10:22:33.123Z") != nil, "Navidrome fractional date parses")
        expect(NewInLibrary.date("2026-12-01T10:22:33Z") != nil, "RFC 3339 date parses")
        expect(NewInLibrary.date("") == nil && NewInLibrary.date(nil) == nil, "empty date → nil")

        // An arrival into an old album jumps ahead of newer-but-older albums.
        let newest: [(item: String, at: Date?)] = [
            ("fresh-album", d("2026-12-08T00:00:00Z")),
            ("week-old", d("2026-12-02T00:00:00Z")),
            ("old-album", d("2024-01-01T00:00:00Z")),
        ]
        var merged = NewInLibrary.merge(
            arrived: [(item: "years-old-album", at: d("2026-12-09T12:00:00Z"))],
            newest: newest, id: { $0 })
        expect(merged == ["years-old-album", "fresh-album", "week-old", "old-album"],
               "arrival into an old album shows first: \(merged)")

        // Same album in both lists appears once, at its latest date.
        merged = NewInLibrary.merge(
            arrived: [(item: "old-album", at: d("2026-12-05T00:00:00Z"))],
            newest: newest, id: { $0 })
        expect(merged == ["fresh-album", "old-album", "week-old"], "deduped at latest date: \(merged)")

        // Two arrivals in one album count once.
        merged = NewInLibrary.merge(
            arrived: [(item: "a", at: d("2026-12-09T10:00:00Z")), (item: "a", at: d("2026-12-09T09:00:00Z"))],
            newest: [], id: { $0 })
        expect(merged == ["a"], "two songs, one album → one card")

        // No arrivals: Navidrome order kept.
        merged = NewInLibrary.merge(arrived: [], newest: newest, id: { $0 })
        expect(merged == ["fresh-album", "week-old", "old-album"], "no arrivals → unchanged")

        // Undated albums keep their place after dated ones.
        merged = NewInLibrary.merge(arrived: [(item: "x", at: d("2026-12-01T00:00:00Z"))],
                                    newest: [("u1", nil), ("u2", nil)], id: { $0 })
        expect(merged == ["x", "u1", "u2"], "undated after dated, in order")

        // Limit.
        let many = (0..<40).map { (item: "n\($0)", at: Optional(Date(timeIntervalSince1970: Double(1000 - $0)))) }
        expect(NewInLibrary.merge(arrived: [], newest: many, id: { $0 }, limit: 24).count == 24, "limit 24")

        // Normalizing and album matching.
        expect(NewInLibrary.normalized("Discovery (Remastered)") == "discovery", "edition suffix dropped")
        expect(NewInLibrary.normalized("Beyoncé & Jay-Z") == "beyonce and jay z", "accents, & and dashes")
        expect(NewInLibrary.albumMatches(name: "Random Access Memories", artist: "Daft Punk",
                                         arrivalAlbum: "Random Access Memories (10th Anniversary Edition)",
                                         arrivalArtists: ["Daft Punk"]), "edition vs plain album name")
        expect(!NewInLibrary.albumMatches(name: "Greatest Hits", artist: "Queen",
                                          arrivalAlbum: "Greatest Hits", arrivalArtists: ["ABBA"]),
               "same album name, other artist → no match")
        expect(NewInLibrary.albumMatches(name: "Hot Fuss", artist: "The Killers",
                                         arrivalAlbum: "Hot Fuss", arrivalArtists: ["Killers"]),
               "artist contained either way")
        expect(!NewInLibrary.albumMatches(name: "", artist: nil, arrivalAlbum: "", arrivalArtists: []),
               "empty album never matches")

        print(failures == 0 ? "All new-in-library checks passed" : "\(failures) new-in-library check(s) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
