import SwiftUI

struct DailyMixRail: View {
    let mixes: [DailyMix]
    var title: String = "Made for you"
    var isLoading: Bool = false
    var loadError: String? = nil
    var onRetry: (() -> Void)? = nil
    /// "Sent to You" hand-offs card, shown first when the inbox has songs.
    /// Card + count are passed as values so the rail redraws when they change.
    var inbox: HandoffInbox? = nil
    var inboxCard: DailyMix? = nil
    var inboxUnseen: Int = 0
    /// "You + Sam" daily mixtapes, after the inbox and before the regular mixes.
    var mixtapes: [Mixtape] = []

    /// Aura Home cover size — ~2.5 cards across a phone width.
    private let coverSize: CGFloat = 150

    private var hasCards: Bool {
        !mixes.isEmpty || inboxCard != nil || !mixtapes.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The chevron opens every card at once, as a grid of covers.
            if hasCards {
                NavigationLink {
                    MadeForYouGridView(title: title, mixes: mixes, inbox: inbox, mixtapes: mixtapes)
                } label: {
                    HomeSectionHeader(title: title, showsChevron: true)
                }
                .buttonStyle(.plain)
            } else {
                HomeSectionHeader(title: title, showsChevron: false)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    if let inbox, let card = inboxCard {
                        NavigationLink {
                            HandoffInboxView(inbox: inbox)
                        } label: {
                            HandoffInboxCard(card: card, unseen: inboxUnseen, coverSize: coverSize)
                        }
                        .buttonStyle(.plain)
                        .frame(width: coverSize, alignment: .topLeading)
                    }
                    ForEach(mixtapes) { tape in
                        NavigationLink {
                            DailyMixDetailView(mix: tape.card, savesAs: tape.playlistName)
                        } label: {
                            DailyMixCard(mix: tape.card, coverSize: coverSize)
                        }
                        .buttonStyle(.plain)
                        .frame(width: coverSize, alignment: .topLeading)
                    }
                    if mixes.isEmpty && isLoading {
                        ForEach(0..<4, id: \.self) { _ in
                            DailyMixPlaceholder(width: coverSize)
                        }
                    } else if mixes.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(loadError ?? "Couldn’t load Daily Mixes.")
                                .font(.caption)
                                .foregroundStyle(DromeTheme.muted)
                            if let onRetry {
                                Button("Retry", action: onRetry)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(DromeTheme.accent)
                            }
                        }
                        .frame(width: 220, alignment: .leading)
                    } else {
                        ForEach(CoverArtists.distinctLeads(mixes)) { mix in
                            NavigationLink {
                                DailyMixDetailView(mix: mix)
                            } label: {
                                DailyMixCard(mix: mix, coverSize: coverSize)
                            }
                            .buttonStyle(.plain)
                            .frame(width: coverSize, alignment: .topLeading)
                        }
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
        .onAppear {
            MixCoverTags.beginShelf(mixIds: mixes.map(\.id))
        }
        .onChange(of: mixes.map(\.id)) { _, ids in
            MixCoverTags.beginShelf(mixIds: ids)
        }
        // Pack songs can change under a stable mix id — refresh exclusive art claims.
        .onChange(of: mixes.map(\.contentSignature)) { _, _ in
            MixCoverTags.beginShelf(mixIds: mixes.map(\.id))
        }
    }
}

struct DailyMixCard: View {
    let mix: DailyMix
    var isPlaying: Bool = false
    var coverSize: CGFloat = 150
    /// Continue rail shows artist/daypart caption under the cover. Made for you
    /// keeps cover-only (title already lives on the editorial art).
    var showsSubtitle: Bool = false

    @EnvironmentObject private var session: AppSession

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                EditorialMixCover(
                    mix: mix,
                    size: coverSize,
                    cornerRadius: DromeTheme.Radius.md,
                    artworkURL: { session.artworkURL(id: $0, size: 800) })
                if isPlaying {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: coverSize, height: coverSize)
            .overlay {
                RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
            }
            if showsSubtitle, !mix.subtitle.isEmpty {
                Text(mix.subtitle)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .frame(width: coverSize, alignment: .leading)
            }
        }
        // A plain-style link only answers where something is drawn: without
        // this, a tap in the gap under the cover or its rounded corners missed.
        .contentShape(Rectangle())
        .hoverEffectDisabled()
        .accessibilityLabel(Text("\(mix.title), \(mix.subtitle)"))
    }
}

/// The "Sent to You" cover with a count of the songs not yet opened.
struct HandoffInboxCard: View {
    let card: DailyMix
    let unseen: Int
    var coverSize: CGFloat = 150

    var body: some View {
        DailyMixCard(mix: card, coverSize: coverSize)
            .overlay(alignment: .topTrailing) {
                if unseen > 0 {
                    Text("\(unseen)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .frame(minWidth: 22, minHeight: 22)
                        .background(DromeTheme.accent, in: Capsule())
                        .padding(6)
                        .accessibilityLabel("\(unseen) new")
                }
            }
    }
}

private struct DailyMixPlaceholder: View {
    var width: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                .fill(DromeTheme.elevated2)
                .frame(width: width, height: width)
            RoundedRectangle(cornerRadius: 3)
                .fill(DromeTheme.elevated2)
                .frame(width: 100, height: 12)
            RoundedRectangle(cornerRadius: 3)
                .fill(DromeTheme.elevated2)
                .frame(width: 80, height: 10)
        }
        .frame(width: width, alignment: .topLeading)
        .redacted(reason: .placeholder)
    }
}
