import SwiftUI

/// Listen → Radio: what's on air, your stations (the server's plus the
/// ones saved on this phone), and easy ways to find more: curated picks,
/// stations near you, news and talk, and genres. Search is the toolbar's
/// magnifying glass.
struct RadioView: View {
    @EnvironmentObject private var radio: RadioPlayer

    var body: some View {
        RadioHomePage(library: RadioLibrary.forServer(radio.serverKey))
    }
}

private struct RadioHomePage: View {
    @ObservedObject var library: RadioLibrary

    @EnvironmentObject private var radio: RadioPlayer
    @ObservedObject private var discovery = RadioDiscovery.shared
    @ObservedObject private var location = ApproxLocation.shared
    @Environment(\.dromeAccent) private var accent
    @Environment(\.tabPopToRootTrigger) private var tabPopToRootTrigger
    @Environment(\.tabScrollToTopTrigger) private var tabScrollToTopTrigger
    @State private var showAllYours = false
    @State private var notice: Notice?
    @State private var pendingServerRemoval: RadioStationInfo?
    @State private var askingForLocation = false
    @State private var scrollToTopToken = 0

    /// Your stations shows this many until "Show all".
    private let collapsedCount = 8

    private struct Notice: Equatable {
        let id = UUID()
        var text: String
        var tone: RadioNotice.Tone = .info
        /// Phone copies to put back on Undo.
        var undo: [RadioStationInfo] = []
    }

