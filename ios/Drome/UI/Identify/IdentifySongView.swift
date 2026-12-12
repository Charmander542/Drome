#if os(iOS)
import SwiftUI
import UIKit

/// "Identify Song": listen with Shazam, then play the song from the library
/// or add it to the wishlist. Opened from Search, Control Center, Siri /
/// Shortcuts and `drome://identify`.
struct IdentifySongView: View {
    /// Close the sheet and push the song's album on the current tab.
    var onOpenAlbum: (Song) -> Void

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine
    @ObservedObject private var center = IdentifyCenter.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    private enum Phase: Equatable {
        case idle
        case listening
        case resolving
        case noMatch
        case micDenied
        case error(String)
        case found(IdentifiedSong)
    }

    @State private var phase: Phase = .idle
    @State private var lookup: IdentifyLookup?
    @State private var history: [IdentifiedSong] = IdentifiedSongHistory.load()
    @State private var recognizer = SongRecognizer()
    @State private var listenTask: Task<Void, Never>?
    @State private var lookupTask: Task<Void, Never>?
    @State private var handledRequest = 0
    @State private var resumeAfterListening = false
    @State private var actionBusy = false
    @State private var actionMessage: String?
    @State private var queuedNext = false

    private var accent: Color { DromeTheme.accent }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DromeTheme.Space.xl) {
                    hero
                        .frame(maxWidth: .infinity)
                        .padding(.top, DromeTheme.Space.lg)
                    if !history.isEmpty, phase != .listening {
                        recentSection
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.bottom, DromeTheme.Space.xxl)
            }
            .scrollIndicators(.hidden)
            .background(DromeTheme.background.ignoresSafeArea())
            .navigationTitle("Identify Song")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDragIndicator(.visible)
        .onAppear { startIfRequested() }
        .onChange(of: center.listenRequest) { _, _ in startIfRequested() }
        .onDisappear { stopListening(resetPhase: false) }
    }

    // MARK: - Hero

    @ViewBuilder
    private var hero: some View {
        switch phase {
        case .idle:
            VStack(spacing: DromeTheme.Space.lg) {
                listenButton(animating: false)
                Text("Tap to identify the song playing around you")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .multilineTextAlignment(.center)
                pasteRow
            }
        case .listening:
            VStack(spacing: DromeTheme.Space.lg) {
                listenButton(animating: true)
                Text("Listening…")
                    .font(.title3.weight(.semibold))
                Text("Hold your phone near the music.")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                Button("Cancel") { stopListening(resetPhase: true) }
                    .buttonStyle(IdentifySecondaryButtonStyle())
                    .padding(.top, DromeTheme.Space.sm)
            }
        case .resolving:
            VStack(spacing: DromeTheme.Space.md) {
                ProgressView().tint(accent)
                Text("Looking up that link…")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
            }
            .frame(minHeight: 220)
        case .noMatch:
            messageCard(
                symbol: "questionmark",
                title: "Couldn’t identify that",
                detail: "Try again a little closer to the speaker.",
                action: ("Try Again", { startListening() }))
        case .micDenied:
            messageCard(
                symbol: "mic.slash.fill",
                title: "Microphone access is off",
                detail: "Allow Drome to use the microphone in Settings to identify songs.",
                action: ("Open Settings", {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }))
        case .error(let message):
            messageCard(
                symbol: "exclamationmark.triangle.fill",
                title: "Something went wrong",
                detail: message,
                action: ("Try Again", { startListening() }))
        case .found(let song):
            resultCard(song)
        }
    }

    private func listenButton(animating: Bool) -> some View {
        Button {
            animating ? stopListening(resetPhase: true) : startListening()
        } label: {
            ZStack {
                if animating {
                    // Clock-driven rings: a repeatForever animation inside a
                    // sheet also replays the sheet's slide-in offset.
                    TimelineView(.animation) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        ZStack {
                            ForEach(0..<2, id: \.self) { ring in
                                let phase = (t / 1.8 + Double(ring) * 0.5).truncatingRemainder(dividingBy: 1)
                                Circle()
                                    .stroke(accent.opacity(0.5), lineWidth: 2)
                                    .scaleEffect(1 + phase * 0.6)
                                    .opacity(1 - phase)
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }
                Circle()
                    .fill(accent.gradient)
                    .shadow(color: accent.opacity(0.45), radius: animating ? 24 : 14)
                Image(systemName: "waveform")
                    .font(.system(size: 64, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.85))
                    .symbolEffect(.variableColor.iterative, isActive: animating)
            }
            .frame(width: 168, height: 168)
            .padding(30)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(animating ? "Stop listening" : "Identify song")
    }

    private var pasteRow: some View {
        VStack(spacing: DromeTheme.Space.sm) {
            PasteButton(payloadType: String.self) { strings in
                let text = strings.first ?? ""
                Task { @MainActor in await resolvePasted(text) }
            }
            .labelStyle(.titleAndIcon)
            .buttonBorderShape(.capsule)
            .tint(DromeTheme.elevated2)
            Text("Found it in the Shazam app? Share → Copy, then paste it here.")
                .font(.caption)
                .foregroundStyle(DromeTheme.muted)
                .multilineTextAlignment(.center)
        }
        .padding(.top, DromeTheme.Space.sm)
    }

    private func messageCard(
        symbol: String, title: String, detail: String, action: (String, () -> Void)
    ) -> some View {
        VStack(spacing: DromeTheme.Space.md) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(DromeTheme.muted)
                .frame(width: 96, height: 96)
                .background(DromeTheme.elevated, in: Circle())
            Text(title)
                .font(.title3.weight(.semibold))
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
                .multilineTextAlignment(.center)
            Button(action.0, action: action.1)
                .buttonStyle(IdentifyPrimaryButtonStyle(accent: accent))
                .padding(.top, DromeTheme.Space.sm)
            pasteRow
        }
        .frame(minHeight: 260)
    }

    // MARK: - Result

    private func resultCard(_ song: IdentifiedSong) -> some View {
        VStack(spacing: DromeTheme.Space.lg) {
            RemoteImage(url: artworkURL(for: song))
                .frame(width: 220, height: 220)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 16, y: 8)

            VStack(spacing: 4) {
                Text(song.title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                if !song.artist.isEmpty {
                    Text(song.artist)
                        .font(.headline)
                        .foregroundStyle(DromeTheme.muted)
                        .multilineTextAlignment(.center)
                }
            }

            lookupSection(song)

            if let actionMessage {
                Text(actionMessage)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(DromeTheme.muted)
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
            }

            HStack(spacing: DromeTheme.Space.lg) {
                Button {
                    startListening()
                } label: {
                    Label("Identify Another", systemImage: "waveform")
                }
                if let web = song.webURL {
                    Button {
                        openURL(web)
                    } label: {
                        Label("Open in Shazam", systemImage: "arrow.up.right")
                    }
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(accent)
            .padding(.top, DromeTheme.Space.sm)
        }
    }

    @ViewBuilder
    private func lookupSection(_ song: IdentifiedSong) -> some View {
        switch lookup {
        case nil:
            HStack(spacing: 8) {
                ProgressView().tint(accent)
                Text("Looking in your library…")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
            }
            .frame(minHeight: 52)
        case .inLibrary(let local):
            VStack(spacing: DromeTheme.Space.md) {
                statusPill("In your library", symbol: "checkmark.circle.fill", tint: accent)
                Button {
                    player.play([local], startAt: 0, context: PlaybackContext(label: "Identified", kind: .search))
                    dismiss()
                } label: {
                    Label("Play", systemImage: "play.fill")
                }
                .buttonStyle(IdentifyPrimaryButtonStyle(accent: accent))
                HStack(spacing: DromeTheme.Space.md) {
                    Button {
                        player.playNext(local)
                        withAnimation { queuedNext = true }
                    } label: {
                        Label(queuedNext ? "Up Next" : "Play Next",
                              systemImage: queuedNext ? "checkmark" : "text.line.first.and.arrowtriangle.forward")
                    }
                    .buttonStyle(IdentifySecondaryButtonStyle())
                    .disabled(queuedNext)
                    if local.albumId?.isEmpty == false {
                        Button {
                            dismiss()
                            onOpenAlbum(local)
                        } label: {
                            Label("Go to Album", systemImage: "square.stack")
                        }
                        .buttonStyle(IdentifySecondaryButtonStyle())
                    }
                }
            }
        case .missing(let hit):
            VStack(spacing: DromeTheme.Space.md) {
                statusPill("Not in your library", symbol: "circle.dashed", tint: DromeTheme.muted)
                if let wishlist = session.wishlist {
                    if let hit {
                        Button {
                            runAction { try await SongIdentifyService.wishlistTrack(hit, wishlist: wishlist) }
                        } label: {
                            Label("Add to Wishlist", systemImage: "text.badge.plus")
                        }
                        .buttonStyle(IdentifyPrimaryButtonStyle(accent: accent))
                        .disabled(actionBusy)
                        if !hit.album.trimmingCharacters(in: .whitespaces).isEmpty {
                            Button {
                                runAction { try await SongIdentifyService.wishlistAlbum(of: hit, wishlist: wishlist) }
                            } label: {
                                Label("Add Whole Album", systemImage: "rectangle.stack.badge.plus")
                            }
                            .buttonStyle(IdentifySecondaryButtonStyle())
                            .disabled(actionBusy)
                        }
                    } else {
                        Text("Couldn’t find this song on Spotify to add it.")
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                            .multilineTextAlignment(.center)
                    }
                } else {
                    Text("Set up the wishlist companion to add songs you don’t have.")
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .multilineTextAlignment(.center)
                }
            }
        case .companionUnreachable(let reason):
            VStack(spacing: DromeTheme.Space.md) {
                statusPill("Not in your library", symbol: "circle.dashed", tint: DromeTheme.muted)
                Text("Couldn’t reach the wishlist companion to add it. \(reason)")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .multilineTextAlignment(.center)
                Button("Try Again") { runLookup(song) }
                    .buttonStyle(IdentifySecondaryButtonStyle())
            }
        case .failed(let message):
            VStack(spacing: DromeTheme.Space.md) {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .multilineTextAlignment(.center)
                Button("Try Again") { runLookup(song) }
                    .buttonStyle(IdentifySecondaryButtonStyle())
            }
        }
    }

    /// Shazam's cover, or the library copy's when a pasted link had none.
    private func artworkURL(for song: IdentifiedSong) -> URL? {
        if let url = song.artworkURL { return url }
        switch lookup {
        case .inLibrary(let local): return session.artworkURL(for: local, size: 600)
        case .missing(let hit?): return URL(string: hit.coverUrl)
        default: return nil
        }
    }

    private func statusPill(_ text: String, symbol: String, tint: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(DromeTheme.elevated, in: Capsule())
    }

    // MARK: - Recent

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.sm) {
            Text("Recently Identified")
                .font(DromeTheme.sectionFont)
            VStack(spacing: 0) {
                ForEach(history) { song in
                    Button {
                        show(song, save: false)
                    } label: {
                        recentRow(song)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            withAnimation { history = IdentifiedSongHistory.remove(song) }
                        } label: {
                            Label("Remove", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func recentRow(_ song: IdentifiedSong) -> some View {
        HStack(spacing: DromeTheme.Space.md) {
            RemoteImage(url: song.artworkURL)
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(DromeTheme.rowTitle)
                    .lineLimit(1)
                Text(song.artist)
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(song.identifiedAt, format: .relative(presentation: .named))
                .font(.caption)
                .foregroundStyle(DromeTheme.muted)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    // MARK: - Actions

    private func startIfRequested() {
        guard center.listenRequest != handledRequest else { return }
        handledRequest = center.listenRequest
        startListening()
    }

    private func startListening() {
        listenTask?.cancel()
        lookupTask?.cancel()
        lookup = nil
        actionMessage = nil
        queuedNext = false
        phase = .listening
        // Drome's own music would be what Shazam hears.
        if player.isPlaying {
            player.pause()
            resumeAfterListening = true
        }
        listenTask = Task { @MainActor in
            do {
                let result = try await recognizer.listen()
                guard !Task.isCancelled else { return }
                resumePlaybackIfNeeded()
                if let result {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    SongRecognizer.addToShazamLibrary(result.item)
                    show(result.song, save: true)
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    phase = .noMatch
                }
            } catch SongRecognizerError.microphoneDenied {
                resumePlaybackIfNeeded()
                phase = .micDenied
            } catch {
                guard !Task.isCancelled else { return }
                resumePlaybackIfNeeded()
                phase = .error(error.localizedDescription)
            }
        }
    }

    private func stopListening(resetPhase: Bool) {
        let wasListening = phase == .listening
        listenTask?.cancel()
        listenTask = nil
        recognizer.cancel()
        resumePlaybackIfNeeded()
        if resetPhase, wasListening { phase = .idle }
    }

    private func resumePlaybackIfNeeded() {
        guard resumeAfterListening else { return }
        resumeAfterListening = false
        player.resume()
    }

    private func resolvePasted(_ text: String) async {
        stopListening(resetPhase: false)
        phase = .resolving
        if let song = await SongRecognizer.song(fromShared: text) {
            show(song, save: true)
        } else {
            phase = .error("That doesn’t look like a Shazam song link. In Shazam, tap Share → Copy on the song, then paste.")
        }
    }

    private func show(_ song: IdentifiedSong, save: Bool) {
        if save { history = IdentifiedSongHistory.add(song) }
        actionMessage = nil
        queuedNext = false
        phase = .found(song)
        runLookup(song)
    }

    private func runLookup(_ song: IdentifiedSong) {
        lookupTask?.cancel()
        lookup = nil
        lookupTask = Task { @MainActor in
            let result = await SongIdentifyService.lookup(song, session: session)
            guard !Task.isCancelled, phase == .found(song) else { return }
            withAnimation(.easeOut(duration: 0.2)) { lookup = result }
            // A pasted link has no cover; keep Spotify's for the history row.
            if song.artworkURL == nil, case .missing(let hit?) = result,
               let cover = URL(string: hit.coverUrl), !hit.coverUrl.isEmpty {
                var updated = song
                updated.artworkURL = cover
                history = IdentifiedSongHistory.replace(updated)
            }
        }
    }

    private func runAction(_ work: @escaping @MainActor () async throws -> String) {
        guard !actionBusy else { return }
        actionBusy = true
        Task { @MainActor in
            defer { actionBusy = false }
            do {
                let message = try await work()
                withAnimation { actionMessage = message }
            } catch {
                withAnimation { actionMessage = CompanionNetworkError.shortReason(for: error) }
            }
        }
    }
}

private struct IdentifyPrimaryButtonStyle: ButtonStyle {
    var accent: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(.black)
            .frame(maxWidth: 280)
            .padding(.vertical, 14)
            .background(accent, in: Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

private struct IdentifySecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .background(DromeTheme.elevated2, in: Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
#endif
