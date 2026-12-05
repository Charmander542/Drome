import SwiftUI

/// Releases of one book from the companion's indexers / qBittorrent search,
/// ranked like Shelfmark (author match, format, seeders). Tap to download.
struct BookReleasesView: View {
    let book: BookMeta
    let kind: BookKind
    var onQueued: () -> Void = {}

    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent

    @State private var releases: [BookRelease] = []
    @State private var issues: [BookSearchIssue] = []
    @State private var loading = true
    @State private var loadError: String?
    @State private var pending: BookRelease?
    @State private var queuedIDs: Set<String> = []
    @State private var queueError: String?
    @State private var showAllDescription = false
    @State private var showWeakMatches = false

    var body: some View {
        List {
            Section {
                header
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
            }

            if let queueError {
                Section {
                    Text(queueError).font(.footnote).foregroundStyle(.red)
                }
            }

            if loading {
                Section {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Searching your indexers and qBittorrent…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .listRowBackground(Color.clear)
                }
            } else if let loadError {
                Section {
                    Text(loadError).font(.footnote).foregroundStyle(.red)
                    Button("Try Again") { Task { await load() } }
                }
            } else if releases.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No \(kind == .audiobook ? "audiobook" : "EPUB") releases found.")
                            .font(.subheadline.weight(.semibold))
                        Text("Try the other format, or add more search plugins / indexers.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                issuesSection
            } else {
                let strong = releases.filter { $0.authorMatch && !$0.pack }
                let rest = releases.filter { !($0.authorMatch && !$0.pack) }
                if !strong.isEmpty {
                    Section("Best matches") {
                        ForEach(strong) { releaseRow($0) }
                    }
                }
                if !rest.isEmpty {
                    Section {
                        if strong.isEmpty || showWeakMatches {
                            ForEach(rest) { releaseRow($0) }
                        } else {
                            Button("Show \(rest.count) more (author not named, or packs)") {
                                showWeakMatches = true
                            }
                        }
                    } header: {
                        Text(strong.isEmpty ? "Releases" : "Other releases")
                    }
                }
                issuesSection
            }
        }
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .navigationTitle(kind == .audiobook ? "Audiobook Releases" : "EPUB Releases")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .confirmationDialog(
            "Download with qBittorrent?",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible,
            presenting: pending
        ) { release in
            Button("Download \(release.sizeText)") { queue(release) }
            Button("Cancel", role: .cancel) {}
        } message: { release in
            Text("\(release.title)\n\(release.indexer.isEmpty ? release.source : release.indexer)")
        }
    }

    @ViewBuilder
    private var issuesSection: some View {
        if !issues.isEmpty {
            Section("Sources with problems") {
                ForEach(issues, id: \.self) { issue in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(issue.source).font(.caption.weight(.semibold))
                        Text(issue.error).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                BookCover(url: book.coverURL)
                    .frame(width: 92, height: 138)
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 6)
                VStack(alignment: .leading, spacing: 4) {
                    Text(book.title)
                        .font(.title3.weight(.bold))
                        .lineLimit(4)
                    if let subtitle = book.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Text(book.displayAuthor)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    if let series = book.seriesLine {
                        Text(series).font(.caption).foregroundStyle(DromeTheme.muted)
                    }
                    if let year = book.year, year > 0 {
                        Text(String(year)).font(.caption).foregroundStyle(DromeTheme.muted)
                    }
                    if book.owns(kind) {
                        Label("Already in your library", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                            .padding(.top, 2)
                    }
                }
            }
            if let description = book.description, !description.isEmpty {
                Text(description)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(showAllDescription ? nil : 4)
                    .onTapGesture { showAllDescription.toggle() }
            }
        }
        .padding(.horizontal, DromeTheme.Space.screen)
    }

    private func releaseRow(_ release: BookRelease) -> some View {
        let queued = queuedIDs.contains(release.id)
        return Button {
            if !queued { pending = release }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(release.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 8) {
                    if let format = release.format, !format.isEmpty {
                        Chip(text: format.uppercased(), tint: accent, filled: true)
                    }
                    Chip(text: release.sizeText, tint: .secondary)
                    if release.seeders >= 0 {
                        Label(release.seedersText, systemImage: "arrow.up")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(release.seeders == 0 ? Color.red : Color.green)
                    }
                    if release.authorMatch {
                        Image(systemName: "person.crop.circle.badge.checkmark")
                            .font(.caption)
                            .foregroundStyle(accent)
                            .accessibilityLabel("Author matches")
                    }
                    if release.pack { Chip(text: "PACK", tint: .orange) }
                    if let lang = release.language, !lang.isEmpty { Chip(text: lang.uppercased(), tint: .orange) }
                    Spacer(minLength: 0)
                    if queued {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(accent)
                    }
                }
                Text(release.indexer.isEmpty ? release.source : "\(release.indexer) · \(release.source)")
                    .font(.caption2)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .disabled(queued)
    }

    private func load() async {
        guard let client = session.wishlist else {
            loadError = "No companion server configured."
            loading = false
            return
        }
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            let response = try await client.bookReleases(for: book, kind: kind)
            releases = response.releases
            issues = response.issues
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func queue(_ release: BookRelease) {
        guard let client = session.wishlist else { return }
        queueError = nil
        Task {
            do {
                _ = try await client.downloadBook(book, kind: kind, releaseId: release.id)
                queuedIDs.insert(release.id)
                onQueued()
            } catch {
                queueError = error.localizedDescription
            }
        }
    }
}

private struct Chip: View {
    let text: String
    let tint: Color
    var filled = false

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(filled ? DromeTheme.contrastingInk(on: tint) : tint)
            .background(
                Capsule().fill(filled ? tint : tint.opacity(0.15)))
    }
}
