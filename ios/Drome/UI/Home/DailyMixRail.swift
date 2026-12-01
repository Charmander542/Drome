import SwiftUI

struct DailyMixRail: View {
    let mixes: [DailyMix]
    var title: String = "Made for you"
    var subtitle: String = "Time of day and Daily Mixes from your listening."
    var isLoading: Bool = false
    var loadError: String? = nil
    var onRetry: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(DromeTheme.headlineFont)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: DromeTheme.Space.rail) {
                    if mixes.isEmpty && isLoading {
                        ForEach(0..<4, id: \.self) { _ in
                            DailyMixPlaceholder()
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
                                DailyMixCard(mix: mix)
                            }
                            .buttonStyle(.plain)
                            .frame(width: 148, alignment: .topLeading)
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

    @EnvironmentObject private var session: AppSession

    private var isNumberedDaily: Bool {
        mix.id.hasPrefix("daily-") || mix.title.hasPrefix("Daily Mix")
    }

    private var collageIDs: [String] {
        if !mix.coverArtIds.isEmpty { return Array(mix.coverArtIds.prefix(4)) }
        return mix.songs.prefix(4).compactMap { $0.coverArt ?? $0.albumId ?? $0.id }
    }

    /// Bottom-left mark — number for Daily Mix packs, short stamp for daypart / New Picks.
    private var coverMark: String {
        if isNumberedDaily { return "\(max(mix.index, 1))" }
        if mix.id.hasPrefix("mfy.daypart.") {
            switch String(mix.id.dropFirst("mfy.daypart.".count)) {
            case "morning": return "AM"
            case "afternoon": return "PM"
            case "evening": return "Eve"
            default: return "Late"
            }
        }
        if mix.id == "mfy.newpicks" || mix.id == "mfy.discovery" { return "New" }
        return "Mix"
    }

    private var markFontSize: CGFloat {
        // Short stamps read closer to the Daily Mix index weight.
        isNumberedDaily ? 42 : (coverMark.count <= 2 ? 36 : 30)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                collageArt
                if isPlaying {
                    ProgressView().tint(.white)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
            }

            Text(mix.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(mix.subtitle)
                .font(.caption)
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(1)
        }
        .hoverEffectDisabled()
    }

    /// Same collage + mix-color wash for every Made for you card.
    private var collageArt: some View {
        ZStack {
            collage
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            LinearGradient(
                colors: [
                    Color(hex: mix.colors.first ?? "#2A9D8F").opacity(0.15),
                    Color(hex: mix.colors.last ?? "#1D3557").opacity(0.55)
                ],
                startPoint: .top,
                endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .allowsHitTesting(false)
            VStack {
                Spacer()
                HStack(alignment: .bottom) {
                    Text(coverMark)
                        .font(.system(size: markFontSize, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer(minLength: 0)
                }
                .padding(10)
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
                // External http(s) covers (e.g. New Picks / Deezer) when not a Navidrome id.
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
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(DromeTheme.elevated2)
                .aspectRatio(1, contentMode: .fit)
            RoundedRectangle(cornerRadius: 3)
                .fill(DromeTheme.elevated2)
                .frame(width: 100, height: 12)
            RoundedRectangle(cornerRadius: 3)
                .fill(DromeTheme.elevated2)
                .frame(width: 80, height: 10)
        }
        .frame(width: 148, alignment: .topLeading)
        .redacted(reason: .placeholder)
    }
}
