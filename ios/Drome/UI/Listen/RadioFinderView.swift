import SwiftUI

/// Search the Radio Browser directory, or add a station by its stream
/// address. The Radio page's one way into search (toolbar magnifying glass);
/// adding by URL lives here too, so there's one form for it.
struct RadioFinderView: View {
    @ObservedObject var library: RadioLibrary

    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dromeAccent) private var accent

    @State private var query = ""
    @State private var results: [RadioStationInfo] = []
    @State private var searching = false
    @State private var failed = false
    @State private var lastQuery = ""
    @State private var searchTask: Task<Void, Never>?
    @State private var adding: AddRequest?
    @State private var message: RadioMessage?

    private struct AddRequest: Identifiable {
        let id = UUID()
        let stream: String
    }

    private static let suggestions = ["KEXP", "BBC", "Jazz", "Lo-fi", "Paris", "Public radio"]

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A pasted stream address: offer to add it instead of searching names.
    private var pastedStream: String? {
        RadioCatalog.webAddress(trimmedQuery)
    }

    var body: some View {
        let index = RadioCatalog.Index(library.yours(server: radio.stations))
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let message {
                    RadioNotice(text: message.text, tone: message.tone)
                        .padding(.horizontal, DromeTheme.Space.screen)
                        .padding(.top, DromeTheme.Space.md)
                }
                if trimmedQuery.isEmpty {
                    emptyState
                } else if let pastedStream {
                    addRow(title: "Add this stream", detail: pastedStream, stream: pastedStream)
                        .padding(.horizontal, DromeTheme.Space.screen)
                        .padding(.top, DromeTheme.Space.md)
                } else {
                    resultList(index)
                }
            }
            .padding(.bottom, DromeTheme.Space.xl)
        }
        .scrollDismissesKeyboard(.immediately)
        .background(DromeTheme.background)
        .navigationTitle("Search Stations")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Station, genre or city")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onSubmit(of: .search) { scheduleSearch(immediate: true) }
        .onChange(of: query) { _, _ in scheduleSearch(immediate: false) }
        .onDisappear { searchTask?.cancel() }
        .sheet(item: $adding) { request in
            AddRadioStationSheet(library: library, initialStream: request.stream) { show($0) }
                .presentationDetents([.medium, .large])
        }
    }

    // MARK: Empty

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.lg) {
            Text("Find a station by name, genre or city.")
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
            ChipFlowLayout(spacing: DromeTheme.Space.sm) {
                ForEach(Self.suggestions, id: \.self) { suggestion in
                    Button {
                        query = suggestion
                        scheduleSearch(immediate: true)
                    } label: {
                        Text(suggestion)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.white.opacity(0.1)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            Divider().overlay(DromeTheme.divider)
            addRow(title: "Add a station by its stream URL",
                   detail: "For streams the directory doesn't have", stream: "")
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, DromeTheme.Space.lg)
    }

    private func addRow(title: String, detail: String, stream: String) -> some View {
        Button {
            adding = AddRequest(stream: stream)
        } label: {
            HStack(spacing: DromeTheme.Space.md) {
                Image(systemName: "link.badge.plus")
                    .font(.title3)
                    .foregroundStyle(accent)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous)
                        .fill(DromeTheme.elevated))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(detail)
                        .font(DromeTheme.captionFont)
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(DromeTheme.muted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Results

    @ViewBuilder
    private func resultList(_ index: RadioCatalog.Index) -> some View {
        if failed && results.isEmpty {
            RadioNotice(text: "Couldn't reach the station directory.", actionTitle: "Try again") {
                scheduleSearch(immediate: true)
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.top, DromeTheme.Space.lg)
        } else if results.isEmpty {
            if searching || lastQuery != trimmedQuery {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
            } else {
                Text("No stations found for “\(lastQuery)”.")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, DromeTheme.Space.lg)
            }
        } else {
            VStack(alignment: .leading, spacing: DromeTheme.Space.sm) {
                ForEach(results) { station in
                    RadioStationRow(
                        station: station,
                        subtitle: RadioDiscovery.subtitle(for: station),
                        isSaved: index.contains(station),
                        onSave: { library.save(station) })
                    .padding(.leading, DromeTheme.Space.screen)
                    .padding(.trailing, DromeTheme.Space.sm)
                }
                RadioDirectoryCredit()
            }
            .padding(.top, DromeTheme.Space.md)
            .opacity(searching ? 0.6 : 1)
        }
    }

    // MARK: Actions

    private func show(_ new: RadioMessage?) {
        withAnimation { message = new }
        guard let new else { return }
        Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if message == new { withAnimation { message = nil } }
        }
    }

    private func scheduleSearch(immediate: Bool) {
        searchTask?.cancel()
        let q = trimmedQuery
        guard !q.isEmpty, RadioCatalog.webAddress(q) == nil else {
            results = []
            searching = false
            failed = false
            lastQuery = q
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
        failed = false
        defer { if trimmedQuery == q { searching = false } }
        do {
            let found = try await RadioDirectory.search(q)
            guard !Task.isCancelled, trimmedQuery == q else { return }
            results = RadioCatalog.dedupe(found.map(\.info))
            lastQuery = q
        } catch {
            guard !Task.isCancelled, trimmedQuery == q else { return }
            results = []
            failed = true
            lastQuery = q
        }
    }
}
