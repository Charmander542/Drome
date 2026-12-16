import Foundation

/// SharePlay / Jam session logic with no GroupActivities and no player.
/// `PlayerEngine` performs the effects; tests drive `JamSessionReducer` directly.
///
/// The host's snapshot is the queue. Messages carry a revision, a message id,
/// and a playhead sample. Lower revisions and duplicate ids are ignored.
/// Guests add songs with `proposeAdd`. Play, pause, seek, and skip are
/// `proposeControl`, and the host can refuse those.

enum JamPhase: String, Codable, Equatable {
    case idle
    case connecting
    case synced
    case reconnecting
    case ended
}

struct JamParticipant: Codable, Equatable, Identifiable {
    var id: String
    var displayName: String
    var isHost: Bool

    var initial: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }
}

struct JamTrackRef: Codable, Equatable, Hashable {
    var serverID: String
    var title: String
    var artist: String
    var album: String?
    var addedByID: String
    var contentID: String

    /// Same folding as `LibraryMatcher.normalize`, kept here so the reducer
    /// tests don't have to compile the library client. Two phones agree on a
    /// song by title and artist, not by a per-user server id.
    static func contentID(title: String, artist: String) -> String {
        "\(fold(title))|\(fold(artist))"
    }

    static func fold(_ raw: String) -> String {
        var s = raw.lowercased()
        for token in ["(feat.", "(ft.", "(with ", "- remaster", "(remaster", "[remaster"] {
            if let range = s.range(of: token) {
                s = String(s[..<range.lowerBound])
            }
        }
        let allowed = CharacterSet.alphanumerics.union(.whitespaces)
        s = String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : " " })
        return s
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct JamPlaybackSnapshot: Codable, Equatable {
    var revision: UInt64
    var hostID: String
    var current: JamTrackRef?
    var upcoming: [JamTrackRef]
    var position: TimeInterval
    var isPlaying: Bool
    /// When false, guests can still add songs but cannot move the playhead.
    var allowGuestControl: Bool
    var positionAt: Date

    var queueContentIDs: [String] {
        var ids: [String] = []
        if let current { ids.append(current.contentID) }
        ids.append(contentsOf: upcoming.map(\.contentID))
        return ids
    }
}

struct JamControlPatch: Codable, Equatable {
    var isPlaying: Bool
    var position: TimeInterval
    var current: JamTrackRef
    var upcoming: [JamTrackRef]
}

struct JamReaction: Codable, Equatable, Identifiable {
    var id: String
    var emoji: String
    var senderID: String
    var at: Date
}

struct JamEnvelope: Codable, Equatable {
    enum Kind: String, Codable {
        case hello
        case snapshot
        case requestSnapshot
        case heartbeat
        case reaction
        case unplayable
        case proposeAdd
        case proposeControl
    }

    var messageID: String
    var kind: Kind
    var senderID: String
    var sentAt: Date
    var playback: JamPlaybackSnapshot?
    var displayName: String?
    var reaction: String?
    var trackTitle: String?
    var contentID: String?
    var tracks: [JamTrackRef]?
    var control: JamControlPatch?

    func trimmedForMessenger() -> JamEnvelope {
        var copy = self
        if let playback {
            copy.playback = JamSessionReducer.trimmed(playback)
        }
        if let tracks {
            copy.tracks = Array(tracks.prefix(JamSessionReducer.maxUpcoming))
        }
        return copy
    }
}

struct JamRejoinBookmark: Codable, Equatable {
    var localID: String
    var hostID: String
    var revision: UInt64
    var savedAt: Date
}

enum JamRejoinStore {
    static let defaultsKey = "drome.jam.rejoin"
    static let window: TimeInterval = 180

    static func fresh(_ bookmark: JamRejoinBookmark, now: Date) -> JamRejoinBookmark? {
        now.timeIntervalSince(bookmark.savedAt) <= window ? bookmark : nil
    }

