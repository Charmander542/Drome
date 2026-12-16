import Foundation

// Compiles against JamSessionModel.swift + LibraryMatcher.swift.
// Run: ios/scripts/run-jam-session-tests.sh

@main
enum JamSessionTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ message: String) {
        if cond {
            print("PASS  \(message)")
        } else {
            failures += 1
            print("FAIL  \(message)")
        }
    }

    static func track(_ title: String, artist: String = "Artist", by: String, id: String? = nil) -> JamTrackRef {
        JamTrackRef(
            serverID: id ?? title,
            title: title,
            artist: artist,
            album: "Album",
            addedByID: by,
            contentID: JamTrackRef.contentID(title: title, artist: artist))
    }

    static func snapshot(
        revision: UInt64,
        host: String,
        current: JamTrackRef,
        upcoming: [JamTrackRef] = [],
        position: TimeInterval = 10,
        playing: Bool = true,
        guests: Bool = true,
        at: Date
    ) -> JamPlaybackSnapshot {
        JamPlaybackSnapshot(
            revision: revision,
            hostID: host,
            current: current,
            upcoming: upcoming,
            position: position,
            isPlaying: playing,
            allowGuestControl: guests,
            positionAt: at)
    }

    static func envelope(
        _ kind: JamEnvelope.Kind,
        id: String,
        sender: String,
        at: Date,
        playback: JamPlaybackSnapshot? = nil,
        tracks: [JamTrackRef]? = nil,
        control: JamControlPatch? = nil,
        name: String? = nil,
        reaction: String? = nil,
        title: String? = nil,
        contentID: String? = nil
    ) -> JamEnvelope {
        JamEnvelope(
            messageID: id,
            kind: kind,
            senderID: sender,
            sentAt: at,
            playback: playback,
            displayName: name,
            reaction: reaction,
            trackTitle: title,
            contentID: contentID,
            tracks: tracks,
            control: control)
    }

    static func step(_ state: JamSessionState, _ event: JamEvent) -> (JamSessionState, [JamEffect]) {
        JamSessionReducer.reduce(state, event)
    }

    static func hostState(now: Date) -> JamSessionState {
        var state = JamSessionState()
        let joined = step(state, .join(localID: "host", displayName: "Ava", startedHere: true, now: now))
        state = joined.0
        let current = track("Now", by: "host")
        let published = step(state, .localPublish(
            current: current,
            upcoming: [track("Next", by: "host")],
            position: 4,
            isPlaying: true,
            now: now))
        return published.0
    }

    static func runModel() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        expect(
            JamTrackRef.contentID(title: "Song (feat. Guest)", artist: "Artist")
                == JamTrackRef.contentID(title: "Song", artist: "Artist"),
            "content id ignores a featured-artist suffix so two servers agree")

        var state = JamSessionState()
        let joining = step(state, .join(localID: "b", displayName: "Bea", startedHere: false, now: now))
        state = joining.0
        expect(state.phase == .connecting, "joiner starts in connecting")
        expect(joining.1.contains(.sendHello), "joiner says hello")
        expect(joining.1.contains(.sendRequestSnapshot), "late joiner requests a full snapshot")
        expect(joining.1.contains(.scheduleElection(JamSessionReducer.electionDelay)), "joiner arms host election")

        let seeded = hostState(now: now)
        expect(seeded.phase == .synced, "starter becomes host once the local queue is published")
        expect(seeded.isHost, "starter is host")
        expect(seeded.snapshot?.revision == 1, "first snapshot is revision 1")
        expect(seeded.snapshot?.hostID == "host", "snapshot names the host")

        let stalePlayback = snapshot(
            revision: 0,
            host: "host",
            current: track("Old", by: "host"),
            at: now)
        let stale = step(seeded, .message(
            envelope(.snapshot, id: "stale", sender: "host", at: now, playback: stalePlayback),
            localPosition: 4,
            now: now))
        expect(stale.0.snapshot?.revision == 1, "stale revision is ignored")
        expect(stale.0.snapshot?.current?.title == "Now", "stale snapshot does not rewind the queue")

        let again = step(stale.0, .message(
            envelope(.snapshot, id: "stale", sender: "host", at: now, playback: stalePlayback),
            localPosition: 4,
            now: now))
        expect(again.0.seenMessageIDs.filter { $0 == "stale" }.count == 1, "duplicate message id is stored once")
        expect(again.0.snapshot?.revision == 1, "duplicate message is a no-op")

        let driftedAt = now.addingTimeInterval(-2)
        var heart = seeded.snapshot!
        heart.position = 10
        heart.positionAt = driftedAt
        let drift = JamSessionReducer.correctedPosition(
            local: 10,
            position: heart.position,
            isPlaying: true,
            positionAt: heart.positionAt,
            now: now)
        expect(drift == 12, "playing heartbeat 2s ago corrects by the elapsed time")
        let close = JamSessionReducer.correctedPosition(
            local: 11.8,
            position: 10,
            isPlaying: true,
            positionAt: driftedAt,
            now: now)
        expect(close == nil, "sub-half-second drift does not seek")
        let staleDrift = JamSessionReducer.correctedPosition(
            local: 10,
            position: 10,
            isPlaying: true,
            positionAt: now.addingTimeInterval(-30),
            now: now)
        expect(staleDrift == nil, "a heartbeat older than 12s does not seek")
        let paused = JamSessionReducer.correctedPosition(
            local: 3,
            position: 10,
            isPlaying: false,
            positionAt: now.addingTimeInterval(-8),
            now: now)
        expect(paused == 10, "paused drift seeks to the sampled position, not position plus age")

        var guest = JamSessionState()
        guest.phase = .synced
        guest.localID = "guest"
        guest.displayName = "Bea"
        guest.participantIDs = ["host", "guest"]
        guest.snapshot = seeded.snapshot
        let added = track("Guest Pick", by: "")
        let propose = step(guest, .localPublish(
            current: track("Now", by: "host"),
            upcoming: [track("Next", by: "host"), added],
            position: 4,
            isPlaying: true,
            now: now))
        expect(propose.1.contains { if case .sendProposeAdd = $0 { return true }; return false },
               "guest add is a proposal, not a new host revision")
        expect(propose.0.snapshot?.revision == 1, "guest add does not bump the local revision")

        let hostAdd = step(seeded, .message(
            envelope(.proposeAdd, id: "add-1", sender: "guest", at: now, tracks: [track("Guest Pick", by: "guest")]),
            localPosition: 4,
            now: now))
        expect(hostAdd.0.snapshot?.revision == 2, "host accepts the add and bumps revision")
        expect(hostAdd.0.snapshot?.upcoming.last?.addedByID == "guest", "added-by stays with the guest")
        expect(hostAdd.1.contains(.sendSnapshot), "host broadcasts the new snapshot")

        let dupAdd = step(hostAdd.0, .message(
            envelope(.proposeAdd, id: "add-1", sender: "guest", at: now, tracks: [track("Guest Pick", by: "guest")]),
            localPosition: 4,
            now: now))
        expect(dupAdd.0.snapshot?.revision == 2, "replaying the same add does not insert it twice")

        var locked = hostAdd.0
        locked.snapshot?.allowGuestControl = false
        let refused = step(locked, .message(
            envelope(
                .proposeControl,
                id: "skip",
                sender: "guest",
                at: now,
                control: JamControlPatch(
                    isPlaying: false,
                    position: 1,
                    current: track("Hijack", by: "guest"),
                    upcoming: [])),
            localPosition: 4,
            now: now))
        expect(refused.0.snapshot?.revision == 2, "locked guest cannot pause or skip")
        expect(refused.0.snapshot?.current?.title == "Now", "locked control leaves the current song")

        let stillAdd = step(locked, .message(
            envelope(.proposeAdd, id: "add-2", sender: "guest", at: now, tracks: [track("Another", by: "guest")]),
            localPosition: 4,
            now: now))
        expect(stillAdd.0.snapshot?.upcoming.contains { $0.title == "Another" } == true,
               "locked guests can still add songs")

        var room = stillAdd.0
        room.localID = "alex"
        room.participantIDs = ["host", "alex", "bea"]
        room.snapshot?.hostID = "host"
        let handoff = step(room, .participants(["alex", "bea"], now: now))
        expect(handoff.0.snapshot?.hostID == "alex", "smallest remaining id becomes host")
        expect(handoff.0.snapshot?.revision == (room.snapshot?.revision ?? 0) + 1, "handoff bumps revision")
        expect(handoff.0.isHost, "local phone notices it is the new host")
        expect(handoff.1.contains(.sendSnapshot), "new host sends a full snapshot")

        var other = room
        other.localID = "bea"
        let waiting = step(other, .participants(["alex", "bea"], now: now))
        expect(waiting.0.snapshot?.hostID == "host", "non-winner does not claim the host id locally")
        expect(waiting.0.notice?.contains("Host left") == true, "everyone else sees that the host left")

        var elect = JamSessionState()
        elect.phase = .connecting
        elect.localID = "a"
        elect.participantIDs = ["b", "a"]
        let won = step(elect, .electionFired(now: now))
        expect(won.1.contains(.needsLocalSeed), "smallest id seeds when nobody sent a snapshot")
        elect.localID = "b"
        let lost = step(elect, .electionFired(now: now))
        expect(!lost.1.contains(.needsLocalSeed), "larger id waits instead of seeding a second queue")

        let beat = step(seeded, .heartbeatFired(position: 9, isPlaying: true, now: now.addingTimeInterval(5)))
        expect(beat.0.snapshot?.revision == seeded.snapshot?.revision, "heartbeat does not bump revision")
        expect(beat.1.contains(.sendHeartbeat), "host sends the heartbeat")
        expect(beat.0.snapshot?.position == 9, "heartbeat refreshes the playhead sample")

        let grown = step(seeded, .participants(["host", "late"], now: now))
        expect(grown.1.contains(.sendSnapshot), "host pushes a full snapshot when someone joins")

        let ended = seeded
        let recoverable = step(ended, .invalidated(recoverable: true, now: now))
        expect(recoverable.0.phase == .reconnecting, "system invalidation reconnects instead of ending")
        expect(recoverable.0.snapshot?.revision == seeded.snapshot?.revision, "reconnect keeps the last snapshot")
        let dropped = step(ended, .invalidated(recoverable: false, now: now))
        expect(dropped.0.phase == .ended, "session end is a terminal state")
        expect(dropped.1.contains(.clearBookmark), "ended session clears the rejoin bookmark")

        let left = step(seeded, .leave(now: now))
        expect(left.0.phase == .ended && left.0.userLeft, "leave ends the jam locally")
        let dismissed = step(left.0, .dismissEnded)
        expect(dismissed.0.phase == .idle, "dismiss returns to idle")

        let missing = seeded
        let skip = step(missing, .localUnplayable(contentID: missing.snapshot!.current!.contentID, title: "Now", now: now))
        expect(skip.0.snapshot?.current?.title == "Next", "host skips a song this phone cannot play")
        expect(skip.0.notice?.contains("Can't play") == true, "unplayable track surfaces a notice")
        expect(skip.1.contains(.sendSnapshot), "host tells the group about the skip")

        var follower = guest
        follower.snapshot = seeded.snapshot
        follower.localID = "guest"
        let localSkip = step(follower, .localUnplayable(contentID: follower.snapshot!.current!.contentID, title: "Now", now: now))
        expect(localSkip.0.snapshot?.current?.title == "Now", "guest skip does not rewrite the shared queue")
        expect(localSkip.1.contains(.skipLocalPlayback), "guest advances locally instead of stalling")

        var long = seeded.snapshot!
        long.upcoming = (0..<50).map { track("T\($0)", by: "host", id: "id-\($0)") }
        let trimmed = JamSessionReducer.trimmed(long)
        expect(trimmed.upcoming.count == JamSessionReducer.maxUpcoming, "messenger payload caps the queue at 40")

        expect(JamSessionReducer.retryDelay(afterFailedAttempt: 0) == 0.4, "first send retry waits 0.4s")
        expect(JamSessionReducer.retryDelay(afterFailedAttempt: 2) == 2.5, "third send retry waits 2.5s")
        expect(JamSessionReducer.retryDelay(afterFailedAttempt: 3) == nil, "sends stop after three failures")

        let fresh = JamRejoinBookmark(localID: "host", hostID: "host", revision: 4, savedAt: now.addingTimeInterval(-30))
        let rotten = JamRejoinBookmark(localID: "host", hostID: "host", revision: 4, savedAt: now.addingTimeInterval(-600))
        expect(JamSessionReducer.freshRejoin(fresh, now: now)?.revision == 4, "a bookmark from the last few minutes can rejoin")
        expect(JamSessionReducer.freshRejoin(rotten, now: now) == nil, "an old bookmark does not rejoin")

        let defaults = UserDefaults(suiteName: "drome.jam.tests") ?? .standard
        JamRejoinStore.save(fresh, defaults: defaults)
        expect(JamRejoinStore.load(defaults: defaults, now: now)?.hostID == "host", "bookmark round-trips through defaults")
        JamRejoinStore.clear(defaults: defaults)
        expect(JamRejoinStore.load(defaults: defaults, now: now) == nil, "clear removes the bookmark")

        let rejoining = JamSessionState()
        let armed = step(rejoining, .armRejoin(fresh, now: now))
        expect(armed.0.phase == .reconnecting, "cold start with a fresh bookmark shows reconnecting")
        let gaveUp = step(armed.0, .rejoinTimedOut(now: now))
        expect(gaveUp.0.phase == .ended, "rejoin gives up when no session arrives")
        expect(gaveUp.1.contains(.clearBookmark), "failed rejoin clears the bookmark")

        var live = seeded
        let named = step(live, .message(
            envelope(.hello, id: "hi", sender: "guest", at: now, name: "Bea"),
            localPosition: 1,
            now: now))
        expect(named.0.names["guest"] == "Bea", "hello stores a display name")
        live = named.0
        live.participantIDs = ["host", "guest"]
        expect(live.participants.first { $0.id == "guest" }?.initial == "B", "participant initial comes from the name")

        let burst = step(live, .reaction("🔥", now: now))
        expect(burst.0.reactions.count == 1, "reaction is kept locally")
        expect(burst.1.contains(.sendReaction("🔥")), "reaction is sent")
        let faded = step(burst.0, .prune(now: now.addingTimeInterval(10)))
        expect(faded.0.reactions.isEmpty, "reactions expire")

        let higher = snapshot(
            revision: 5,
            host: "host",
            current: track("Now", by: "host"),
            upcoming: [track("Next", by: "host"), track("Guest Pick", by: "guest")],
            position: 20,
            at: now)
        var behind = guest
        behind.pendingAdds = [track("Guest Pick", by: "guest"), track("Still Pending", by: "guest")]
        let caught = step(behind, .message(
            envelope(.snapshot, id: "full", sender: "host", at: now, playback: higher),
            localPosition: 1,
            now: now))
        expect(caught.0.phase == .synced, "snapshot moves a joiner to synced")
        expect(caught.0.snapshot?.revision == 5, "joiner adopts the higher revision")
        expect(caught.1.contains { if case .applyPlayback = $0 { return true }; return false }, "joiner applies the full snapshot")
        expect(caught.0.pendingAdds.map(\.title) == ["Still Pending"], "pending adds already in the snapshot are dropped")
        expect(caught.1.contains { if case .sendProposeAdd(let tracks) = $0 { return tracks.contains { $0.title == "Still Pending" } }; return false },
               "adds the snapshot missed are sent again")

        let wire = envelope(.snapshot, id: "wire", sender: "host", at: now, playback: seeded.snapshot)
        let data = try! JSONEncoder().encode(wire)
        let decoded = try! JSONDecoder().decode(JamEnvelope.self, from: data)
        expect(decoded == wire, "jam messages round-trip through JSON")

        let title = JamSessionReducer.bannerTitle(
            phase: .synced,
            participantCount: 3,
            startedHere: true,
            eligible: false,
            endedReason: nil)
        expect(title == "Jam · 3", "synced banner counts listeners")
        expect(
            JamSessionReducer.bannerTitle(phase: .reconnecting, participantCount: 2, startedHere: false, eligible: true, endedReason: nil) == "Reconnecting…",
            "reconnecting banner is explicit")
        expect(
            JamSessionReducer.bannerTitle(phase: .ended, participantCount: 0, startedHere: false, eligible: false, endedReason: "Jam ended") == "Jam ended",
            "ended banner uses the reason")

        let quiet = seeded
        let same = step(quiet, .localPublish(
            current: quiet.snapshot!.current!,
            upcoming: quiet.snapshot!.upcoming,
            position: 4.2,
            isPlaying: true,
            now: now))
        expect(same.0.snapshot?.revision == quiet.snapshot?.revision, "a tiny playhead move does not publish a new revision")
        expect(!same.1.contains(.sendSnapshot), "unchanged host state is not broadcast")

        let toggled = step(seeded, .setGuestControl(false, now: now))
        expect(toggled.0.snapshot?.allowGuestControl == false, "host can lock playback")
        expect(toggled.0.snapshot?.revision == 2, "lock bumps revision")
        let guestToggle = step(guest, .setGuestControl(true, now: now))
        expect(guestToggle.0.notice?.contains("Only the host") == true, "guest cannot change the lock")
    }

    static func main() {
        runModel()
        if failures == 0 {
            print("ALL PASSED")
        } else {
            print("\(failures) FAILED")
            exit(1)
        }
    }
}
