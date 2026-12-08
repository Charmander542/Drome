import SwiftUI

/// The "Listen" tab: podcasts, audiobooks and internet radio under one roof.
/// A pill switcher pinned under the nav bar picks the section; each section
/// keeps its own title and toolbar.
struct ListenView: View {
    enum Section: String, CaseIterable, Identifiable {
        case podcasts, books, meditate, radio

        var id: String { rawValue }

        var title: String {
            switch self {
            case .podcasts: return "Podcasts"
            case .books: return "Books"
            case .meditate: return "Meditate"
            case .radio: return "Radio"
            }
        }

        var symbol: String {
            switch self {
            case .podcasts: return "mic.fill"
            case .books: return "book.closed.fill"
            case .meditate: return "leaf.fill"
            case .radio: return "dot.radiowaves.left.and.right"
            }
        }
    }

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var podcastManager: PodcastManager
    @EnvironmentObject private var podcastPlayer: PodcastPlayer
    @Environment(\.dromeAccent) private var accent
    @AppStorage("listen.section") private var storedSection = Section.podcasts.rawValue

    /// Books come from the companion (wishlist) server, so the section is
    /// hidden without one.
    private var sections: [Section] {
        session.account.wishlistURL == nil
            ? Section.allCases.filter { $0 != .books }
            : Section.allCases
    }

    private var section: Section {
        let stored = Section(rawValue: storedSection) ?? .podcasts
        return sections.contains(stored) ? stored : .podcasts
    }

    var body: some View {
        Group {
            switch section {
            case .podcasts:
                PodcastsView()
                    .environmentObject(podcastManager)
                    .environmentObject(podcastPlayer)
            case .books:
                AudiobooksView()
            case .meditate:
                MeditationsView()
            case .radio:
                RadioView()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            switcher
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeOpenListenSection)) { note in
            if let raw = note.object as? String, Section(rawValue: raw) != nil {
                storedSection = raw
            }
        }
    }

    /// The selected section shows its icon and name; the others shrink to
    /// icon-only circles, so all four fit on the narrowest phone.
    private var switcher: some View {
        HStack(spacing: 8) {
            ForEach(sections) { item in
                let selected = item == section
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                        storedSection = item.rawValue
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.symbol)
                            .font(.subheadline.weight(.semibold))
                        if selected {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize()
                                .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .leading)))
                        }
                    }
                    .frame(minWidth: 20)
                    .padding(.horizontal, selected ? 14 : 11)
                    .frame(height: 38)
                    .foregroundStyle(selected ? DromeTheme.contrastingInk(on: accent) : Color.white)
                    .background(Capsule().fill(selected ? accent : Color.white.opacity(0.1)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("drome.listen.\(item.rawValue)")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.vertical, 8)
        .background(DromeTheme.background.opacity(0.96))
    }
}

extension Notification.Name {
    /// object: `ListenView.Section.rawValue`
    static let dromeOpenListenSection = Notification.Name("drome.openListenSection")
}