    static func load(defaults: UserDefaults = .standard, now: Date = Date()) -> JamRejoinBookmark? {
        guard let data = defaults.data(forKey: defaultsKey),
              let bookmark = try? JSONDecoder().decode(JamRejoinBookmark.self, from: data)
        else { return nil }
        return fresh(bookmark, now: now)
    }

    static func save(_ bookmark: JamRejoinBookmark, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(bookmark) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey)
    }

    static func bookmark(from state: JamSessionState, now: Date) -> JamRejoinBookmark? {
        guard let snap = state.snapshot, !state.localID.isEmpty, state.phase == .synced else { return nil }
        return JamRejoinBookmark(
            localID: state.localID,
            hostID: snap.hostID,
            revision: snap.revision,
            savedAt: now)
    }
}

struct JamSessionState: Equatable {
    var phase: JamPhase = .idle
    var localID: String = ""
    var displayName: String = "Listener"
    var startedHere: Bool = false
    var participantIDs: [String] = []
    var names: [String: String] = [:]
    var snapshot: JamPlaybackSnapshot?
    var seenMessageIDs: [String] = []
    var notice: String?
    var endedReason: String?
    var unplayable: [String] = []
    var reactions: [JamReaction] = []
    var pendingAdds: [JamTrackRef] = []
    var sessionGeneration: Int = 0
    var userLeft: Bool = false
    var rejoinHostID: String?
    var rejoinRevision: UInt64 = 0
    var rejoinArmed: Bool = false
    var unplayableSkips: Int = 0

    var isLive: Bool {
        switch phase {
        case .connecting, .synced, .reconnecting: return true
        case .idle, .ended: return false
        }
    }

    var isHost: Bool {
        guard isLive, let host = snapshot?.hostID, !localID.isEmpty else { return false }
        return host == localID
    }

    var allowsGuestControl: Bool {
        snapshot?.allowGuestControl ?? true
    }

    /// Outside a jam, local playback is unrestricted.
    var canControlPlayback: Bool {
        guard isLive else { return true }
        if isHost { return true }
        return allowsGuestControl
    }

    var participants: [JamParticipant] {
        participantIDs.map { id in
            JamParticipant(
                id: id,
                displayName: names[id] ?? (id == localID ? displayName : "Listener"),
                isHost: snapshot?.hostID == id)
        }
    }

    func addedByID(forContentID contentID: String) -> String? {
        if snapshot?.current?.contentID == contentID {
            return snapshot?.current?.addedByID
        }
        return snapshot?.upcoming.first { $0.contentID == contentID }?.addedByID
    }

    mutating func remember(_ messageID: String) -> Bool {
        guard !messageID.isEmpty else { return true }
        if seenMessageIDs.contains(messageID) { return false }
        seenMessageIDs.append(messageID)
        if seenMessageIDs.count > JamSessionReducer.seenCap {
            seenMessageIDs.removeFirst(seenMessageIDs.count - JamSessionReducer.seenCap)
        }
        return true
    }
}

enum JamEffect: Equatable {
    case sendHello
    case sendSnapshot
    case sendRequestSnapshot
    case sendHeartbeat
    case sendReaction(String)
    case sendUnplayable(contentID: String, title: String)
    case sendProposeAdd([JamTrackRef])
    case sendProposeControl(JamControlPatch)
    case applyPlayback(JamPlaybackSnapshot, seek: Bool)
    case seek(TimeInterval)
    case setPlaying(Bool)
    case scheduleElection(TimeInterval)
    case cancelElection
    case scheduleHeartbeat
    case cancelHeartbeat
    case needsLocalSeed
    case skipLocalPlayback
    case persistBookmark
    case clearBookmark
    case scheduleReactionPrune
}

