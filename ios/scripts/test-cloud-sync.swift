import Foundation

@main
struct CloudSyncTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if condition {
            print("ok   \(message)")
        } else {
            failures += 1
            print("FAIL \(message)")
        }
    }

    static func skip(_ song: String, _ at: Double) -> CloudTaste.Skip {
        CloudTaste.Skip(songId: song, artistId: "a-\(song)", artistName: nil, genre: "rock", at: at)
    }

    static func pick(_ key: String, _ value: Int, _ at: Double) -> CloudTaste.Pick {
        CloudTaste.Pick(kind: "artist", key: key, name: key, value: value, at: at)
    }

    static func main() {
        // Settings policy
        check(CloudSettingsPolicy.syncs("drome.accent.preset"), "accent colour syncs")
        check(CloudSettingsPolicy.syncs("drome.playlistOrder.user@server"), "per-account playlist order syncs")
        check(CloudSettingsPolicy.syncs("drome.vibeFeedback.user.chill"), "per-vibe skips sync")
        check(!CloudSettingsPolicy.syncs("drome.accounts"), "the account list stays on the device")
        check(!CloudSettingsPolicy.syncs("drome.activeAccount"), "the signed-in account stays on the device")
        check(!CloudSettingsPolicy.syncs("drome.lyricsRouteLagMs"), "Bluetooth lyric lag stays on the device")
        check(!CloudSettingsPolicy.syncs("drome.mfy.contents.user"), "Made for you caches stay on the device")
        check(!CloudSettingsPolicy.syncs("drome.playbackSessions.user"), "playback snapshots stay on the device")
        check(!CloudSettingsPolicy.syncs("boop.cloudSync.enabled"), "the iCloud switch itself stays on the device")
        check(!CloudSettingsPolicy.syncs("boop.wide.section"), "sidebar position stays on the device")

        // Picks: the newer save wins as a whole set.
        var phone = CloudTaste(picksSavedAt: 100, picks: [pick("a", 1, 90)])
        var mac = CloudTaste(picksSavedAt: 200, picks: [pick("b", -1, 190)])
        var merged = CloudTaste.merge(phone, mac)
        check(merged.picks == [pick("b", -1, 190)] && merged.picksSavedAt == 200, "newer Tune Your Taste save wins")
        check(CloudTaste.merge(mac, phone) == merged, "merge is order-independent for picks")

        // Skips: union, deduplicated by song and second, newest kept.
        phone = CloudTaste(skips: [skip("s1", 10), skip("s2", 20)])
        mac = CloudTaste(skips: [skip("s2", 20.4), skip("s3", 30)])
        merged = CloudTaste.merge(phone, mac)
        check(merged.skips.map(\.songId) == ["s1", "s2", "s3"], "skips merge without duplicates, oldest first")

        // A clear on one device drops the other's older skips.
        phone = CloudTaste(skipsClearedAt: 25, skips: [skip("s9", 40)])
        mac = CloudTaste(skips: [skip("s1", 10), skip("s2", 20), skip("s3", 30)])
        merged = CloudTaste.merge(phone, mac)
        check(merged.skipsClearedAt == 25, "the clear time travels")
        check(merged.skips.map(\.songId) == ["s3", "s9"], "skips before a clear are dropped everywhere")

        // Cap
        let many = CloudTaste(skips: (0..<500).map { skip("s\($0)", Double($0)) })
        merged = CloudTaste.merge(many, CloudTaste())
        check(merged.skips.count == CloudTaste.maxSkips, "skips are capped at \(CloudTaste.maxSkips)")
        check(merged.skips.last?.songId == "s499", "the cap keeps the newest skips")

        // Merging with itself is stable (no endless iCloud writes).
        check(CloudTaste.merge(merged, merged) == merged, "merging a copy with itself changes nothing")

        // Podcast keys
        check(CloudPodcasts.positionKey(feedURL: "https://f", episodeID: "e1") == "https://f|e1", "position key")

        if failures > 0 {
            print("\(failures) failure(s)")
            exit(1)
        }
        print("All cloud sync checks passed")
    }
}
