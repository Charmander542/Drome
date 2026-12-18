#if os(iOS) || os(macOS)
import AVFAudio
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Pick a song and how to sing it.
struct KaraokeSetupSheet: View {
    let tint: Color
    var onStart: (KaraokeLaunch) -> Void

    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ArcadeStore.shared
    @AppStorage("karaoke.difficulty") private var difficultyRaw = KaraokeDifficulty.normal.rawValue
    @AppStorage("karaoke.guide") private var guide = 0.25
    @AppStorage("karaoke.bluetoothMic") private var bluetoothMic = false
    @AppStorage("arcade.partyNames") private var storedNames = ""

    @State private var song: Song?
    @State private var keyShift = 0
    @State private var party = false
    @State private var names: [String] = []
    @State private var ready: [Song] = []
    @State private var readyIDs: Set<String> = []
    /// Ready songs whose melody is traced too (the rest need a minute).
    @State private var melodyIDs: Set<String> = []
    @State private var loadingReady = true
    @State private var query = ""
    @State private var results: [Song] = []
    @State private var searching = false
    @State private var micDenied = false

    private var difficulty: KaraokeDifficulty {
        KaraokeDifficulty(rawValue: difficultyRaw) ?? .normal
    }

    var body: some View {
        sheetContent.macSheetSize(width: 560, height: 680)
    }

