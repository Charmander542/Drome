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
    /// This phone is still buffering and has not made the shared start.
    var isCatchingUp: Bool = false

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
        /// Buffered enough for the current gate. Carries revision + content id.
        case ready
        /// Host clock instant everyone who is ready should start.
        case start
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
    /// Gate revision for `.ready` / `.start`.
    var gateRevision: UInt64? = nil
    /// Host-clock instant for `.start`.
    var startAt: Date? = nil
    /// One-way delay the host measured while collecting ready messages.
    var latency: TimeInterval? = nil
    /// Phones the host started without. They catch up with one seek.
    var catchingUp: [String]? = nil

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

/// One coordinated start. Ready messages name a revision and a track.
/// The host picks a future instant; a phone that misses it catches up once.
struct JamStartGate: Equatable {
    var revision: UInt64
    var contentID: String
    var position: TimeInterval
    var openedAt: Date
    var readyIDs: [String]
    /// Largest plausible one-way sample from ready messages, in seconds.
    var measuredLatency: TimeInterval
    /// Host clock. Nil until the host starts the group or the wait times out.
    var startAt: Date?
    var catchingUpIDs: [String]
    /// The late phone already seeked once for this gate.
    var didLateSeek: Bool
}

/// Per-device jam stream. Not part of the shared snapshot — each phone
/// transcodes only its own copy.
enum JamStreamQuality: String, CaseIterable, Identifiable, Codable {
    case auto
    case high
    case medium
    case low

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        }
    }

    var detail: String {
        switch self {
        case .auto: return "Lower on a slow or cellular link"
        case .high: return "Original"
        case .medium: return "About 192 kbps"
        case .low: return "About 96 kbps"
        }
    }

    var accessibilityID: String { "drome.shareplay.quality.\(rawValue)" }
}

/// What this phone should ask Navidrome for while a jam is up.
enum JamBitrateDecision: Equatable {
    /// Keep the phone's normal streaming prefs.
    case inherit
    /// Original file, no maxBitRate.
    case original
    case kilobits(Int)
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
    /// Open while a track change, play, seek, or join is waiting for buffers.
    var gate: JamStartGate?
    /// Heartbeat seeks are ignored until this instant so a slow phone doesn't stutter.
    var driftBackoffUntil: Date?
    var driftBackoffStep: TimeInterval = 0
    /// Next shared song we already asked the player to prefetch.
    var prefetchedContentID: String?

