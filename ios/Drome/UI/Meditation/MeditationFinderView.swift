import SwiftUI

/// Search your meditation library: packs and sessions by title, teacher or
/// genre. Pushed from Listen → Meditate, like Find Books and Find Stations.
struct MeditationFinderView: View {
    @EnvironmentObject private var library: MeditationLibrary
    @Environment(\.dromeAccent) private var accent
    @State private var query = ""

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        List {
            if trimmedQuery.isEmpty {
                browseSections
            } else {
                resultSections
            }
        }
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .navigationTitle("Find Meditations")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Sleep, breathing, a teacher…")
        .autocorrectionDisabled()
        .onAppear { library.refreshIfNeeded() }
    }

    // MARK: Browse (no query)

    /// Topics that actually match something in your library.
    private var topics: [String] {
        var seen = Set<String>()
        var out: [String] = []
        let starters = ["Sleep", "Breathing", "Focus", "Anxiety", "Stress", "Body Scan", "Morning", "Kindness"]
        let genres = library.packs.compactMap(\.genre)
            .flatMap { $0.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) } }
        for topic in starters + genres where !topic.isEmpty {
            let key = topic.lowercased()
            guard !seen.contains(key), !library.search(topic).isEmpty else { continue }
            seen.insert(key)
            out.append(topic)
        }
        return Array(out.prefix(12))
    }

    @ViewBuilder
    private var browseSections: some View {
        let topics = topics
        if !topics.isEmpty {
            Section("Topics") {
                FlowChips(items: topics, tint: accent) { query = $0 }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
            }
        }
        if library.packs.isEmpty {
            Section {
                if library.isRefreshing {
                    HStack { Spacer(); ProgressView(); Spacer() }
                        .listRowBackground(Color.clear)
                } else {
                    Text("No meditations in your library yet. Add a Navidrome library named “Meditation” or “Sleep”.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Section("All Packs") {
                ForEach(library.packs) { packRow($0) }
            }
        }
    }

    // MARK: Results

    @ViewBuilder
    private var resultSections: some View {
        let results = library.search(trimmedQuery)
        if results.isEmpty {
            Section {
                Text("Nothing matches “\(trimmedQuery)”.")
                    .foregroundStyle(.secondary)
            }
        } else {
            if !results.packs.isEmpty {
                Section("Packs") {
                    ForEach(results.packs) { packRow($0) }
                }
            }
            if !results.sessions.isEmpty {
                Section("Sessions") {
                    ForEach(results.sessions) { SessionRow(session: $0, showPack: true) }
                }
            }
        }
    }

    private func packRow(_ pack: MeditationPack) -> some View {
        NavigationLink {
            MeditationPackView(pack: pack)
        } label: {
            HStack(spacing: 12) {
                MeditationArtwork(pack: pack, cornerRadius: 10, pixelSize: 200)
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(pack.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    Text(packDetail(pack))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private func packDetail(_ pack: MeditationPack) -> String {
        var parts: [String] = []
        if let teacher = pack.displayTeacher { parts.append(teacher) }
        let count = library.sessionsByPack[pack.id]?.count ?? pack.trackCount ?? 0
        if count > 1 { parts.append("\(count) sessions") }
        if let duration = pack.duration, duration > 0 {
            parts.append(MeditationFormat.minutes(TimeInterval(duration)))
        }
        if pack.isSleep { parts.append("Sleep") }
        return parts.joined(separator: " · ")
    }
}

/// Wrapping row of tappable topic capsules.
private struct FlowChips: View {
    let items: [String]
    let tint: Color
    let onTap: (String) -> Void

    var body: some View {
        ChipFlowLayout(spacing: 8) {
            ForEach(items, id: \.self) { item in
                Button { onTap(item) } label: {
                    Text(item)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(tint.opacity(0.16)))
                        .foregroundStyle(tint)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct ChipFlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