    @ViewBuilder
    private var sheetContent: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DromeTheme.Space.xl) {
                    header
                    if session.wishlist == nil {
                        noCompanion
                    } else if let song {
                        selected(song)
                        if micDenied { micWarning }
                        options
                        ArcadeButton(title: party ? "Start the party" : "Sing", symbol: "music.mic", tint: tint) {
                            start(song)
                        }
                        .padding(.top, 4)
                    } else {
                        picker
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.bottom, DromeTheme.Space.xxl)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(DromeTheme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(.white)
                }
            }
        }
        .tint(tint)
        .environment(\.dromeAccent, tint)
        .presentationDragIndicator(.visible)
        .presentationBackground(DromeTheme.background)
        .preferredColorScheme(.dark)
        .task { await loadReady() }
        .task(id: query) { await search() }
        .onAppear {
            micDenied = AVAudioApplication.shared.recordPermission == .denied
            if names.isEmpty {
                let saved = storedNames.split(separator: "\n").map(String.init)
                names = saved.count >= 2 ? Array(saved.prefix(PartyColors.all.count)) : ["", ""]
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("KARAOKE")
                .font(ArcadeStyle.display(32))
                .foregroundStyle(.white)
            Text("Sing over the track with the vocals taken out. Boop scores your pitch, timing and steady notes, and how much you sound like the artist: their vibrato, their slides, their loud and soft.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var noCompanion: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Needs your companion server", systemImage: "server.rack")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Your Boop companion takes the vocals out of a song and maps its melody. Add it in Settings → Connections, then come back to sing.")
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DromeTheme.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(DromeTheme.elevated))
    }

    private var micWarning: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "mic.slash.fill")
                .foregroundStyle(ArcadeStyle.wrong)
            VStack(alignment: .leading, spacing: 6) {
                Text("The microphone is off for Boop")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                Text("Karaoke needs it to hear you. Your singing is scored on this iPhone, never recorded or sent.")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .font(.caption.weight(.bold))
            }
        }
        .padding(DromeTheme.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(DromeTheme.elevated))
    }

    // MARK: Picking a song

    private var picker: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.xl) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(DromeTheme.muted)
                TextField("Search your library", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .foregroundStyle(.white)
                if searching {
                    ProgressView().controlSize(.small)
                } else if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(DromeTheme.muted)
                    }
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 46)
            .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous).fill(DromeTheme.elevated))

            if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                songList(title: "Songs", songs: results,
                         empty: searching ? nil : "Nothing in your library matches.")
            } else if loadingReady {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .padding(.top, 20)
            } else if ready.isEmpty {
                Text("Search for any song in your library. The first time you sing one, the companion takes a minute or two to get it ready.")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                songList(title: "Ready to sing · \(ready.count)", songs: ready, empty: nil)
            }
        }
    }

    private func songList(title: String, songs: [Song], empty: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(DromeTheme.sectionFont)
                .foregroundStyle(.white)
            if songs.isEmpty, let empty {
                Text(empty)
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(songs) { song in
                        Button {
                            ArcadeStyle.tap()
                            self.song = song
                            keyShift = 0
                        } label: {
                            row(song)
                        }
                        .buttonStyle(.plain)
                        if song.id != songs.last?.id {
                            Divider().overlay(DromeTheme.divider).padding(.leading, 74)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(DromeTheme.elevated))
            }
        }
    }

    private func row(_ song: Song) -> some View {
        HStack(spacing: 12) {
            RemoteImage(url: session.artworkURL(for: song, size: 120))
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(DromeTheme.rowTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(song.artist ?? "")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let best = store.karaokeBests[song.id] {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(best.total, format: .number.precision(.fractionLength(1)))
                        .font(ArcadeStyle.numerals(18))
                        .foregroundStyle(.white)
                    Text("BEST")
                        .font(ArcadeStyle.label(9))
                        .foregroundStyle(DromeTheme.muted)
                }
            } else if isReady(song) {
                if melodyIDs.contains(song.id) || KaraokeLoader.isCached(song.id) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(tint)
                        .accessibilityLabel("Ready")
                } else {
                    // Track made for sing-along; the melody takes under a minute.
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(tint.opacity(0.7))
                        .accessibilityLabel("Ready, needs a moment to trace the melody")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func isReady(_ song: Song) -> Bool {
        readyIDs.contains(song.id) || KaraokeLoader.isCached(song.id)
    }

    // MARK: Options

    private func selected(_ song: Song) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                RemoteImage(url: session.artworkURL(for: song, size: 240))
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(song.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text(song.artist ?? "")
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("Change") {
                    self.song = nil
                }
                .font(.subheadline.weight(.semibold))
            }
            if !isReady(song) {
                Label("First time for this one: the companion needs a minute or two to take the vocals out.",
                      systemImage: "hourglass")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DromeTheme.Space.lg)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(DromeTheme.elevated))
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.xl) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Difficulty")
                Picker("Difficulty", selection: $difficultyRaw) {
                    ForEach(KaraokeDifficulty.allCases) { level in
                        Text(level.title).tag(level.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                Text(difficulty.blurb)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Key")
                HStack(spacing: 16) {
                    stepButton("minus", label: "Lower the key") { keyShift = max(-6, keyShift - 1) }
                        .disabled(keyShift <= -6)
                    Text(keyLabel)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .contentTransition(.numericText(value: Double(keyShift)))
                        .animation(.snappy, value: keyShift)
                    stepButton("plus", label: "Raise the key") { keyShift = min(6, keyShift + 1) }
                        .disabled(keyShift >= 6)
                }
                .padding(.horizontal, 8)
                .frame(height: 52)
                .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous).fill(DromeTheme.elevated))
                Text("Too high or too low? Move the song to your range. The notes move with it.")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Guide vocal")
                HStack(spacing: 12) {
                    Image(systemName: "speaker.fill").foregroundStyle(DromeTheme.muted)
                    Slider(value: $guide, in: 0...1)
                        .accessibilityLabel("Guide vocal")
                    Image(systemName: "speaker.wave.3.fill").foregroundStyle(DromeTheme.muted)
                }
                Text(guide < 0.02 ? "Off: just you and the band." : "The artist's voice, quietly, under yours. You can change it while you sing.")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
            }

            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Who's singing")
                Picker("Who's singing", selection: $party) {
                    Text("Just me").tag(false)
                    Text("Pass the mic").tag(true)
                }
                .pickerStyle(.segmented)
                if party {
                    Text("Take turns about every 20 seconds, at a breath. Everyone's scored on their own lines.")
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                    partyNames
                }
            }

            if #available(iOS 26.0, *) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: $bluetoothMic) {
                        Text("Sing into AirPods")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    Text("With AirPods on, use their studio mic instead of the phone's. The phone held near your mouth is usually more accurate.")
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var keyLabel: String {
        switch keyShift {
        case 0: return "Original key"
        case let shift: return "\(shift > 0 ? "+" : "−")\(abs(shift)) semitone\(abs(shift) == 1 ? "" : "s")"
        }
    }

    private func stepButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button {
            ArcadeStyle.tap()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Circle().fill(.white.opacity(0.1)))
        }
        .accessibilityLabel(label)
    }

    private var partyNames: some View {
        VStack(spacing: 10) {
            ForEach(names.indices, id: \.self) { index in
                HStack(spacing: 12) {
                    Circle()
                        .fill(PartyColors.color(index))
                        .frame(width: 14, height: 14)
                    TextField("Singer \(index + 1)", text: Binding(
                        get: { names.indices.contains(index) ? names[index] : "" },
                        set: { if names.indices.contains(index) { names[index] = String($0.prefix(14)) } }))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .submitLabel(.done)
                    if names.count > 2 {
                        Button {
                            names.remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(DromeTheme.muted)
                        }
                        .accessibilityLabel("Remove singer \(index + 1)")
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 50)
                .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous).fill(DromeTheme.elevated))
            }
            if names.count < PartyColors.all.count {
                Button {
                    names.append("")
                } label: {
                    Label("Add singer", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(tint)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(DromeTheme.sectionFont)
            .foregroundStyle(.white)
    }

    // MARK: Actions

    private func start(_ song: Song) {
        var players: [String] = []
        if party {
            players = names.enumerated().map { index, name in
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "Singer \(index + 1)" : trimmed
            }
            storedNames = players.joined(separator: "\n")
        }
        onStart(KaraokeLaunch(song: song, difficulty: difficulty, keyShift: keyShift,
                              guideLevel: Float(guide), bluetoothMic: bluetoothMic,
                              players: players, challenge: nil))
    }

    /// Every song the companion already has a karaoke track for, newest
    /// first. Looked up in the library index on the phone (fast), asking
    /// the server only for songs the index doesn't have yet.
    private func loadReady() async {
        guard let client = session.wishlist, ready.isEmpty else {
            loadingReady = false
            return
        }
        let entries = await KaraokeLoader.readySongs(client: client)
        readyIDs = Set(entries.map(\.id))
        melodyIDs = Set(entries.filter { $0.melody == true }.map(\.id))
        let ids = entries.map(\.id)
        let index = session.library
        let serverKey = session.account.serverKey
        let local: [String: Song] = await Task.detached(priority: .userInitiated) {
            var found: [String: Song] = [:]
            for id in ids {
                if let song = try? index.song(serverKey: serverKey, id: id) { found[id] = song }
            }
            return found
        }.value
        let missing = ids.filter { local[$0] == nil }
        let library = session.client
        let fetched = await withTaskGroup(of: (String, Song?).self) { group in
            // A few at a time, so a big list doesn't flood the server.
            var pending = missing[...]
            for _ in 0..<min(6, pending.count) {
                let id = pending.removeFirst()
                group.addTask { (id, try? await library.song(id: id)) }
            }
            var found: [String: Song] = [:]
            for await (id, song) in group {
                if let song { found[id] = song }
                if let next = pending.popFirst() {
                    group.addTask { (next, try? await library.song(id: next)) }
                }
            }
            return found
        }
        ready = ids.compactMap { local[$0] ?? fetched[$0] }
        loadingReady = false
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            results = []
            searching = false
            return
        }
        searching = true
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard !Task.isCancelled else { return }
        let found = (try? await session.client.search(text, artistCount: 0, albumCount: 0, songCount: 25))?.songs ?? []
        guard !Task.isCancelled else { return }
        results = found.filter { !$0.isPreview }
        searching = false
    }
}
#endif
