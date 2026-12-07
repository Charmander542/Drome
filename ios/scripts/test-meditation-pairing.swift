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

        if failures == 0 {
            print("meditation pairing tests passed")
        } else {
            print("\(failures) failure(s)")
            exit(1)
        }
    }
}