enum JamEvent: Equatable {
    case join(localID: String, displayName: String, startedHere: Bool, now: Date)
    case waiting
    case joinedTransport(now: Date)
    case invalidated(recoverable: Bool, now: Date)
    case participants([String], now: Date)
    case message(JamEnvelope, localPosition: TimeInterval, now: Date)
    case localPublish(current: JamTrackRef, upcoming: [JamTrackRef], position: TimeInterval, isPlaying: Bool, now: Date)
    case setGuestControl(Bool, now: Date)
    case reaction(String, now: Date)
    case localUnplayable(contentID: String, title: String, now: Date)
    case electionFired(now: Date)
    case heartbeatFired(position: TimeInterval, isPlaying: Bool, now: Date)
    case leave(now: Date)
    case dismissEnded
    case foreground(now: Date)
    case rename(String, now: Date)
    case armRejoin(JamRejoinBookmark, now: Date)
    case rejoinTimedOut(now: Date)
    case prune(now: Date)
}

enum JamSessionReducer {
    static let maxUpcoming = 40
    static let seenCap = 128
    static let driftIgnore: TimeInterval = 0.45
    static let driftStale: TimeInterval = 12
    static let electionDelay: TimeInterval = 6
    static let heartbeatInterval: TimeInterval = 5
    static let reactionTTL: TimeInterval = 4
    static let maxReactions = 6
    static let messengerByteBudget = 200_000
    static let maxUnplayableSkips = 8
    static let controlLockedNotice = "The host has playback locked. You can still add songs."