    var body: some View {
        let yours = library.yours(server: radio.stations)
        let index = RadioCatalog.Index(yours)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id("radio-top")
                    if let station = radio.current {
                        onAirCard(station, index: index)
                            .padding(.horizontal, DromeTheme.Space.screen)
                            .padding(.top, DromeTheme.Space.lg)
                    }
                    if let error = radio.errorMessage {
                        RadioNotice(text: error, actionTitle: radio.current == nil ? nil : "Try again") {
                            radio.resume()
                        }
                        .padding(.horizontal, DromeTheme.Space.screen)
                        .padding(.top, DromeTheme.Space.sm)
                    }
                    yourStations(yours)
                    recentlyPlayed(index)
                    easyAdd(index)
                    nearYou(index)
                    newsAndTalk(index)
                    browseByGenre
                }
                .padding(.bottom, DromeTheme.Space.xl)
            }
            .refreshable {
                async let stations: Void = radio.refreshStations()
                async let shelves: Void = discovery.refresh()
                _ = await (stations, shelves)
            }
            .onChange(of: scrollToTopToken) { _, _ in
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo("radio-top", anchor: .top)
                }
            }
        }
        .navigationTitle("Radio")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    RadioFinderView(library: library)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Search stations")
                .accessibilityIdentifier("drome.radio.find")
            }
        }
        .confirmationDialog(
            "Remove \(pendingServerRemoval?.name ?? "this station") for everyone?",
            isPresented: Binding(
                get: { pendingServerRemoval != nil },
                set: { if !$0 { pendingServerRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingServerRemoval
        ) { station in
            Button("Remove", role: .destructive) {
                Task { await removeFromServer(station) }
            }
        } message: { _ in
            Text("It's saved on your server, so it goes for everyone who uses it.")
        }
        .task {
            if radio.stations.isEmpty { await radio.refreshStations() }
        }
        .task {
            await discovery.loadIfNeeded()
        }
        .onChange(of: tabPopToRootTrigger) { _, trigger in
            guard trigger > 0 else { return }
            scrollToTopToken += 1
        }
        .onChange(of: tabScrollToTopTrigger) { _, trigger in
            guard trigger > 0 else { return }
            scrollToTopToken += 1
        }
    }

    // MARK: On air

    private func onAirCard(_ station: InternetRadioStation, index: RadioCatalog.Index) -> some View {
        let played = station.playedInfo
        // The fullest copy: yours, else what a shelf knew (logo, tags).
        let info = index.entry(for: played) ?? discovery.known(streamUrl: station.streamUrl) ?? played
        return HStack(spacing: 14) {
            StationTile(station: station, cornerRadius: DromeTheme.Radius.md, directoryFavicon: info.favicon)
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
            RadioSaveButton(name: station.name, isSaved: index.contains(info)) {
                library.save(info)
            }
            playButton
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
            .fill(DromeTheme.elevated))
    }

    private var playButton: some View {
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

    // MARK: Your stations

    private func yourStations(_ yours: [RadioStationInfo]) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            RadioSectionHeader(title: "Your stations")
            if let notice {
                RadioNotice(text: notice.text, tone: notice.tone,
                            actionTitle: notice.undo.isEmpty ? nil : "Undo") {
                    library.restore(notice.undo)
                    withAnimation { self.notice = nil }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            // Shown even when stations are listed: they may be out of date.
            if radio.stationsError != nil {
                RadioNotice(text: yours.isEmpty ? "Couldn't reach your server." : "Couldn't refresh from your server.",
                            actionTitle: "Try again") {
                    Task { await radio.refreshStations() }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            if yours.isEmpty {
                if radio.isLoadingStations {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, DromeTheme.Space.lg)
                } else {
                    emptyHint
                }
            } else {
                let shown = showAllYours ? yours : Array(yours.prefix(collapsedCount))
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                          spacing: 10) {
                    ForEach(shown) { station in
                        let playing = radio.isCurrent(station) && radio.isPlaying
                        Button {
                            RadioTap.play(station, radio: radio)
                        } label: {
                            RadioStationCard(station: station)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(playing ? "Pause \(station.name)" : "Listen to \(station.name)")
                        .contextMenu { yourStationMenu(station) }
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
                if yours.count > collapsedCount {
                    Button(showAllYours ? "Show fewer" : "Show all \(yours.count)") {
                        withAnimation(DromeTheme.Motion.expand) { showAllYours.toggle() }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accent)
                    .buttonStyle(.plain)
                    .padding(.horizontal, DromeTheme.Space.screen)
                }
            }
        }
        .padding(.top, DromeTheme.Space.xl)
    }

    private var emptyHint: some View {
        HStack(spacing: DromeTheme.Space.md) {
            Image(systemName: "plus.circle")
                .font(.title3)
                .foregroundStyle(accent)
            Text("Tap + on any station below to keep it here.")
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
            .fill(DromeTheme.elevated))
        .padding(.horizontal, DromeTheme.Space.screen)
    }

    @ViewBuilder
    private func yourStationMenu(_ station: RadioStationInfo) -> some View {
        let playing = radio.isCurrent(station) && radio.isPlaying
        Button {
            RadioTap.play(station, radio: radio)
        } label: {
            Label(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill")
        }
        // A Boop link: friends with the app tune straight in.
        Button {
            let subtitle = RadioCatalog.subtitle(
                for: station, homeCountry: Locale.current.region?.identifier,
                countryName: { Locale.current.localizedString(forRegionCode: $0) })
            if let target = BoopShareTarget.radio(station.playable, subtitle: subtitle) {
                BoopShare.present(target)
            }
        } label: {
            Label("Share Station", systemImage: "square.and.arrow.up")
        }
        if let home = station.homePageURL {
            Link(destination: home) {
                Label("Open Website", systemImage: "safari")
            }
        }
        Button(role: .destructive) {
            remove(station)
        } label: {
            Label("Remove", systemImage: "trash")
        }
    }

    // MARK: Recently played

    @ViewBuilder
    private func recentlyPlayed(_ index: RadioCatalog.Index) -> some View {
        let played = RadioCatalog.recents(radio.recentStations.map(\.playedInfo), yours: index)
        if !played.isEmpty {
            VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
                RadioSectionHeader(title: "Recently played")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: DromeTheme.Space.rail) {
                        ForEach(played) { station in
                            Button {
                                RadioTap.play(station, radio: radio)
                            } label: {
                                RadioTile(station: station)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(station.name)
                            .contextMenu { recentMenu(station, saved: index.contains(station)) }
                        }
                    }
                    .padding(.horizontal, DromeTheme.Space.screen)
                }
                .dromeIgnoreMiniPlayerScrollMargin()
            }
            .padding(.top, DromeTheme.Space.xl)
        }
    }

    @ViewBuilder
    private func recentMenu(_ station: RadioStationInfo, saved: Bool) -> some View {
        let playing = radio.isCurrent(station) && radio.isPlaying
        Button {
            RadioTap.play(station, radio: radio)
        } label: {
            Label(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill")
        }
        if !saved {
            Button {
                library.save(station)
            } label: {
                Label("Add to Your Stations", systemImage: "plus.circle")
            }
        }
        if let home = station.homePageURL {
            Link(destination: home) {
                Label("Open Website", systemImage: "safari")
            }
        }
        Button {
            let key = RadioCatalog.streamKey(station.streamUrl)
            radio.forgetRecent(Set(radio.recentStations
                .filter { RadioCatalog.streamKey($0.streamUrl) == key }
                .map(\.id)))
        } label: {
            Label("Remove from Recently Played", systemImage: "minus.circle")
        }
    }

    // MARK: Directory shelves

    private func easyAdd(_ index: RadioCatalog.Index) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            RadioSectionHeader(title: "Easy add", detail: "Tap to listen, + to keep")
            RadioShelfPager(pages: RadioCatalog.pickPages(discovery.picks, rows: 3)) { station in
                stationRow(station, index: index)
            }
        }
        .padding(.top, DromeTheme.Space.xl)
    }

    private func nearYou(_ index: RadioCatalog.Index) -> some View {
        let shelf = discovery.nearby
        return VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            RadioSectionHeader(title: "Near you", detail: discovery.nearbyLabel) {
                if !location.isAllowed && location.canAsk {
                    useLocationButton
                } else if shelf.isLoading && !shelf.stations.isEmpty {
                    ProgressView().controlSize(.small)
                }
            }
            shelfBody(shelf, failure: "Couldn't load stations near you.", retry: { await discovery.retryNearby() }) {
                RadioShelfPager(pages: RadioCatalog.pages($0, rows: 3)) { station in
                    // A place on every row says nothing when they're all nearby.
                    stationRow(station, index: index, showsPlace: !discovery.nearbyUsesLocation)
                }
            }
        }
        .padding(.top, DromeTheme.Space.xl)
    }

    private var useLocationButton: some View {
        Button {
            Task {
                askingForLocation = true
                await discovery.useMyLocation()
                askingForLocation = false
            }
        } label: {
            HStack(spacing: 5) {
                if askingForLocation {
                    ProgressView().controlSize(.mini).tint(.white)
                } else {
                    Image(systemName: "location.fill")
                }
                Text("Use my location")
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.white.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(askingForLocation)
        .accessibilityHint("Shows stations near where you are")
    }

    private func newsAndTalk(_ index: RadioCatalog.Index) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            RadioSectionHeader(title: "News & talk")
            shelfBody(discovery.news, failure: "Couldn't load news stations.", retry: { await discovery.retryNews() }) {
                RadioShelfPager(pages: RadioCatalog.pages($0, rows: 3)) { station in
                    stationRow(station, index: index)
                }
            }
        }
        .padding(.top, DromeTheme.Space.xl)
    }

    private var browseByGenre: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            RadioSectionHeader(title: "Browse by genre")
            RadioGenreChips(genres: RadioCatalog.genres(on: Date()), library: library)
        }
        .padding(.top, DromeTheme.Space.xl)
    }

    /// A shelf's stations, a spinner the first time, and a quiet line when
    /// loading failed (kept above stale stations so it isn't missed).
    @ViewBuilder
    private func shelfBody<Content: View>(
        _ shelf: RadioDiscovery.Shelf, failure: String, retry: @escaping () async -> Void,
        @ViewBuilder content: ([RadioStationInfo]) -> Content
    ) -> some View {
        if shelf.failed {
            RadioNotice(text: failure, actionTitle: "Try again") {
                Task { await retry() }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
        }
        if !shelf.stations.isEmpty {
            content(shelf.stations)
        } else if !shelf.failed {
            ProgressView()
                .frame(maxWidth: .infinity)
                .frame(height: 120)
        }
    }

    private func stationRow(_ station: RadioStationInfo, index: RadioCatalog.Index,
                            showsPlace: Bool = true) -> some View {
        RadioStationRow(
            station: station,
            subtitle: RadioDiscovery.subtitle(for: station, showsPlace: showsPlace),
            isSaved: index.contains(station),
            onSave: { library.save(station) })
    }

    // MARK: Removing

    private func remove(_ station: RadioStationInfo) {
        if station.source == .server {
            pendingServerRemoval = station
            return
        }
        let removed = library.remove(matching: station)
        show(Notice(text: "Removed \(station.name).", undo: removed))
    }

    private func removeFromServer(_ station: RadioStationInfo) async {
        do {
            try await radio.deleteStation(station.playable)
            // A phone copy would put it straight back in the list.
            library.remove(matching: station)
            show(Notice(text: "Removed \(station.name)."))
        } catch {
            show(Notice(
                text: SubsonicClient.isUnreachable(error)
                    ? "Couldn't reach your server to remove \(station.name)."
                    : "Only server admins can remove shared stations.",
                tone: .problem))
        }
    }

    private func show(_ new: Notice) {
        withAnimation { notice = new }
        let id = new.id
        Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if notice?.id == id { withAnimation { notice = nil } }
        }
    }
}

