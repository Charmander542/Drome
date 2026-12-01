import SwiftUI

/// Settings ▸ Daily Mixes — on-device Home shelf, length, and left-out genres.
struct SettingsMadeForYouView: View {
    @EnvironmentObject private var session: AppSession

    @State private var dailyMixes = MadeForYouPreferences.dailyMixesEnabled
    @State private var discovery = MadeForYouPreferences.discoveryEnabled
    @State private var nonstop = MadeForYouPreferences.nonstopEnabled
    @State private var length = MadeForYouPreferences.length
    @State private var excluded: [String] = []
    @State private var allGenres: [String] = []
    @State private var signatureOnAppear = ""
    @State private var isRebuilding = false

    var body: some View {
        List {
            Section {
                Toggle("Daily Mixes", isOn: $dailyMixes)
                    .tint(DromeTheme.accent)
                    .onChange(of: dailyMixes) { _, on in
                        MadeForYouPreferences.dailyMixesEnabled = on
                    }
                Toggle("Nonstop", isOn: $nonstop)
                    .tint(DromeTheme.accent)
                    .onChange(of: nonstop) { _, on in
                        MadeForYouPreferences.nonstopEnabled = on
                    }
                Toggle("Fresh finds", isOn: $discovery)
                    .tint(DromeTheme.accent)
                    .onChange(of: discovery) { _, on in
                        MadeForYouPreferences.discoveryEnabled = on
                    }
            } header: {
                Text("Mixes")
            } footer: {
                Text("Daily Mixes group artists you play into numbered mixes. Vibes stay on the Home Vibe Tuner — not in this rail.")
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
                Text("Songs tagged with these genres never land on a Daily Mix card.")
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
                Text("Mixes rebuild about every eight hours, and when the time of day changes.")
            }
            .listRowBackground(DromeTheme.elevated)
        }
        .settingsListPage()
        .navigationTitle("Daily Mixes")
        .task { await loadGenres() }
        .onAppear {
            hydrate()
            signatureOnAppear = MadeForYouPreferences.signature
        }
        .onDisappear {
            persist()
            guard MadeForYouPreferences.signature != signatureOnAppear else { return }
            Task { _ = await MadeForYouStore.regenerate(session: session) }
        }
    }

    private func hydrate() {
        dailyMixes = MadeForYouPreferences.dailyMixesEnabled
        discovery = MadeForYouPreferences.discoveryEnabled
        nonstop = MadeForYouPreferences.nonstopEnabled
        length = MadeForYouPreferences.length
        excluded = MadeForYouPreferences.excludedGenres.sorted()
    }

    private func persist() {
        MadeForYouPreferences.dailyMixesEnabled = dailyMixes
        MadeForYouPreferences.discoveryEnabled = discovery
        MadeForYouPreferences.nonstopEnabled = nonstop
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
        _ = await MadeForYouStore.regenerate(session: session)
        signatureOnAppear = MadeForYouPreferences.signature
    }
}