    static func reduce(_ state: JamSessionState, _ event: JamEvent) -> (JamSessionState, [JamEffect]) {
        var state = state
        var effects: [JamEffect] = []

        switch event {
        case .join(let localID, let displayName, let startedHere, let now):
            state.sessionGeneration += 1
            state.localID = localID
            state.displayName = displayName
            state.names[localID] = displayName
            state.startedHere = startedHere || state.startedHere
            state.userLeft = false
            state.endedReason = nil
            state.unplayableSkips = 0
            if !state.participantIDs.contains(localID) {
                state.participantIDs.append(localID)
            }
            if var snap = state.snapshot {
                // FaceTime mints a new participant id when the app comes back.
                // The phone that was hosting keeps the queue and tells everyone.
                if state.startedHere, snap.hostID != localID {
                    snap.hostID = localID
                    snap.revision += 1
                    snap.positionAt = now
                    state.snapshot = snap
                    effects.append(.sendSnapshot)
                    effects.append(.persistBookmark)
                }
                state.phase = .synced
                state.notice = nil
                state.rejoinArmed = false
                effects.append(.cancelElection)
                if state.isHost { effects.append(.scheduleHeartbeat) }
            } else {
                state.phase = .connecting
                state.notice = state.startedHere ? "Starting the jam…" : "Joining the jam…"
                if state.startedHere || state.rejoinHostID == localID {
                    state.startedHere = true
                    effects.append(.cancelElection)
                    effects.append(.needsLocalSeed)
                } else {
                    effects.append(.scheduleElection(electionDelay))
                }
            }
            effects.append(.sendHello)
            effects.append(.sendRequestSnapshot)

        case .waiting:
            guard state.isLive else { break }
            state.phase = .reconnecting
            state.notice = "Reconnecting…"

        case .joinedTransport:
            if state.snapshot != nil {
                state.phase = .synced
                state.rejoinArmed = false
                state.notice = nil
                effects.append(.sendRequestSnapshot)
                if state.isHost {
                    effects.append(.scheduleHeartbeat)
                }
            } else if state.phase == .reconnecting {
                state.phase = .connecting
                state.notice = "Joining the jam…"
            }

        case .invalidated(let recoverable, _):
            state.sessionGeneration += 1
            effects.append(.cancelHeartbeat)
            effects.append(.cancelElection)
            if state.userLeft || !recoverable {
                state.phase = .ended
                state.endedReason = "Jam ended"
                state.notice = "Jam ended"
                state.rejoinArmed = false
                effects.append(.clearBookmark)
            } else {
                state.phase = .reconnecting
                state.notice = "Reconnecting…"
            }

        case .participants(let incoming, let now):
            let previous = state.participantIDs
            let ordered = absorbParticipants(existing: previous, incoming: incoming, localID: state.localID)
            let oldHost = state.snapshot?.hostID
            if let oldHost, !ordered.contains(oldHost), var snap = state.snapshot {
                let winner = ordered.min() ?? state.localID
                if winner == state.localID {
                    snap.hostID = state.localID
                    snap.revision += 1
                    snap.positionAt = now
                    state.snapshot = snap
                    state.phase = .synced
                    state.notice = "You're hosting the jam now"
                    effects.append(.sendSnapshot)
                    effects.append(.scheduleHeartbeat)
                    effects.append(.persistBookmark)
                } else {
                    effects.append(.cancelHeartbeat)
                    state.notice = "Host left. Waiting for the new host…"
                }
            } else if state.isHost, ordered.contains(where: { !previous.contains($0) }) {
                effects.append(.sendSnapshot)
            }
            state.participantIDs = ordered

        case .message(let envelope, let localPosition, let now):
            guard state.remember(envelope.messageID) else { break }
            applyMessage(envelope, localPosition: localPosition, now: now, state: &state, effects: &effects)

        case .localPublish(let current, let upcoming, let position, let isPlaying, let now):
            publishLocal(
                current: current,
                upcoming: upcoming,
                position: position,
                isPlaying: isPlaying,
                now: now,
                state: &state,
                effects: &effects)

        case .setGuestControl(let allow, let now):
            guard state.isHost, var snap = state.snapshot else {
                state.notice = "Only the host can change jam controls"
                break
            }
            guard snap.allowGuestControl != allow else { break }
            snap.allowGuestControl = allow
            snap.revision += 1
            snap.positionAt = now
            state.snapshot = snap
            effects.append(.sendSnapshot)
            effects.append(.persistBookmark)

        case .reaction(let emoji, let now):
            guard state.isLive else { break }
            let trimmed = String(emoji.prefix(8))
            guard !trimmed.isEmpty else { break }
            state.reactions.append(JamReaction(
                id: "local-\(state.reactions.count)-\(Int(now.timeIntervalSince1970))",
                emoji: trimmed,
                senderID: state.localID,
                at: now))
            effects.append(.sendReaction(trimmed))
            effects.append(.scheduleReactionPrune)

        case .localUnplayable(let contentID, let title, let now):
            noteUnplayable(contentID: contentID, title: title, now: now, state: &state, effects: &effects)

        case .electionFired:
            guard state.snapshot == nil,
                  state.phase == .connecting || state.phase == .reconnecting
            else { break }
            let ids = state.participantIDs.isEmpty ? [state.localID] : state.participantIDs
            let winner = ids.min()
            let wasHost = state.rejoinHostID == state.localID && !state.localID.isEmpty
            if state.startedHere || wasHost || winner == state.localID {
                state.startedHere = true
                effects.append(.needsLocalSeed)
            } else {
                state.notice = "Waiting for the host…"
            }

        case .heartbeatFired(let position, let isPlaying, let now):
            guard state.isHost, var snap = state.snapshot else { break }
            snap.position = max(0, position)
            snap.isPlaying = isPlaying
            snap.positionAt = now
            state.snapshot = snap
            effects.append(.sendHeartbeat)

        case .leave:
            state.userLeft = true
            state.phase = .ended
            state.endedReason = "You left the jam"
            state.notice = "Jam ended"
            state.rejoinArmed = false
            effects.append(.cancelHeartbeat)
            effects.append(.cancelElection)
            effects.append(.clearBookmark)

        case .dismissEnded:
            guard state.phase == .ended else { break }
            state = JamSessionState()

        case .foreground:
            guard state.isLive else { break }
            effects.append(.sendRequestSnapshot)
            if state.isHost { effects.append(.sendHeartbeat) }

        case .rename(let name, _):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { break }
            state.displayName = trimmed
            if !state.localID.isEmpty {
                state.names[state.localID] = trimmed
            }
            if state.isLive { effects.append(.sendHello) }

        case .armRejoin(let bookmark, _):
            state.phase = .reconnecting
            state.localID = bookmark.localID
            state.rejoinHostID = bookmark.hostID
            state.rejoinRevision = bookmark.revision
            state.rejoinArmed = true
            state.notice = "Rejoining the jam…"
            state.userLeft = false

        case .rejoinTimedOut:
            guard state.rejoinArmed, state.snapshot == nil, state.phase == .reconnecting else { break }
            state.phase = .ended
            state.endedReason = "Couldn't rejoin the jam"
            state.notice = "Couldn't rejoin the jam"
            state.rejoinArmed = false
            effects.append(.clearBookmark)

        case .prune:
            break
        }

        if let now = event.timestamp {
            state.reactions = state.reactions.filter { now.timeIntervalSince($0.at) < reactionTTL }
        }
        if state.reactions.count > maxReactions {
            state.reactions = Array(state.reactions.suffix(maxReactions))
        }
        return (state, effects)
    }

