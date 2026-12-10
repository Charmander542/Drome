import SwiftUI

/// Internet radio stations saved in Navidrome.
struct RadioView: View {
    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dromeAccent) private var accent
    @State private var showAdd = false
    @State private var actionError: String?
    @State private var pendingDelete: InternetRadioStation?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let station = radio.current {
                    onAirCard(station)
                        .padding(.horizontal, DromeTheme.Space.screen)
                        .padding(.top, DromeTheme.Space.lg)
                }

                if let error = radio.errorMessage ?? actionError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, DromeTheme.Space.screen)
                        .padding(.top, 8)
                }

                if radio.stations.isEmpty {
                    if radio.isLoadingStations {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 80)
                    } else {
                        emptyState
                    }
                } else {
                    let recent = radio.recentStations
                    if !recent.isEmpty {
                        recentRail(recent)
                    }
                    stationList
                }
            }
            .padding(.bottom, DromeTheme.Space.xl)
        }
        .refreshable { await radio.refreshStations() }
        .navigationTitle("Radio")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    RadioFinderView()
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Find stations")
                .accessibilityIdentifier("drome.radio.find")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAdd = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add station")
            }
        }
        .sheet(isPresented: $showAdd) {
            AddRadioStationSheet()
                .presentationDetents([.medium, .large])
        }
        .confirmationDialog(
            "Delete \(pendingDelete?.name ?? "station")?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                guard let station = pendingDelete else { return }
                Task {
                    do {
                        try await radio.deleteStation(station)
                        actionError = nil
                    } catch {
                        actionError = "Couldn't delete: \(error.localizedDescription) (Navidrome only lets admins edit stations.)"
                    }
                }
            }
        } message: {
            Text("This removes it from Navidrome for everyone on the server.")
        }
        .task {
            if radio.stations.isEmpty { await radio.refreshStations() }
        }
    }

    // MARK: On air

    private func onAirCard(_ station: InternetRadioStation) -> some View {
        HStack(spacing: 14) {
            StationTile(station: station, cornerRadius: DromeTheme.Radius.md)
                .frame(width: 84, height: 84)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    LiveBadge()
                    Text("ON AIR")
                        .font(DromeTheme.overlineFont)
                        .foregroundStyle(DromeTheme.muted)
                }
                Text(station.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(radio.streamTitle ?? (radio.isBuffering ? "Tuning in…" : (radio.isPlaying ? "Live" : "Paused")))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Button {
                radio.playPause()
            } label: {
                ZStack {
                    Circle().fill(accent).frame(width: 52, height: 52)
                    if radio.isBuffering && !radio.isPlaying {
                        ProgressView().tint(DromeTheme.contrastingInk(on: accent))
                    } else {
                        Image(systemName: radio.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                            .offset(x: radio.isPlaying ? 0 : 2)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(radio.isPlaying ? "Pause radio" : "Play radio")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
            .fill(DromeTheme.elevated))
    }

    // MARK: Recent

    private func recentRail(_ stations: [InternetRadioStation]) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text("Recently Played")
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DromeTheme.Space.rail) {
                    ForEach(stations) { station in
                        Button {
                            radio.play(station)
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                StationTile(station: station)
                                    .frame(width: 120, height: 120)
                                Text(station.name)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .frame(width: 120, alignment: .leading)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }

    // MARK: All stations

    private var stationList: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Stations")
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)
                .padding(.bottom, 6)
            ForEach(radio.stations) { station in
                let current = radio.current?.id == station.id
                Button {
                    if current { radio.playPause() } else { radio.play(station) }
                } label: {
                    HStack(spacing: 12) {
                        StationTile(station: station, cornerRadius: 6)
                            .frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(station.name)
                                .font(DromeTheme.rowTitle)
                                .foregroundStyle(current ? accent : .primary)
                                .lineLimit(1)
                            Text(station.homePageURL?.host ?? station.streamURL?.host ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if current && radio.isPlaying {
                            Image(systemName: "waveform")
                                .foregroundStyle(accent)
                                .symbolEffect(.variableColor.iterative, isActive: true)
                        }
                    }
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if let link = RadioNowPlayingView.shareURL(for: station) {
                        ShareLink(item: link, subject: Text(station.name),
                                  message: Text("Listening to \(station.name)")) {
                            Label("Share Station", systemImage: "square.and.arrow.up")
                        }
                    }
                    if let home = station.homePageURL {
                        Link(destination: home) {
                            Label("Open Website", systemImage: "safari")
                        }
                    }
                    Button(role: .destructive) {
                        pendingDelete = station
                    } label: {
                        Label("Delete Station", systemImage: "trash")
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
            Text("No Stations Yet")
                .font(.title2.weight(.bold))
            Text("Search the station directory, or tap + to add one by its stream address. Stations are saved in Navidrome and shared with everyone on your server.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            NavigationLink {
                RadioFinderView()
            } label: {
                Label("Find Stations", systemImage: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(accent))
            }
            .buttonStyle(.plain)
            if let error = radio.stationsError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red.opacity(0.85))
                    .padding(.horizontal, 32)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
    }
}

/// Add a station to Navidrome (admin accounts only).
struct AddRadioStationSheet: View {
    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var stream = ""
    @State private var homePage = ""
    @State private var saving = false
    @State private var error: String?

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && URL(string: stream.trimmingCharacters(in: .whitespaces))?.scheme?.hasPrefix("http") == true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    TextField("Stream URL (https://…)", text: $stream)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Website (optional)", text: $homePage)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("Direct streams, .pls and .m3u links all work. Navidrome only lets admin accounts add stations.")
                }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.red).font(.footnote)
                    }
                }
            }
            .navigationTitle("Add Station")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button("Save") { save() }.disabled(!canSave)
                    }
                }
            }
        }
    }

    private func save() {
        saving = true
        error = nil
        Task {
            do {
                try await radio.addStation(
                    name: name.trimmingCharacters(in: .whitespaces),
                    streamURL: stream.trimmingCharacters(in: .whitespaces),
                    homePage: homePage.trimmingCharacters(in: .whitespaces))
                dismiss()
            } catch {
                self.error = "Couldn't add the station: \(error.localizedDescription)"
            }
            saving = false
        }
    }
}

