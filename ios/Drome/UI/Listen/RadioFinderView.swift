import SwiftUI

/// Find internet radio in the Radio Browser directory. Tap a row to listen
/// right away; tap + to save it to Navidrome's station list. Pushed from
/// Listen → Radio, like Find Books and Find Podcasts.
struct RadioFinderView: View {
    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dromeAccent) private var accent

    @State private var query = ""
    @State private var results: [DirectoryStation] = []
    @State private var popular: [DirectoryStation] = []
    @State private var loadingPopular = true
    @State private var popularError: String?
    @State private var searching = false
    @State private var searchError: String?
    @State private var lastQuery = ""
    @State private var saving: Set<String> = []
    @State private var justSaved: Set<String> = []
    @State private var saveError: String?
    @State private var searchTask: Task<Void, Never>?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        List {
            if let saveError {
                Section {
                    Label(saveError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            if trimmedQuery.isEmpty {
                browseSections
            } else if searching && results.isEmpty {
                Section {
                    HStack {
                        Spacer()
                        ProgressView("Searching…")
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                }
            } else if let searchError, results.isEmpty {
                Section {
                    Text(searchError).font(.footnote).foregroundStyle(.red)
                }
            } else if !results.isEmpty {
                Section("Results") {
                    ForEach(results) { row($0) }
                }
            } else if !lastQuery.isEmpty {
                Section {
                    Text("No stations found for “\(lastQuery)”.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .navigationTitle("Find Stations")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Station, genre or city")
        .autocorrectionDisabled()
        .onSubmit(of: .search) { scheduleSearch(immediate: true) }
        .onChange(of: query) { _, _ in scheduleSearch(immediate: false) }
        .task { await loadPopular() }
        .onDisappear { searchTask?.cancel() }
    }

    // MARK: Browse (no query)

    @ViewBuilder
    private var browseSections: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("Search by station name or genre.")
                    .font(.subheadline.weight(.semibold))
                Text("Tap a station to listen now, or tap + to save it to your Navidrome stations. Saved stations are shared with everyone on your server, and only admins can add them.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }

        if loadingPopular && popular.isEmpty {
            Section {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }
        } else if !popular.isEmpty {
            Section {
                ForEach(popular) { row($0) }
            } header: {
                Text("Popular")
            } footer: {
                Text("Stations from radio-browser.info.")
                    .font(.caption2)
            }
        } else if let popularError {
            Section {
                Text(popularError).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    // MARK: Rows

    private func row(_ station: DirectoryStation) -> some View {
        let playing = radio.current?.id == station.previewStation.id
            || (radio.current?.streamUrl == station.streamURLString && radio.current != nil)
        return HStack(spacing: 0) {
            Button {
                if playing {
                    radio.playPause()
                } else {
                    radio.play(savedStation(for: station) ?? station.previewStation)
                    RadioDirectory.notePlayed(station)
                }
            } label: {
                HStack(spacing: 12) {
                    StationTile(station: station.previewStation, cornerRadius: 8, directoryFavicon: station.favicon)
                        .frame(width: 56, height: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(station.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(playing ? accent : .primary)
                            .lineLimit(2)
                        if let tags = station.tagLine {
                            Text(tags)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        let detail = station.detailLine
                        if !detail.isEmpty {
                            Text(detail)
                                .font(.caption2)
                                .foregroundStyle(DromeTheme.muted)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if playing {
                        if radio.isBuffering && !radio.isPlaying {
                            ProgressView()
                        } else if radio.isPlaying {
                            Image(systemName: "waveform")
                                .foregroundStyle(accent)
                                .symbolEffect(.variableColor.iterative, isActive: true)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playing && radio.isPlaying ? "Pause \(station.displayName)" : "Listen to \(station.displayName)")

            saveButton(station)
                .padding(.leading, 4)
        }
        .contextMenu {
            if let home = station.homePageString.flatMap(URL.init(string:)) {
                Link(destination: home) {
                    Label("Open Website", systemImage: "safari")
                }
            }
        }
    }

    @ViewBuilder
    private func saveButton(_ station: DirectoryStation) -> some View {
        if savedStation(for: station) != nil || justSaved.contains(station.id) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(accent)
                .frame(width: 44, height: 44)
                .accessibilityLabel("Saved")
        } else {
            Button {
                Task { await save(station) }
            } label: {
                Group {
                    if saving.contains(station.id) {
                        ProgressView()
                    } else {
                        Image(systemName: "plus.circle.fill")
                            .font(.title2)
                            .foregroundStyle(accent)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(saving.contains(station.id))
            .accessibilityLabel("Save \(station.displayName) to your stations")
        }
    }

    /// The Navidrome copy of a directory station, matched by stream address.
    private func savedStation(for station: DirectoryStation) -> InternetRadioStation? {
        let urls: Set<String> = [station.streamURLString, station.url.trimmingCharacters(in: .whitespacesAndNewlines)]
        return radio.stations.first { urls.contains($0.streamUrl.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    // MARK: Actions

    private func scheduleSearch(immediate: Bool) {
        searchTask?.cancel()
        let q = trimmedQuery
        guard !q.isEmpty else {
            results = []
            searching = false
            searchError = nil
            lastQuery = ""
            return
        }
        searchTask = Task {
            if !immediate {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
            }
            await search(q)
        }
    }

    private func search(_ q: String) async {
        searching = true
        searchError = nil
        defer { if trimmedQuery == q { searching = false } }
        do {
            let found = try await RadioDirectory.search(q)
            guard !Task.isCancelled, trimmedQuery == q else { return }
            results = found
            lastQuery = q
        } catch {
            guard !Task.isCancelled, trimmedQuery == q else { return }
            results = []
            searchError = "Couldn't reach the station directory: \(error.localizedDescription)"
        }
    }

    private func loadPopular() async {
        guard popular.isEmpty else { return }
        loadingPopular = true
        defer { loadingPopular = false }
        do {
            popular = try await RadioDirectory.popular()
            popularError = nil
        } catch {
            popularError = "Couldn't reach the station directory: \(error.localizedDescription)"
        }
        if radio.stations.isEmpty { await radio.refreshStations() }
    }

    private func save(_ station: DirectoryStation) async {
        saving.insert(station.id)
        defer { saving.remove(station.id) }
        saveError = nil
        do {
            try await radio.addStation(name: station.displayName,
                                       streamURL: station.streamURLString,
                                       homePage: station.homePageString)
            justSaved.insert(station.id)
        } catch {
            saveError = "Couldn't save \(station.displayName): \(error.localizedDescription) (Navidrome only lets admins add stations.)"
        }
    }
}