    static func expectedPosition(
        position: TimeInterval,
        isPlaying: Bool,
        positionAt: Date,
        now: Date
    ) -> TimeInterval {
        let age = now.timeIntervalSince(positionAt)
        guard isPlaying else { return max(0, position) }
        let clamped = min(max(age, 0), driftStale)
        return max(0, position + clamped)
    }

    static func correctedPosition(
        local: TimeInterval,
        position: TimeInterval,
        isPlaying: Bool,
        positionAt: Date,
        now: Date,
        ignoreBelow: TimeInterval = driftIgnore,
        staleAfter: TimeInterval = driftStale
    ) -> TimeInterval? {
        let age = now.timeIntervalSince(positionAt)
        if age > staleAfter || age < -1 { return nil }
        let expected = expectedPosition(
            position: position,
            isPlaying: isPlaying,
            positionAt: positionAt,
            now: now)
        guard expected.isFinite, local.isFinite else { return nil }
        if abs(expected - local) < ignoreBelow { return nil }
        return expected
    }

    static func retryDelay(afterFailedAttempt attempt: Int) -> TimeInterval? {
        switch attempt {
        case 0: return 0.4
        case 1: return 1.2
        case 2: return 2.5
        default: return nil
        }
    }

    static func trimmed(_ snapshot: JamPlaybackSnapshot) -> JamPlaybackSnapshot {
        var copy = snapshot
        if copy.upcoming.count > maxUpcoming {
            copy.upcoming = Array(copy.upcoming.prefix(maxUpcoming))
        }
        while copy.upcoming.count > 1, encodedBytes(copy) > messengerByteBudget {
            copy.upcoming.removeLast()
        }
        return copy
    }

    static func bannerTitle(phase: JamPhase, participantCount: Int, startedHere: Bool, eligible: Bool, endedReason: String?) -> String {
        switch phase {
        case .connecting:
            return startedHere ? "Starting the jam…" : "Joining the jam…"
        case .reconnecting:
            return "Reconnecting…"
        case .ended:
            return endedReason ?? "Jam ended"
        case .synced:
            return participantCount > 1 ? "Jam · \(participantCount)" : "Waiting for someone to join"
        case .idle:
            return eligible ? "On FaceTime · tap to join" : "Start a Jam"
        }
    }

    static func freshRejoin(_ bookmark: JamRejoinBookmark, now: Date) -> JamRejoinBookmark? {
        JamRejoinStore.fresh(bookmark, now: now)
    }

    // MARK: - Private