/// Full-screen-ish radio player (sheet).
struct RadioNowPlayingView: View {
    @EnvironmentObject private var radio: RadioPlayer
    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    @State private var showOutput = false
    @State private var wishBusy = false
    @State private var wishAdded: Set<String> = []
    @State private var wishChoices: [SpotifySearchHit] = []
    @State private var wishChoicesFor: String?
    @State private var toast: String?
    /// The station logo's color, once known for this station (color nil = the
    /// logo has none, so the accent). Until then the wash is left off rather
    /// than flashing the accent and then changing.
    @State private var logoTint: ResolvedTint?

    private struct ResolvedTint: Equatable {
        let streamUrl: String
        let color: Color?
    }

    /// Already-loaded logos resolve on the first frame, so there's no fade.
    private var resolvedTint: ResolvedTint? {
        guard let station = radio.current else { return nil }
        if let logoTint, logoTint.streamUrl == station.streamUrl { return logoTint }
        guard RadioLogos.shared.cachedLogo(for: station) != nil else { return nil }
        return ResolvedTint(
            streamUrl: station.streamUrl,
            color: RadioLogos.shared.brandColor(for: station).map(Color.init(uiColor:)))
    }

    private var tint: Color { resolvedTint.map { $0.color ?? accent } ?? .clear }

    private var washOpacity: Double {
        guard let resolved = resolvedTint else { return 0 }
        return resolved.color == nil ? 0.35 : 0.45
    }