    var localIsCatchingUp: Bool {
        guard let gate, !localID.isEmpty else { return false }
        return gate.catchingUpIDs.contains(localID)
    }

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
                isHost: snapshot?.hostID == id,
                isCatchingUp: gate?.catchingUpIDs.contains(id) ?? false)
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
    case sendReady(revision: UInt64, contentID: String)
    case sendStart(at: Date, revision: UInt64, contentID: String, latency: TimeInterval)
    case armGateTimeout(TimeInterval)
    case cancelGateTimeout
    /// Pause the output without telling the jam we paused.
    case holdPlayback
    /// Play at a local instant. `position` is where the shared song should be.
    case releasePlayback(at: Date, position: TimeInterval)
    /// One seek for a phone that missed the start. Never emitted twice for a gate.
    case catchUpOnce(TimeInterval)
    case prefetch(JamTrackRef)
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
    /// This phone has about 2.5 seconds buffered for the open gate.
    case localReady(revision: UInt64, contentID: String, now: Date)
    case gateTimedOut(now: Date)
    /// Playhead tick. The reducer decides whether to prefetch the next song.
    case considerPrefetch(position: TimeInterval, duration: TimeInterval, allowed: Bool, now: Date)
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
    /// How much audio must be buffered before a phone reports ready.
    static let gateBufferSeconds: TimeInterval = 2.5
    /// Start without anyone who still hasn't buffered.
    static let gateTimeout: TimeInterval = 7
    /// Shared start sits this far ahead, then adds the measured one-way delay.
    static let gateBaseLead: TimeInterval = 0.4
    static let gateLatencyCap: TimeInterval = 1.2
    /// Prefetch once this many seconds remain, or once the song is half over.
    static let prefetchRemaining: TimeInterval = 25
    static let prefetchHalf: Double = 0.5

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
            effects.append(.cancelGateTimeout)
            state.gate = nil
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
            // The phone that was collecting ready messages is gone. Drop the
            // handshake so the new host can run it. A start already in flight stays.
            if oldHost != state.snapshot?.hostID, var gate = state.gate, gate.startAt == nil {
                gate.readyIDs = []
                gate.measuredLatency = 0
                gate.catchingUpIDs = []
                gate.didLateSeek = false
                if let snap = state.snapshot {
                    gate.revision = snap.revision
                    gate.position = snap.position
                    if let contentID = snap.current?.contentID {
                        gate.contentID = contentID
                    }
                }
                state.gate = gate
                effects.append(.armGateTimeout(gateTimeout))
                effects.append(.holdPlayback)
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
            effects.append(.cancelGateTimeout)
            effects.append(.clearBookmark)
            state.gate = nil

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

        case .localReady(let revision, let contentID, let now):
            noteLocalReady(revision: revision, contentID: contentID, now: now, state: &state, effects: &effects)

        case .gateTimedOut(let now):
            guard var gate = state.gate, gate.startAt == nil else { break }
            if state.isHost {
                fireGateStart(now: now, force: true, state: &state, effects: &effects)
            } else {
                if !gate.catchingUpIDs.contains(state.localID) {
                    gate.catchingUpIDs.append(state.localID)
                }
                gate.startAt = now
                state.gate = gate
                state.notice = nil
            }

        case .considerPrefetch(let position, let duration, let allowed, _):
            guard allowed, state.isLive, let next = state.snapshot?.upcoming.first else { break }
            guard shouldPrefetch(position: position, duration: duration) else { break }
            guard state.prefetchedContentID != next.contentID else { break }
            state.prefetchedContentID = next.contentID
            effects.append(.prefetch(next))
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

    /// 400ms plus the measured one-way delay, capped so a wild sample can't hold the group.
    static func leadSeconds(measuredLatency: TimeInterval) -> TimeInterval {
        gateBaseLead + min(max(0, measuredLatency), gateLatencyCap)
    }

    /// Map a host-clock start onto this phone. `oneWay` is the delay inside
    /// `receivedAt - hostSentAt`; the rest is clock skew.
    static func localStartInstant(
        hostStart: Date,
        hostSentAt: Date,
        receivedAt: Date,
        oneWay: TimeInterval
    ) -> Date {
        let observed = receivedAt.timeIntervalSince(hostSentAt)
        let delay = min(max(0, oneWay), max(0, observed))
        let skew = observed - delay
        return hostStart.addingTimeInterval(skew)
    }

    static func shouldPrefetch(position: TimeInterval, duration: TimeInterval) -> Bool {
        guard duration > 8, position >= 0, position < duration else { return false }
        let remaining = duration - position
        if remaining <= prefetchRemaining { return true }
        return position >= duration * prefetchHalf
    }

    /// Cellular with Wi-Fi-only downloads, or a Low Data / constrained path, skips prefetch.
    static func allowJamPrefetch(cellularOnly: Bool, lowData: Bool, wifiOnlyDownloads: Bool) -> Bool {
        if lowData { return false }
        if cellularOnly && wifiOnlyDownloads { return false }
        return true
    }

    static func nextDriftBackoff(_ previous: TimeInterval) -> TimeInterval {
        if previous < 3 { return 3 }
        return min(previous * 2, 12)
    }

    /// Auto: 96 kbps when latency or throughput is poor, 192 on a middling
    /// link or cellular, original otherwise. Nil throughput means "unknown".
    static func autoBitRate(
        latency: TimeInterval?,
        throughputBytesPerSecond: Double?,
        cellularOnly: Bool
    ) -> Int? {
        let latency = latency ?? 0
        let throughput = throughputBytesPerSecond ?? .greatestFiniteMagnitude
        if latency >= 0.6 || throughput < 20_000 { return 96 }
        if latency >= 0.25 || throughput < 48_000 || cellularOnly { return 192 }
        return nil
    }

    static func streamDecision(
        quality: JamStreamQuality,
        latency: TimeInterval?,
        throughputBytesPerSecond: Double?,
        cellularOnly: Bool
    ) -> JamBitrateDecision {
        switch quality {
        case .high:
            return .original
        case .medium:
            return .kilobits(192)
        case .low:
            return .kilobits(96)
        case .auto:
            if let rate = autoBitRate(
                latency: latency,
                throughputBytesPerSecond: throughputBytesPerSecond,
                cellularOnly: cellularOnly)
            {
                return .kilobits(rate)
            }
            return .inherit
        }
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
            let previousID = snap.current?.contentID
            let previousPosition = snap.position
            let wasPlaying = snap.isPlaying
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
            effects.append(.persistBookmark)
            if !snap.isPlaying {
                clearGate(state: &state, effects: &effects)
            } else {
                let songChanged = previousID != snap.current?.contentID
                let resumed = !wasPlaying && snap.isPlaying
                let jumped = !songChanged && abs(previousPosition - snap.position) > 2
                if songChanged || resumed || jumped {
                    openGateIfNeeded(playback: snap, restart: true, now: now, state: &state, effects: &effects)
                }
            }
            effects.append(.applyPlayback(snap, seek: true))
            effects.append(.scheduleHeartbeat)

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

        case .ready:
            noteRemoteReady(envelope, now: now, state: &state, effects: &effects)

        case .start:
            noteStart(envelope, now: now, state: &state, effects: &effects)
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
        let previousSnap = state.snapshot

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
                   !driftSuppressed(state, now: now),
                   let target = correctedPosition(
                    local: localPosition,
                    position: playback.position,
                    isPlaying: playback.isPlaying,
                    positionAt: playback.positionAt,
                    now: now)
                {
                    effects.append(.seek(target))
                    noteDriftSeek(now: now, state: &state)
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
        let songChanged = previousSnap?.current?.contentID != playback.current?.contentID
        let resumed = previousSnap?.isPlaying != true && playback.isPlaying
        let hostChanged = previousSnap?.hostID != playback.hostID
        let jumped = !songChanged
            && previousSnap?.current?.contentID == playback.current?.contentID
            && abs((previousSnap?.position ?? 0) - playback.position) > 2
        openGateIfNeeded(
            playback: playback,
            restart: previousSnap == nil || songChanged || resumed || jumped || hostChanged,
            now: now,
            state: &state,
            effects: &effects)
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
            if isPlaying {
                openGateIfNeeded(playback: snap, restart: true, now: now, state: &state, effects: &effects)
            }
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
            let songChanged = snap.current?.contentID != attributed.current.contentID
            let queueChanged = songChanged
                || snap.upcoming.map(\.contentID) != attributed.upcoming.map(\.contentID)
            let playChanged = snap.isPlaying != isPlaying
            let expected = expectedPosition(
                position: snap.position,
                isPlaying: snap.isPlaying,
                positionAt: snap.positionAt,
                now: now)
            let seeked = !songChanged && abs(expected - position) > 2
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
            if !isPlaying {
                clearGate(state: &state, effects: &effects)
            } else if songChanged || seeked || (playChanged && isPlaying) {
                // An upcoming-only edit keeps the song that's already playing.
                openGateIfNeeded(playback: snap, restart: true, now: now, state: &state, effects: &effects)
            }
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
            effects.append(.persistBookmark)
            if snap.isPlaying, snap.current != nil {
                openGateIfNeeded(playback: snap, restart: true, now: now, state: &state, effects: &effects)
                effects.append(.applyPlayback(snap, seek: false))
            } else {
                clearGate(state: &state, effects: &effects)
            }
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

    private static func openGateIfNeeded(
        playback: JamPlaybackSnapshot,
        restart: Bool,
        now: Date,
        state: inout JamSessionState,
        effects: inout [JamEffect]
    ) {
        // Queue edits that keep the current song must not pause the group.
        guard restart else { return }
        guard playback.isPlaying, let contentID = playback.current?.contentID else {
            clearGate(state: &state, effects: &effects)
            return
        }
        if let gate = state.gate,
           gate.contentID == contentID,
           gate.revision == playback.revision,
           gate.startAt == nil {
            return
        }
        state.gate = JamStartGate(
            revision: playback.revision,
            contentID: contentID,
            position: max(0, playback.position),
            openedAt: now,
            readyIDs: [],
            measuredLatency: 0,
            startAt: nil,
            catchingUpIDs: [],
            didLateSeek: false)
        state.driftBackoffUntil = nil
        state.driftBackoffStep = 0
        state.prefetchedContentID = nil
        effects.append(.holdPlayback)
        effects.append(.armGateTimeout(gateTimeout))
    }

    private static func clearGate(state: inout JamSessionState, effects: inout [JamEffect]) {
        guard state.gate != nil else { return }
        state.gate = nil
        effects.append(.cancelGateTimeout)
    }

    private static func noteLocalReady(
        revision: UInt64,
        contentID: String,
        now: Date,
        state: inout JamSessionState,
        effects: inout [JamEffect]
    ) {
        guard var gate = state.gate, gate.revision == revision, gate.contentID == contentID else { return }
        if let start = gate.startAt {
            let late = gate.catchingUpIDs.contains(state.localID) || !gate.readyIDs.contains(state.localID)
            guard late, !gate.didLateSeek else { return }
            gate.didLateSeek = true
            if !gate.catchingUpIDs.contains(state.localID) {
                gate.catchingUpIDs.append(state.localID)
            }
            state.gate = gate
            let target = expectedPosition(
                position: gate.position,
                isPlaying: true,
                positionAt: start,
                now: now)
            effects.append(.catchUpOnce(target))
            state.driftBackoffStep = 8
            state.driftBackoffUntil = now.addingTimeInterval(8)
            return
        }
        guard !state.localID.isEmpty, !gate.readyIDs.contains(state.localID) else { return }
        gate.readyIDs.append(state.localID)
        state.gate = gate
        effects.append(.sendReady(revision: revision, contentID: contentID))
        if state.isHost { fireGateStart(now: now, force: false, state: &state, effects: &effects) }
    }

    private static func noteRemoteReady(
        _ envelope: JamEnvelope,
        now: Date,
        state: inout JamSessionState,
        effects: inout [JamEffect]
    ) {
        guard state.isHost, var gate = state.gate, gate.startAt == nil else { return }
        guard envelope.gateRevision == gate.revision, envelope.contentID == gate.contentID else { return }
        guard !envelope.senderID.isEmpty else { return }
        let sample = now.timeIntervalSince(envelope.sentAt)
        if sample >= 0, sample <= 5 {
            gate.measuredLatency = max(gate.measuredLatency, sample)
        }
        if !gate.readyIDs.contains(envelope.senderID) {
            gate.readyIDs.append(envelope.senderID)
        }
        state.gate = gate
        fireGateStart(now: now, force: false, state: &state, effects: &effects)
    }

    private static func noteStart(
        _ envelope: JamEnvelope,
        now: Date,
        state: inout JamSessionState,
        effects: inout [JamEffect]
    ) {
        guard var gate = state.gate, gate.startAt == nil else { return }
        guard envelope.gateRevision == gate.revision, envelope.contentID == gate.contentID else { return }
        guard let hostStart = envelope.startAt else { return }
        gate.startAt = hostStart
        if let latency = envelope.latency {
            gate.measuredLatency = max(0, latency)
        }
        for id in envelope.catchingUp ?? [] where !gate.catchingUpIDs.contains(id) {
            gate.catchingUpIDs.append(id)
        }
        let ready = gate.readyIDs.contains(state.localID)
        if ready {
            gate.catchingUpIDs.removeAll { $0 == state.localID }
        } else if !state.localID.isEmpty, !gate.catchingUpIDs.contains(state.localID) {
            gate.catchingUpIDs.append(state.localID)
        }
        state.gate = gate
        effects.append(.cancelGateTimeout)
        guard ready else { return }
        let instant = localStartInstant(
            hostStart: hostStart,
            hostSentAt: envelope.sentAt,
            receivedAt: now,
            oneWay: gate.measuredLatency)
        effects.append(.releasePlayback(at: instant, position: gate.position))
    }

    /// Host only. Without `force`, waits until every participant is ready.
    /// `force` is the timeout: anyone still buffering is marked catching up.
    private static func fireGateStart(
        now: Date,
        force: Bool,
        state: inout JamSessionState,
        effects: inout [JamEffect]
    ) {
        guard state.isHost, var gate = state.gate, gate.startAt == nil else { return }
        let waitingOn = state.participantIDs.filter { !gate.readyIDs.contains($0) }
        if !force, !waitingOn.isEmpty { return }
        for id in waitingOn where !gate.catchingUpIDs.contains(id) {
            gate.catchingUpIDs.append(id)
        }
        let lead = leadSeconds(measuredLatency: gate.measuredLatency)
        let start = now.addingTimeInterval(lead)
        gate.startAt = start
        state.gate = gate
        effects.append(.cancelGateTimeout)
        effects.append(.sendStart(
            at: start,
            revision: gate.revision,
            contentID: gate.contentID,
            latency: gate.measuredLatency))
        if gate.readyIDs.contains(state.localID) {
            effects.append(.releasePlayback(at: start, position: gate.position))
        }
    }

    private static func driftSuppressed(_ state: JamSessionState, now: Date) -> Bool {
        if let gate = state.gate, gate.startAt == nil { return true }
        if let until = state.driftBackoffUntil, now < until { return true }
        if let gate = state.gate, gate.catchingUpIDs.contains(state.localID), !gate.didLateSeek {
            return true
        }
        return false
    }

    private static func noteDriftSeek(now: Date, state: inout JamSessionState) {
        let step = nextDriftBackoff(state.driftBackoffStep)
        state.driftBackoffStep = step
        state.driftBackoffUntil = now.addingTimeInterval(step)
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
             .prune(let now),
             .localReady(_, _, let now),
             .gateTimedOut(let now),
             .considerPrefetch(_, _, _, let now):
            return now
        case .waiting, .dismissEnded:
            return nil
        }
    }
}