    private static func applyMessage(
        _ envelope: JamEnvelope,
        localPosition: TimeInterval,
        now: Date,
        state: inout JamSessionState,
        effects: inout [JamEffect]
    ) {
        switch envelope.kind {
        case .hello:
            if let name = envelope.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                state.names[envelope.senderID] = name
            }

        case .requestSnapshot:
            if state.isHost, state.snapshot != nil {
                effects.append(.sendSnapshot)
            }

        case .snapshot, .heartbeat:
            guard let playback = envelope.playback else { return }
            applyAuthoritative(
                playback,
                kind: envelope.kind,
                senderID: envelope.senderID,
                localPosition: localPosition,
                now: now,
                state: &state,
                effects: &effects)

        case .proposeAdd:
            guard state.isHost, let tracks = envelope.tracks, var snap = state.snapshot else { return }
            let appended = appendUnique(upcoming: snap.upcoming, current: snap.current, tracks: tracks, addedBy: envelope.senderID)
            guard appended.changed else { return }
            snap.upcoming = appended.upcoming
            snap.revision += 1
            snap.positionAt = now
            state.snapshot = snap
            state.phase = .synced
            effects.append(.sendSnapshot)
            effects.append(.applyPlayback(snap, seek: false))
            effects.append(.scheduleHeartbeat)
            effects.append(.persistBookmark)

        case .proposeControl:
            guard state.isHost, let patch = envelope.control, var snap = state.snapshot else { return }
            let senderIsHost = envelope.senderID == snap.hostID
            guard snap.allowGuestControl || senderIsHost else { return }
            let attributed = attributing(
                current: patch.current,
                upcoming: patch.upcoming,
                previous: snap,
                localID: envelope.senderID)
            snap.current = attributed.current
            snap.upcoming = Array(attributed.upcoming.prefix(maxUpcoming))
            snap.position = max(0, patch.position)
            snap.isPlaying = patch.isPlaying
            snap.revision += 1
            snap.positionAt = now
            state.snapshot = snap
            state.phase = .synced
            effects.append(.sendSnapshot)
            effects.append(.applyPlayback(snap, seek: true))
            effects.append(.scheduleHeartbeat)
            effects.append(.persistBookmark)

        case .reaction:
            guard let emoji = envelope.reaction, !emoji.isEmpty else { return }
            state.reactions.append(JamReaction(
                id: envelope.messageID,
                emoji: String(emoji.prefix(8)),
                senderID: envelope.senderID,
                at: envelope.sentAt))
            effects.append(.scheduleReactionPrune)

        case .unplayable:
            let name = state.names[envelope.senderID] ?? "Someone"
            let title = envelope.trackTitle ?? "a song"
            state.notice = "\(name) can't play “\(title)”"
        }
    }

    private static func applyAuthoritative(
        _ playback: JamPlaybackSnapshot,
        kind: JamEnvelope.Kind,
        senderID: String,
        localPosition: TimeInterval,
        now: Date,
        state: inout JamSessionState,
        effects: inout [JamEffect]
    ) {
        let localRevision = state.snapshot?.revision ?? 0
        if playback.revision < localRevision { return }

        if playback.revision == localRevision, let current = state.snapshot {
            let sameSong = current.current?.contentID == playback.current?.contentID
            let sameQueue = current.upcoming.map(\.contentID) == playback.upcoming.map(\.contentID)
            if sameSong && sameQueue {
                if current.isPlaying != playback.isPlaying, senderID == playback.hostID {
                    state.snapshot?.isPlaying = playback.isPlaying
                    effects.append(.setPlaying(playback.isPlaying))
                }
                if sameSong, let track = playback.current,
                   state.unplayable.contains(track.contentID) == false,
                   let target = correctedPosition(
                    local: localPosition,
                    position: playback.position,
                    isPlaying: playback.isPlaying,
                    positionAt: playback.positionAt,
                    now: now)
                {
                    effects.append(.seek(target))
                }
                return
            }
            // Same revision, different queue: only the host may replace it.
            guard senderID == playback.hostID else { return }
        }

        state.snapshot = playback
        state.phase = .synced
        state.rejoinArmed = false
        if state.notice == "Joining the jam…"
            || state.notice == "Starting the jam…"
            || state.notice == "Reconnecting…"
            || state.notice == "Rejoining the jam…"
            || state.notice == "Waiting for the host…"
        {
            state.notice = nil
        }
        effects.append(.cancelElection)
        if playback.hostID == state.localID {
            effects.append(.scheduleHeartbeat)
        } else {
            effects.append(.cancelHeartbeat)
        }
        effects.append(.applyPlayback(playback, seek: kind == .snapshot || kind == .heartbeat))
        effects.append(.persistBookmark)
        let known = Set(playback.queueContentIDs)
        state.pendingAdds.removeAll { known.contains($0.contentID) }
        if !state.isHost, !state.pendingAdds.isEmpty {
            effects.append(.sendProposeAdd(state.pendingAdds))
        }
    }

    private static func publishLocal(
        current: JamTrackRef,
        upcoming: [JamTrackRef],
        position: TimeInterval,
        isPlaying: Bool,
        now: Date,
        state: inout JamSessionState,
        effects: inout [JamEffect]
    ) {
        guard state.isLive else { return }
        let upcoming = Array(upcoming.prefix(maxUpcoming))

        if state.snapshot == nil,
           state.startedHere || state.rejoinHostID == state.localID
        {
            var snap = JamPlaybackSnapshot(
                revision: max(state.rejoinRevision, 1),
                hostID: state.localID,
                current: current,
                upcoming: upcoming,
                position: max(0, position),
                isPlaying: isPlaying,
                allowGuestControl: true,
                positionAt: now)
            let attributed = attributing(current: current, upcoming: upcoming, previous: nil, localID: state.localID)
            snap.current = attributed.current
            snap.upcoming = attributed.upcoming
            state.snapshot = snap
            state.phase = .synced
            state.startedHere = true
            state.rejoinArmed = false
            state.notice = nil
            effects.append(.cancelElection)
            effects.append(.sendSnapshot)
            effects.append(.scheduleHeartbeat)
            effects.append(.persistBookmark)
            return
        }

        guard var snap = state.snapshot else {
            let tagged = tagAdds(upcoming, localID: state.localID)
            guard !tagged.isEmpty else { return }
            state.pendingAdds = tagged
            effects.append(.sendProposeAdd(tagged))
            return
        }

        if state.isHost {
            let attributed = attributing(current: current, upcoming: upcoming, previous: snap, localID: state.localID)
            let queueChanged = snap.current?.contentID != attributed.current.contentID
                || snap.upcoming.map(\.contentID) != attributed.upcoming.map(\.contentID)
            let playChanged = snap.isPlaying != isPlaying
            let expected = expectedPosition(
                position: snap.position,
                isPlaying: snap.isPlaying,
                positionAt: snap.positionAt,
                now: now)
            let seeked = !queueChanged && abs(expected - position) > 2
            guard queueChanged || playChanged || seeked else { return }
            snap.current = attributed.current
            snap.upcoming = attributed.upcoming
            snap.position = max(0, position)
            snap.isPlaying = isPlaying
            snap.revision += 1
            snap.positionAt = now
            state.snapshot = snap
            effects.append(.sendSnapshot)
            effects.append(.persistBookmark)
            return
        }

        let known = Set(snap.queueContentIDs)
        let fresh = ([current] + upcoming).filter { !known.contains($0.contentID) }
        if !fresh.isEmpty {
            let tagged = fresh.map { track -> JamTrackRef in
                var copy = track
                if copy.addedByID.isEmpty { copy.addedByID = state.localID }
                return copy
            }
            state.pendingAdds.append(contentsOf: tagged)
            effects.append(.sendProposeAdd(tagged))
        }

        guard state.canControlPlayback else { return }
        let songChanged = snap.current?.contentID != current.contentID
        let playChanged = snap.isPlaying != isPlaying
        let expected = expectedPosition(
            position: snap.position,
            isPlaying: snap.isPlaying,
            positionAt: snap.positionAt,
            now: now)
        let seeked = !songChanged && abs(expected - position) > 2
        guard songChanged || playChanged || seeked else { return }
        effects.append(.sendProposeControl(JamControlPatch(
            isPlaying: isPlaying,
            position: max(0, position),
            current: current,
            upcoming: upcoming)))
    }

    private static func noteUnplayable(
        contentID: String,
        title: String,
        now: Date,
        state: inout JamSessionState,
        effects: inout [JamEffect]
    ) {
        if !state.unplayable.contains(contentID) {
            state.unplayable.append(contentID)
        }
        state.unplayableSkips += 1
        state.notice = "Can't play “\(title)” on this phone"
        effects.append(.sendUnplayable(contentID: contentID, title: title))
        guard state.unplayableSkips <= maxUnplayableSkips else { return }

        if state.isHost, var snap = state.snapshot {
            let queue = ([snap.current].compactMap { $0 } + snap.upcoming)
                .filter { !state.unplayable.contains($0.contentID) }
            if let next = queue.first {
                snap.current = next
                snap.upcoming = Array(queue.dropFirst().prefix(maxUpcoming))
                snap.position = 0
                snap.isPlaying = true
            } else {
                snap.current = nil
                snap.upcoming = []
                snap.isPlaying = false
            }
            snap.revision += 1
            snap.positionAt = now
            state.snapshot = snap
            effects.append(.sendSnapshot)
            if snap.current != nil {
                effects.append(.applyPlayback(snap, seek: false))
            }
            effects.append(.persistBookmark)
        } else {
            effects.append(.skipLocalPlayback)
        }
    }

    private static func absorbParticipants(existing: [String], incoming: [String], localID: String) -> [String] {
        var ordered: [String] = []
        for id in existing where incoming.contains(id) && !ordered.contains(id) {
            ordered.append(id)
        }
        for id in incoming where !ordered.contains(id) {
            ordered.append(id)
        }
        if !localID.isEmpty, incoming.contains(localID), !ordered.contains(localID) {
            ordered.append(localID)
        }
        return ordered
    }

    private static func attributing(
        current: JamTrackRef,
        upcoming: [JamTrackRef],
        previous: JamPlaybackSnapshot?,
        localID: String
    ) -> (current: JamTrackRef, upcoming: [JamTrackRef]) {
        func claim(_ track: JamTrackRef) -> JamTrackRef {
            var copy = track
            if let previous, let match = ([previous.current].compactMap { $0 } + previous.upcoming)
                .first(where: { $0.contentID == track.contentID }),
               !match.addedByID.isEmpty
            {
                copy.addedByID = match.addedByID
            } else if copy.addedByID.isEmpty {
                copy.addedByID = localID
            }
            return copy
        }
        return (claim(current), upcoming.map(claim))
    }

    private static func appendUnique(
        upcoming: [JamTrackRef],
        current: JamTrackRef?,
        tracks: [JamTrackRef],
        addedBy: String
    ) -> (upcoming: [JamTrackRef], changed: Bool) {
        var result = upcoming
        var known = Set(upcoming.map(\.contentID))
        if let current { known.insert(current.contentID) }
        var changed = false
        for var track in tracks {
            guard known.insert(track.contentID).inserted else { continue }
            if track.addedByID.isEmpty { track.addedByID = addedBy }
            result.append(track)
            changed = true
            if result.count >= maxUpcoming { break }
        }
        return (result, changed)
    }

    private static func tagAdds(_ tracks: [JamTrackRef], localID: String) -> [JamTrackRef] {
        tracks.map { track in
            var copy = track
            if copy.addedByID.isEmpty { copy.addedByID = localID }
            return copy
        }
    }

    private static func encodedBytes(_ snapshot: JamPlaybackSnapshot) -> Int {
        (try? JSONEncoder().encode(snapshot).count) ?? 0
    }
}

extension JamEvent {
    var timestamp: Date? {
        switch self {
        case .join(_, _, _, let now),
             .joinedTransport(let now),
             .invalidated(_, let now),
             .participants(_, let now),
             .message(_, _, let now),
             .localPublish(_, _, _, _, let now),
             .setGuestControl(_, let now),
             .reaction(_, let now),
             .localUnplayable(_, _, let now),
             .electionFired(let now),
             .heartbeatFired(_, _, let now),
             .leave(let now),
             .foreground(let now),
             .rename(_, let now),
             .armRejoin(_, let now),
             .rejoinTimedOut(let now),
             .prune(let now):
            return now
        case .waiting, .dismissEnded:
            return nil
        }
    }
}