    /// The station's website when it has one (opens anywhere), else the stream.
    static func shareURL(for station: InternetRadioStation) -> URL? {
        for raw in [station.homePageUrl, station.streamUrl] {
            guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: text),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.host?.isEmpty == false
            else { continue }
            return url
        }
        return nil
    }

    private func shareMessage(for station: InternetRadioStation) -> String {
        if let song = radio.streamTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !song.isEmpty, song != station.name {
            return "Listening to \(station.name): \(song)"
        }
        return "Listening to \(station.name)"
    }

    var body: some View {
        VStack(spacing: 24) {
            Capsule()
                .fill(Color.white.opacity(0.4))
                .frame(width: 36, height: 5)
                .padding(.top, 10)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .topTrailing) {
                    if let station = radio.current, let link = Self.shareURL(for: station) {
                        ShareLink(item: link,
                                  subject: Text(station.name),
                                  message: Text(shareMessage(for: station))) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .padding(.trailing, 12)
                        .padding(.top, 6)
                        .accessibilityLabel("Share station")
                        .accessibilityIdentifier("drome.radio.share")
                    }
                }
            Spacer(minLength: 0)
            if let station = radio.current {
                StationTile(station: station, cornerRadius: 18)
                    .frame(width: 240, height: 240)
                    .shadow(color: tint.opacity(0.35), radius: 30, y: 12)
                    .scaleEffect(radio.isPlaying ? 1 : 0.94)
                    .animation(.spring(response: 0.4, dampingFraction: 0.8), value: radio.isPlaying)
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        LiveBadge()
                        Text(station.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(radio.streamTitle ?? station.name)
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 28)
                        .contentTransition(.opacity)
                        .animation(.easeInOut, value: radio.streamTitle)
                    if radio.isBuffering && !radio.isPlaying {
                        Text("Tuning in…").font(.footnote).foregroundStyle(.secondary)
                    }
                    if let song = RadioSongTitle(radio.streamTitle, station: station.name), session.wishlist != nil {
                        wishlistButton(song)
                            .padding(.top, 6)
                    }
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 40) {
                Button {
                    radio.stop()
                    dismiss()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.title2)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel("Stop")
                Button {
                    radio.playPause()
                } label: {
                    ZStack {
                        Circle().fill(Color.white).frame(width: 76, height: 76)
                        Image(systemName: radio.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.black)
                            .offset(x: radio.isPlaying ? 0 : 2)
                    }
                }
                .accessibilityLabel(radio.isPlaying ? "Pause" : "Play")
                Button {
                    showOutput = true
                } label: {
                    Image(systemName: "airplayaudio")
                        .font(.title2)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel("Audio output")
            }
            .foregroundStyle(.white)
            .buttonStyle(.plain)
            .padding(.bottom, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            LinearGradient(colors: [tint.opacity(washOpacity), DromeTheme.background],
                           startPoint: .top, endPoint: .center)
                .ignoresSafeArea())
        .animation(.easeInOut(duration: 0.6), value: resolvedTint)
        .task(id: radio.current?.streamUrl) {
            guard let station = radio.current else { return }
            if RadioLogos.shared.cachedLogo(for: station) == nil {
                _ = await RadioLogos.shared.logo(for: station)
                guard !Task.isCancelled else { return }
            }
            logoTint = ResolvedTint(
                streamUrl: station.streamUrl,
                color: RadioLogos.shared.brandColor(for: station).map(Color.init(uiColor:)))
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showOutput) {
            AudioOutputSheet()
                .environmentObject(session)
                .presentationDetents([.medium, .large])
        }
        .onChange(of: radio.current?.id) { _, id in
            if id == nil { dismiss() }
        }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black.opacity(0.6)))
                    .padding(.top, 28)
                    .padding(.horizontal, 24)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast)
        .sheet(isPresented: Binding(
            get: { wishChoicesFor != nil },
            set: { if !$0 { wishChoicesFor = nil } })
        ) {
            RadioWishlistPicker(heard: wishChoicesFor ?? "", hits: wishChoices) { hit in
                wishChoicesFor = nil
                Task { await add(hit, key: radio.streamTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: Wishlist the song on air

    private func wishlistButton(_ song: RadioSongTitle) -> some View {
        let added = wishAdded.contains(song.raw)
        return Button {
            Task { await wishlist(song) }
        } label: {
            HStack(spacing: 6) {
                if wishBusy {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: added ? "checkmark.circle.fill" : "plus.circle")
                }
                Text(added ? "On Your Wishlist" : "Add Song to Wishlist")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(added ? DromeTheme.contrastingInk(on: accent) : .white)
            .padding(.horizontal, 16)
            .frame(height: 38)
            .background(Capsule().fill(added ? accent : Color.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
        .disabled(wishBusy || added)
        .accessibilityLabel(added ? "On your wishlist" : "Add \(song.raw) to wishlist")
        .accessibilityIdentifier("drome.radio.wishlist")
    }

    private func wishlist(_ song: RadioSongTitle) async {
        guard let client = session.wishlist else { return }
        wishBusy = true
        defer { wishBusy = false }
        do {
            let hits = try await client.searchSpotify(query: song.query, limit: 8)
                .filter { $0.kind.isEmpty || $0.kind == "track" }
            let onAir = radio.streamTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard onAir == song.raw else {
                flash("The song changed. Tap again for the new one.")
                return
            }
            if let best = hits.first, song.matches(best) {
                await add(best, key: song.raw)
            } else if hits.isEmpty {
                flash("Couldn't find “\(song.raw)” on Spotify")
            } else {
                wishChoices = hits
                wishChoicesFor = song.raw
            }
        } catch {
            flash(CompanionNetworkError.shortReason(for: error))
        }
    }

    private func add(_ hit: SpotifySearchHit, key: String) async {
        guard let client = session.wishlist else { return }
        let link = hit.spotifyUrl.isEmpty ? "https://open.spotify.com/track/\(hit.spotifyId)" : hit.spotifyUrl
        wishBusy = true
        defer { wishBusy = false }
        do {
            _ = try await client.add(spotifyLink: link)
            wishAdded.insert(key)
            flash("Added “\(hit.title)” by \(hit.artist)")
        } catch {
            flash(CompanionNetworkError.shortReason(for: error))
        }
    }

    private func flash(_ text: String) {
        toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if toast == text { toast = nil }
        }
    }
}

/// The song a station says is on air ("Artist - Title"), cleaned up for a
/// Spotify search and for checking that a result is really that song.
struct RadioSongTitle {
    let raw: String
    let artist: String?
    let title: String

    init?(_ streamTitle: String?, station: String? = nil) {
        let raw = (streamTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count >= 3 else { return nil }
        self.raw = raw
        // Drop pieces that are the station plugging itself: "… - Classic Vinyl on walmradio.com".
        let stationKey = Self.normalize(station ?? "")
        let pieces = raw.components(separatedBy: " - ")
            .flatMap { $0.components(separatedBy: " – ") }
            .flatMap { $0.components(separatedBy: " — ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { piece in
                guard !piece.isEmpty else { return false }
                if piece.range(of: #"(https?://|www\.|\.(com|net|org|fm|radio|de|uk|ca)\b)"#,
                               options: [.regularExpression, .caseInsensitive]) != nil { return false }
                let key = Self.normalize(piece)
                return stationKey.isEmpty || !(key.contains(stationKey) || stationKey.contains(key))
            }
        guard !pieces.isEmpty else { return nil }
        if pieces.count >= 2 {
            artist = pieces[0]
            title = pieces[1...].joined(separator: " - ")
        } else if let by = pieces[0].range(of: " by ", options: [.caseInsensitive, .backwards]) {
            let t = pieces[0][..<by.lowerBound].trimmingCharacters(in: .whitespaces)
            let a = pieces[0][by.upperBound...].trimmingCharacters(in: .whitespaces)
            title = t.isEmpty ? pieces[0] : t
            artist = a.isEmpty ? nil : a
        } else {
            artist = nil
            title = pieces[0]
        }
    }

    var query: String {
        [artist, Self.stripExtras(title)].compactMap { $0 }.joined(separator: " ")
    }

    /// Title words match, and (when the station names one) the artist too.
    func matches(_ hit: SpotifySearchHit) -> Bool {
        let wantTitle = Self.normalize(Self.stripExtras(title))
        let gotTitle = Self.normalize(Self.stripExtras(hit.title))
        guard !wantTitle.isEmpty, !gotTitle.isEmpty,
              wantTitle == gotTitle || wantTitle.contains(gotTitle) || gotTitle.contains(wantTitle) else { return false }
        guard let artist else { return true }
        let want = Self.normalize(artist)
        let artists = hit.artist.split(separator: ",").map { Self.normalize(String($0)) }.filter { !$0.isEmpty }
        return artists.contains { want.contains($0) || $0.contains(want) }
    }

    /// Drops "(Radio Edit)", "[Live]", "feat. …" and similar.
    static func stripExtras(_ text: String) -> String {
        var s = text.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        if let r = s.range(of: #"\s+(feat\.?|ft\.?|featuring)\s+.*$"#, options: [.regularExpression, .caseInsensitive]) {
            s.removeSubrange(r)
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    static func normalize(_ text: String) -> String {
        let folded = text.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .replacingOccurrences(of: "&", with: "and")
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }
}

/// When the station's title doesn't clearly match one Spotify track, pick it.
private struct RadioWishlistPicker: View {
    let heard: String
    let hits: [SpotifySearchHit]
    let onPick: (SpotifySearchHit) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(hits) { hit in
                        Button { onPick(hit) } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: URL(string: hit.coverUrl)) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Color.white.opacity(0.08)
                                }
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(hit.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text([hit.artist, hit.album].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "plus.circle").foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("On air: \(heard)")
                        .textCase(nil)
                }
            }
            .navigationTitle("Which song?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