/// Add a station by its stream address. It's saved on this phone right
/// away; "Also add to the server" asks Navidrome too, which only takes
/// stations from admins. If the server says no, the phone copy stays.
struct AddRadioStationSheet: View {
    @ObservedObject var library: RadioLibrary
    var initialStream = ""
    /// One line for the page underneath, when there's something to say.
    var onDone: (RadioMessage?) -> Void = { _ in }

    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var stream = ""
    @State private var homePage = ""
    @State private var addToServer = false
    @State private var saving = false
    @State private var prefilled = false

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var streamAddress: String? {
        RadioCatalog.webAddress(stream)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && streamAddress != nil
    }

    var body: some View {
        sheetContent.macSheetSize()
    }

    @ViewBuilder
    private var sheetContent: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                    TextField("Stream URL", text: $stream, prompt: Text("https://…"))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Website (optional)", text: $homePage)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("Direct streams, .pls and .m3u links all work.")
                }
                Section {
                    Toggle("Also add to the server for everyone", isOn: $addToServer)
                }
            }
            .navigationTitle("Add a Station")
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
            .onAppear {
                guard !prefilled else { return }
                prefilled = true
                if stream.isEmpty { stream = initialStream }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func save() {
        guard let address = streamAddress, !trimmedName.isEmpty else { return }
        let station = RadioStationInfo(
            id: RadioCatalog.phonePrefix, source: .phone, name: trimmedName, streamUrl: address,
            homePageUrl: RadioCatalog.webAddress(homePage))
        let alreadyYours = RadioCatalog.Index(library.yours(server: radio.stations)).contains(station)
        if !alreadyYours { library.save(station) }
        let key = RadioCatalog.streamKey(address)
        let onServer = radio.stations.contains { RadioCatalog.streamKey($0.streamUrl) == key }
        guard addToServer, !onServer else {
            onDone(RadioMessage(text: alreadyYours
                ? "\(station.name) is already in your stations."
                : "Added \(station.name) to your stations."))
            dismiss()
            return
        }
        saving = true
        Task {
            do {
                try await radio.addStation(name: station.name, streamURL: address, homePage: station.homePageUrl)
                onDone(RadioMessage(text: "Added \(station.name) for everyone on your server."))
            } catch {
                onDone(RadioMessage(
                    text: SubsonicClient.isUnreachable(error)
                        ? "Saved on this phone. Couldn't reach the server to share it."
                        : "Saved on this phone. Only server admins can share stations with everyone.",
                    tone: .problem))
            }
            saving = false
            dismiss()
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

    private func shareMessage(for station: InternetRadioStation) -> String {
        if let song = radio.streamTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !song.isEmpty, song != station.name {
            return "Listening to \(station.name): \(song)"
        }
        return "Listening to \(station.name)"
    }

    var body: some View {
        sheetContent.macSheetSize(width: 480, height: 640)
    }

    @ViewBuilder
    private var sheetContent: some View {
        VStack(spacing: 24) {
            Capsule()
                .fill(Color.white.opacity(0.4))
                .frame(width: 36, height: 5)
                .padding(.top, 10)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .topTrailing) {
                    if let station = radio.current, let target = BoopShareTarget.radio(station) {
                        Button {
                            var share = target
                            share.message = shareMessage(for: station)
                            BoopShare.present(share)
                        } label: {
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
