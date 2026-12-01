import SwiftUI

struct DailyMixRail: View {
    let mixes: [DailyMix]
    var title: String = "Made for you"
    var subtitle: String = "Time of day and Daily Mixes from your listening."
    var isLoading: Bool = false
    var loadError: String? = nil
    var onRetry: (() -> Void)? = nil

    /// Aura Home cover size — ~2.5 cards across a phone width.
    private let coverSize: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(DromeTheme.headlineFont)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
            }
            .padding(.horizontal, DromeTheme.Space.screen)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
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
                        ForEach(mixes) { mix in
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
        }
    }
}

struct DailyMixCard: View {
    let mix: DailyMix
    var isPlaying: Bool = false
    var coverSize: CGFloat = 150

    @EnvironmentObject private var session: AppSession

    private var isNumberedDaily: Bool {
        mix.id.hasPrefix("daily-") || mix.title.hasPrefix("Daily Mix")
    }

    private var generatedNature: GeneratedCoverView.Nature? {
        guard !isNumberedDaily else { return nil }
        return GeneratedCoverView.nature(for: mix)
    }

    private var collageIDs: [String] {
        if !mix.coverArtIds.isEmpty { return Array(mix.coverArtIds.prefix(4)) }
        return mix.songs.prefix(4).compactMap { $0.coverArt ?? $0.albumId ?? $0.id }
    }

    /// Bottom-left mark for numbered Daily Mix packs only.
    private var coverMark: String? {
        guard isNumberedDaily else { return nil }
        return "\(max(mix.index, 1))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                if let nature = generatedNature {
                    // Aura templated covers for daypart / New Picks — name is on the art.
                    GeneratedCoverView(
                        nature: nature,
                        size: coverSize,
                        cornerRadius: DromeTheme.Radius.md)
                } else {
                    collageArt
                }
                if isPlaying {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: coverSize, height: coverSize)
            .overlay {
                RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
            }

            // Templated covers already print the title — caption only for Daily Mix packs.
            if isNumberedDaily {
                Text(mix.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(mix.subtitle)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
        }
        .hoverEffectDisabled()
        .accessibilityLabel(Text("\(mix.title), \(mix.subtitle)"))
    }

    /// Classic collage + mix-color wash + index (Aura / Spotify Daily Mix feel).
    private var collageArt: some View {
        ZStack {
            collage
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
            LinearGradient(
                colors: [
                    Color(hex: mix.colors.first ?? "#2A9D8F").opacity(0.15),
                    Color(hex: mix.colors.last ?? "#1D3557").opacity(0.55)
                ],
                startPoint: .top,
                endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                .allowsHitTesting(false)
            if let coverMark {
                VStack {
                    Spacer()
                    HStack(alignment: .bottom) {
                        Text(coverMark)
                            .font(.system(size: 42, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                }
            }
        }
    }

    private var collage: some View {
        let ids = collageIDs
        return VStack(spacing: 1) {
            HStack(spacing: 1) {
                tile(ids, 0)
                tile(ids, 1)
            }
            HStack(spacing: 1) {
                tile(ids, 2)
                tile(ids, 3)
            }
        }
    }

    @ViewBuilder
    private func tile(_ ids: [String], _ index: Int) -> some View {
        let id = index < ids.count ? ids[index] : ids.first
        Group {
            if let id, !id.isEmpty {
                if id.hasPrefix("http://") || id.hasPrefix("https://") {
                    RemoteImage(url: URL(string: id), placeholderSymbol: "music.note")
                } else {
                    RemoteImage(
                        url: session.artworkURL(id: id, size: 200),
                        placeholderSymbol: "music.note")
                }
            } else {
                Color(DromeTheme.elevated2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
