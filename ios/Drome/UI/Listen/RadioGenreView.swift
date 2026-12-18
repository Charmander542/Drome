#if os(iOS) || os(macOS)
import SwiftUI

/// One genre's stations: the listener's country first, then everywhere,
/// most played first. Opened from Radio → Browse by genre.
struct RadioGenreView: View {
    let genre: RadioCatalog.Genre
    @ObservedObject var library: RadioLibrary

    @EnvironmentObject private var radio: RadioPlayer
    @State private var result: RadioDiscovery.GenreResult?
    @State private var loading = false
    @State private var failed = false

    /// Fewer local stations than this isn't worth its own list.
    private let localMinimum = 3

    var body: some View {
        let index = RadioCatalog.Index(library.yours(server: radio.stations))
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if failed {
                    RadioNotice(
                        text: result == nil
                            ? "Couldn't load \(genre.title.lowercased()) stations."
                            : "Couldn't refresh this list.",
                        actionTitle: "Try again"
                    ) {
                        Task { await load(force: true) }
                    }
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, DromeTheme.Space.lg)
                }
                if let result {
                    let showsLocal = result.local.count >= localMinimum
                    if showsLocal {
                        section(localTitle, result.local, index: index)
                    }
                    section(showsLocal ? "Everywhere" : "Most played",
                            showsLocal ? result.world : result.local + result.world,
                            index: index)
                    RadioDirectoryCredit()
                } else if !failed {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 80)
                }
            }
            .padding(.bottom, DromeTheme.Space.xl)
        }
        .background(DromeTheme.background)
        .navigationTitle(genre.title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load(force: true) }
        .task { await load(force: false) }
    }

    private var localTitle: String {
        let code = RadioDiscovery.homeCountry
        return RadioCatalog.countryLabel(code: code, name: code.flatMap(RadioDiscovery.countryName))
    }

    @ViewBuilder
    private func section(_ title: String, _ stations: [RadioStationInfo], index: RadioCatalog.Index) -> some View {
        if !stations.isEmpty {
            VStack(alignment: .leading, spacing: DromeTheme.Space.sm) {
                RadioSectionHeader(title: title)
                    .padding(.bottom, DromeTheme.Space.xs)
                ForEach(stations) { station in
                    RadioStationRow(
                        station: station,
                        subtitle: RadioDiscovery.subtitle(for: station),
                        isSaved: index.contains(station),
                        onSave: { library.save(station) })
                    .padding(.leading, DromeTheme.Space.screen)
                    .padding(.trailing, DromeTheme.Space.sm)
                }
            }
            .padding(.top, DromeTheme.Space.lg)
        }
    }

    private func load(force: Bool) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if let found = await RadioDiscovery.shared.genre(genre, force: force) {
            result = found
            failed = false
        } else {
            failed = true
        }
    }
}
#endif
