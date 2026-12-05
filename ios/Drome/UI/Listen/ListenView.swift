import SwiftUI

/// The "Listen" tab: podcasts, audiobooks and internet radio under one roof.
/// A pill switcher pinned under the nav bar picks the section; each section
/// keeps its own title and toolbar.
struct ListenView: View {
    enum Section: String, CaseIterable, Identifiable {
        case podcasts, books, radio

        var id: String { rawValue }

        var title: String {
            switch self {
            case .podcasts: return "Podcasts"
            case .books: return "Books"
            case .radio: return "Radio"
            }
        }

        var symbol: String {
            switch self {
            case .podcasts: return "mic.fill"
            case .books: return "book.closed.fill"
            case .radio: return "dot.radiowaves.left.and.right"
            }
        }
    }

    @EnvironmentObject private var podcastManager: PodcastManager
    @EnvironmentObject private var podcastPlayer: PodcastPlayer
    @Environment(\.dromeAccent) private var accent
    @AppStorage("listen.section") private var storedSection = Section.podcasts.rawValue

    private var section: Section {
        Section(rawValue: storedSection) ?? .podcasts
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

    private var switcher: some View {
        HStack(spacing: 8) {
            ForEach(Section.allCases) { item in
                let selected = item == section
                Button {
                    var txn = Transaction()
                    txn.disablesAnimations = true
                    withTransaction(txn) { storedSection = item.rawValue }
                } label: {
                    Label(item.title, systemImage: item.symbol)
                        .font(.subheadline.weight(.semibold))
                        .labelStyle(.titleAndIcon)
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .foregroundStyle(selected ? DromeTheme.contrastingInk(on: accent) : Color.white)
                        .background(
                            Capsule().fill(selected ? accent : Color.white.opacity(0.1)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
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
