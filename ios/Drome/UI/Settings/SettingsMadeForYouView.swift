import SwiftUI

/// Settings ▸ Made for you — time of day, seasons, weather, Daily Mix packs,
/// length, left-out genres.
struct SettingsMadeForYouView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.openURL) private var openURL

    @State private var daypart = MadeForYouPreferences.daypartEnabled
    @State private var seasonal = MadeForYouPreferences.seasonalEnabled
    @State private var weather = MadeForYouPreferences.weatherEnabled
    /// The location prompt is up.
    @State private var askingLocation = false
    @State private var locationDenied = false
    @State private var dailyMixes = MadeForYouPreferences.dailyMixesEnabled
    @State private var length = MadeForYouPreferences.length
    @State private var excluded: [String] = []
    @State private var allGenres: [String] = []
    @State private var signatureOnAppear = ""
    @State private var isRebuilding = false
    @State private var learnsFromSkips = TastePreferences.learnsFromSkips
    @State private var skipArtists = 0
    @State private var confirmForgetSkips = false

    var body: some View {
        List {
            Section {
                NavigationLink {
                    TuneTasteView()
                } label: {
                    Label("Tune your taste", systemImage: "slider.horizontal.3")
                        .foregroundStyle(.white)
                }
                Toggle("Learn from skips", isOn: $learnsFromSkips)
                    .tint(DromeTheme.accent)
                    .onChange(of: learnsFromSkips) { _, on in
                        TastePreferences.learnsFromSkips = on
                    }
                if skipArtists > 0 {
                    Button("Forget skips") { confirmForgetSkips = true }
                        .foregroundStyle(DromeTheme.accent)
                }
            } header: {
                Text("Your taste")
            } footer: {
                Text("Pick genres and artists you want more or less of. Skipping a song in its first 30 seconds during shuffle, autoplay or a mix plays that artist a little less, and a skip inside a Vibe Tuner station keeps that song out of that station; it wears off over a few weeks. Only this account is affected.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                Toggle("Time of day", isOn: $daypart)
                    .tint(DromeTheme.accent)
                    .onChange(of: daypart) { _, on in
                        MadeForYouPreferences.daypartEnabled = on
                    }
                Toggle("Seasons & holidays", isOn: $seasonal)
                    .tint(DromeTheme.accent)
                    .onChange(of: seasonal) { _, on in
                        MadeForYouPreferences.seasonalEnabled = on
                    }
                #if os(iOS)
                Toggle("Weather", isOn: $weather)
                    .tint(DromeTheme.accent)
                    .disabled(askingLocation)
                    .onChange(of: weather) { _, on in setWeather(on) }
                if locationDenied {
                    Button("Allow location for Boop in Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .foregroundStyle(DromeTheme.accent)
                }
                if weather {
                    WeatherAttributionView()
                }
                #endif
                Toggle("Daily Mix packs", isOn: $dailyMixes)
                    .tint(DromeTheme.accent)
                    .onChange(of: dailyMixes) { _, on in
                        MadeForYouPreferences.dailyMixesEnabled = on
                    }
            } header: {
                Text("Mixes")
            } footer: {
                Text(mixesFooter)
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                ForEach(excluded, id: \.self) { genre in
                    HStack {
                        Text(genre)
                            .foregroundStyle(.white)
                        Spacer()
                        Button {
                            setExcluded(genre, false)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(DromeTheme.muted)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(genre)")
                    }
                }
                Menu {
                    ForEach(allGenres.filter { genre in
                        !excluded.contains { $0.caseInsensitiveCompare(genre) == .orderedSame }
                    }, id: \.self) { genre in
                        Button(genre) { setExcluded(genre, true) }
                    }
                } label: {
                    Label("Leave out a genre", systemImage: "minus.circle")
                        .foregroundStyle(DromeTheme.accent)
                }
                .disabled(allGenres.isEmpty)
            } header: {
                Text("Left out")
            } footer: {
                Text("Songs tagged with these genres never land on a Made for you card.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                Picker("Songs per mix", selection: $length) {
                    Text("25").tag(25)
                    Text("40").tag(40)
                    Text("50").tag(50)
                }
                .pickerStyle(.segmented)
                .onChange(of: length) { _, value in
                    MadeForYouPreferences.length = value
                }
            } header: {
                Text("Length")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                Button {
                    Task { await rebuildNow() }
                } label: {
                    HStack {
                        Text("Make new mixes now")
                            .foregroundStyle(DromeTheme.accent)
                        Spacer()
                        if isRebuilding { ProgressView() }
                    }
                }
                .disabled(isRebuilding || !MadeForYouPreferences.anyShelfEnabled)
            } footer: {
                Text("Mixes rebuild about every eight hours, and when the time of day, the season or the weather changes.")
            }
            .listRowBackground(DromeTheme.elevated)
        }
        .settingsListPage()
        .navigationTitle("Made for you")
        .confirmationDialog(
            "Forget skips?", isPresented: $confirmForgetSkips, titleVisibility: .visible
        ) {
            Button("Forget skips", role: .destructive) {
                Task {
                    await session.ratings.clearSkips()
                    skipArtists = session.ratings.activeSkipArtists
                }
            }
        } message: {
            Text("Artists you've been skipping go back to playing as often as before.")
        }
        .task { await loadGenres() }
        .onAppear {
            hydrate()
            signatureOnAppear = MadeForYouPreferences.signature
        }
        .onDisappear {
            persist()
            guard MadeForYouPreferences.signature != signatureOnAppear else { return }
            Task { await MadeForYouStore.rebuildForSettings(session: session) }
        }
    }

    private var mixesFooter: String {
        var lines = [
            "Morning through late night follow the clock. Seasons bring a holiday mix when one's near — Christmas, Halloween, Valentine's — and a mix for the time of year otherwise.",
        ]
        #if os(iOS)
        lines.append("Weather picks a mix for the sky where you are — rain, snow, sun — using your approximate location and Apple Weather.")
        #endif
        lines.append("Daily Mixes group artists you play.")
        if session.wishlist != nil {
            lines.append("New Picks shows up automatically from your wishlist companion.")
        }
        return lines.joined(separator: " ")
    }

    #if os(iOS)
    /// Turning weather on asks for approximate location (the system prompt,
    /// the first time); turned down, the switch goes back off.
    private func setWeather(_ on: Bool) {
        guard on else {
            MadeForYouPreferences.weatherEnabled = false
            WeatherNow.forget()
            return
        }
        guard !MadeForYouPreferences.weatherEnabled else { return }
        askingLocation = true
        Task {
            let allowed = await WeatherNow.requestAccess()
            askingLocation = false
            locationDenied = !allowed
            if allowed {
                MadeForYouPreferences.weatherEnabled = true
            } else {
                weather = false
            }
        }
    }
    #endif

    private func hydrate() {
        learnsFromSkips = TastePreferences.learnsFromSkips
        skipArtists = session.ratings.activeSkipArtists
        daypart = MadeForYouPreferences.daypartEnabled
        seasonal = MadeForYouPreferences.seasonalEnabled
        weather = MadeForYouPreferences.weatherEnabled
        locationDenied = weather && WeatherNow.accessDenied
        dailyMixes = MadeForYouPreferences.dailyMixesEnabled
        length = MadeForYouPreferences.length
        excluded = MadeForYouPreferences.excludedGenres.sorted()
    }

    private func persist() {
        MadeForYouPreferences.daypartEnabled = daypart
        MadeForYouPreferences.seasonalEnabled = seasonal
        // Mid-prompt, the answer sets it.
        if !askingLocation { MadeForYouPreferences.weatherEnabled = weather }
        MadeForYouPreferences.dailyMixesEnabled = dailyMixes
        MadeForYouPreferences.length = length
        MadeForYouPreferences.excludedGenres = Set(excluded.map { $0.lowercased() })
    }

    private func setExcluded(_ genre: String, _ on: Bool) {
        var next = Set(excluded.map { $0.lowercased() })
        if on {
            next.insert(genre.lowercased())
        } else {
            next.remove(genre.lowercased())
        }
        let display = Dictionary(
            allGenres.map { ($0.lowercased(), $0) },
            uniquingKeysWith: { a, _ in a })
        excluded = next.sorted().map { display[$0] ?? $0 }
        MadeForYouPreferences.excludedGenres = next
    }

    private func loadGenres() async {
        let genres = (try? await session.client.genres()) ?? []
        allGenres = genres.map(\.value)
            .filter { !$0.isEmpty }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func rebuildNow() async {
        isRebuilding = true
        defer { isRebuilding = false }
        persist()
        await MadeForYouStore.rebuildForSettings(session: session)
        signatureOnAppear = MadeForYouPreferences.signature
    }
}
