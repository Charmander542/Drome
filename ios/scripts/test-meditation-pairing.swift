import Foundation

// Compiled together with Drome/Core/Meditation/MeditationPairing.swift:
//   ios/scripts/run-meditation-pairing-tests.sh

@main
struct MeditationPairingTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    static func track(_ id: String, _ title: String, _ number: Int, path: String? = nil, duration: TimeInterval = 600) -> MeditationPairing.Track {
        MeditationPairing.Track(id: id, title: title, path: path, duration: duration, disc: 1, number: number)
    }

    static func main() {
        // Parenthesised markers pair up.
        var groups = MeditationPairing.group([
            track("1", "Deep Sleep (Vocals)", 1, duration: 1200),
            track("2", "Deep Sleep (Background)", 2, duration: 1260),
            track("3", "Morning Calm", 3),
        ])
        check(groups.count == 2, "two sessions, got \(groups.count)")
        check(groups.first?.isLayered == true, "Deep Sleep is layered")
        check(groups.first?.title == "Deep Sleep", "stripped title, got \(groups.first?.title ?? "nil")")
        check(groups.first?.voice?.id == "1" && groups.first?.background?.id == "2", "voice/background ids")
        check(groups.first?.duration == 1260, "layered duration is the longer track")
        check(groups.last?.single?.id == "3" && groups.last?.isLayered == false, "Morning Calm stays single")

        // Dash and bracket markers, background listed first.
        groups = MeditationPairing.group([
            track("a", "Body Scan - Music", 1),
            track("b", "Body Scan - Voice", 2),
            track("c", "Wind Down [Ambience]", 3),
            track("d", "Wind Down [Guided]", 4),
        ])
        check(groups.count == 2, "dash/bracket pairs → 2, got \(groups.count)")
        check(groups.allSatisfy(\.isLayered), "both layered")
        check(groups.first?.voice?.id == "b", "voice found when background comes first")

        // A lone marked track plays on its own, without its marker.
        groups = MeditationPairing.group([track("x", "Rain (Background)", 1)])
        check(groups.count == 1 && groups[0].single?.id == "x", "lone background is single")
        check(groups.first?.title == "Rain", "lone background title stripped, got \(groups.first?.title ?? "nil")")

        // Titles that only look marked inside words don't pair.
        groups = MeditationPairing.group([
            track("m", "Music for Focus", 1),
            track("v", "Voice of the Forest", 2),
        ])
        check(groups.count == 2 && groups.allSatisfy { !$0.isLayered }, "no false pairs")

        // Marker only in the file name.
        groups = MeditationPairing.group([
            track("f1", "Ocean", 1, path: "Sleep/Ocean_vocals.mp3"),
            track("f2", "Ocean", 2, path: "Sleep/Ocean_background.mp3"),
        ])
        check(groups.count == 1 && groups.first?.isLayered == true, "file-name markers pair")
        check(groups.first?.title == "Ocean", "file-name pair keeps tag title")

        // Case and punctuation differences still pair.
        groups = MeditationPairing.group([
            track("p1", "Let Go — Voice", 1),
            track("p2", "let go (instrumental)", 2),
        ])
        check(groups.count == 1 && groups.first?.isLayered == true, "loose title match pairs")

        // Sleep detection.
        check(MeditationPairing.looksLikeSleep(["Sleep Stories"]), "sleep")
        check(MeditationPairing.looksLikeSleep(["Night Rain"]), "night")
        check(!MeditationPairing.looksLikeSleep(["Forest Walk"]), "forest is not rest")
        check(!MeditationPairing.looksLikeSleep(["Interest in breathing"]), "interest is not rest")

        // Export stamps ("<Pack>-untitled-15min-…-<id>") become clean names.
        let stamp = MeditationPairing.exportStamp("Temple Rain-untitled-15min-SC-830-VOICE-1234567")
        check(stamp?.base == "Temple Rain" && stamp?.role == .voice, "stamp → base + voice, got \(String(describing: stamp))")
        check(MeditationPairing.exportStamp("Body Scan Untitled 3 10 min")?.base == "Body Scan", "spaced stamp base")
        check(MeditationPairing.exportStamp("Untitled")?.base == "", "bare untitled → empty base")
        check(MeditationPairing.exportStamp("Untitledness") == nil, "no stamp inside a word")
        check(MeditationPairing.exportStamp("Morning Calm") == nil, "plain title untouched")

        // Voice + ambience exports pair into one layered session.
        groups = MeditationPairing.group([
            track("v", "Temple Rain-untitled-20min-SC-830-VOICE-111", 0, duration: 1210),
            track("a", "Temple Rain-untitled-20min-SC-830-AMBIENCE-112", 0, duration: 1215),
        ], pack: "Temple Rain")
        check(groups.count == 1 && groups.first?.isLayered == true, "stamped layers pair, got \(groups.map(\.title))")
        check(groups.first?.title == "Temple Rain", "stamped layer title, got \(groups.first?.title ?? "nil")")

        // Several lengths of one pack → "Pack · N min" (merged into one row later).
        groups = MeditationPairing.group([
            track("1", "Calm-untitled-10min-201", 0, duration: 600),
            track("2", "Calm-untitled-20min-202", 0, duration: 1200),
        ], pack: "Calm")
        check(groups.map(\.title) == ["Calm · 10 min", "Calm · 20 min"], "lengths, got \(groups.map(\.title))")

        // Every session in several lengths → "Session N · length".
        groups = MeditationPairing.group([
            track("1", "Focus-untitled-10min-301", 0, duration: 600),
            track("2", "Focus-untitled-15min-302", 0, duration: 900),
            track("3", "Focus-untitled-10min-303", 0, duration: 610),
            track("4", "Focus-untitled-15min-304", 0, duration: 905),
        ], pack: "Focus")
        check(groups.map(\.title) == ["Session 1 · 10 min", "Session 1 · 15 min", "Session 2 · 10 min", "Session 2 · 15 min"],
              "sessions, got \(groups.map(\.title))")

        // A lone stamped file is just the pack; an empty base uses the pack.
        groups = MeditationPairing.group([track("1", "untitled-60min-401", 0, duration: 3600)], pack: "Night Rain")
        check(groups.first?.title == "Night Rain", "lone stamp → pack, got \(groups.first?.title ?? "nil")")
        check(MeditationPairing.lengthLabel(5400) == "1.5 hr", "1.5 hr label, got \(MeditationPairing.lengthLabel(5400))")

        // Sleep sounds the tagger numbered as layers, with no voice to layer
        // with: one sound in several lengths (one row, length pill).
        groups = MeditationPairing.group([
            track("o1", "Orange Noise 1 (Ambience)", 1, duration: 3600),
            track("o2", "Orange Noise 2 (Ambience)", 2, duration: 28800),
        ], pack: "Orange Noise")
        check(groups.map(\.title) == ["Orange Noise · 1 hr", "Orange Noise · 8 hr"],
              "numbered lone ambience → lengths, got \(groups.map(\.title))")
        check(groups.allSatisfy { !$0.isLayered }, "numbered lone ambience isn't layered")

        // The same, still untagged: ambience-only exports are lengths too.
        groups = MeditationPairing.group([
            track("1", "Orange Noise-untitled-60min-SC-830-AMBIENCE-501", 0, duration: 3600),
            track("2", "Orange Noise-untitled-480min-SC-830-AMBIENCE-502", 0, duration: 28800),
        ], pack: "Orange Noise")
        check(groups.map(\.title) == ["Orange Noise · 1 hr", "Orange Noise · 8 hr"],
              "ambience-only exports → lengths, got \(groups.map(\.title))")

        // Pre-mixed files numbered the same way.
        groups = MeditationPairing.group([
            track("m1", "Brown Noise 1 (Mixed)", 1, duration: 3600),
            track("m2", "Brown Noise 2 (Mixed)", 2, duration: 36000),
        ], pack: "Brown Noise")
        check(groups.map(\.title) == ["Brown Noise · 1 hr", "Brown Noise · 10 hr"],
              "numbered mixed → lengths, got \(groups.map(\.title))")

        // Two recordings of the same length stay two rows.
        groups = MeditationPairing.group([
            track("r1", "Rain 1 (Ambience)", 1, duration: 3600),
            track("r2", "Rain 2 (Ambience)", 2, duration: 3620),
        ], pack: "Rain")
        check(groups.map(\.title) == ["Rain 1", "Rain 2"], "same length stays apart, got \(groups.map(\.title))")

        // Numbered voice + ambience layers still pair.
        groups = MeditationPairing.group([
            track("v1", "Calm 1 (Voice)", 1, duration: 600),
            track("v2", "Calm 2 (Voice)", 2, duration: 1200),
            track("a1", "Calm 1 (Ambience)", 3, duration: 600),
            track("a2", "Calm 2 (Ambience)", 4, duration: 1200),
        ], pack: "Calm")
        check(groups.count == 2 && groups.allSatisfy(\.isLayered), "numbered layers pair, got \(groups.map(\.title))")

        // A course of numbered sessions is left alone.
        groups = MeditationPairing.group([
            track("d1", "Day 1", 1, duration: 600),
            track("d2", "Day 2", 2, duration: 900),
        ], pack: "Ten Days")
        check(groups.map(\.title) == ["Day 1", "Day 2"], "course untouched, got \(groups.map(\.title))")

        if failures == 0 {
            print("meditation pairing tests passed")
        } else {
            print("\(failures) failure(s)")
            exit(1)
        }
    }
}
