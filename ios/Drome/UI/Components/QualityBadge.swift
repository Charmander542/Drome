import SwiftUI

/// Compact quality chip (FLAC / MP3 / Cached) — TIDAL-style, not Apple pill clusters.
struct QualityBadge: View {
    enum Kind: Equatable {
        case lossless
        case compressed
        case cached
        case custom(String)

        var label: String {
            switch self {
            case .lossless: return "LOSSLESS"
            case .compressed: return "MP3"
            case .cached: return "CACHED"
            case .custom(let s): return s.uppercased()
            }
        }

        var tint: Color {
            switch self {
            case .lossless: return Color(red: 0.92, green: 0.78, blue: 0.35)
            case .compressed: return DromeTheme.muted
            case .cached: return DromeTheme.accent
            case .custom: return DromeTheme.accent
            }
        }
    }

    let kind: Kind
    var compact: Bool = false

    /// 8/9pt at the default size; grows with Dynamic Type instead of staying a speck at AX5.
    @ScaledMetric(relativeTo: .caption2) private var compactSize: CGFloat = 8
    @ScaledMetric(relativeTo: .caption2) private var regularSize: CGFloat = 9
    @ScaledMetric(relativeTo: .caption2) private var compactPadH: CGFloat = 5
    @ScaledMetric(relativeTo: .caption2) private var regularPadH: CGFloat = 7
    @ScaledMetric(relativeTo: .caption2) private var compactPadV: CGFloat = 2
    @ScaledMetric(relativeTo: .caption2) private var regularPadV: CGFloat = 3

    var body: some View {
        Text(kind.label)
            .font(.system(size: compact ? compactSize : regularSize, weight: .bold, design: .default))
            .tracking(0.6)
            .foregroundStyle(kind.tint)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, compact ? compactPadH : regularPadH)
            .padding(.vertical, compact ? compactPadV : regularPadV)
            .background(kind.tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .accessibilityLabel(kind.label)
    }

    /// Map a Now Playing / song quality string into a badge kind.
    static func kind(from badge: String?) -> Kind? {
        guard let badge, !badge.isEmpty else { return nil }
        let upper = badge.uppercased()
        if upper.contains("FLAC") || upper.contains("ALAC") || upper.contains("WAV")
            || upper.contains("AIFF") || upper.contains("LOSSLESS") {
            return .lossless
        }
        if upper.contains("CACH") || upper.contains("OFFLINE") {
            return .cached
        }
        if upper.contains("MP3") || upper.contains("AAC") || upper.contains("OPUS")
            || upper.contains("OGG") || upper.contains("KBPS") {
            return .compressed
        }
        let short = badge.split(separator: "·").first.map(String.init)?.trimmingCharacters(in: .whitespaces)
        return .custom(short ?? badge)
    }
}
