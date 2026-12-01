import SwiftUI

/// Procedurally-generated cover art for Made for you cards without collage art —
/// daypart mixes and New Picks. Adapted from Aura `GeneratedCoverView` (GPL-3.0 — see NOTICE).

struct GeneratedCoverView: View {
    enum Nature: Hashable {
        case genre(String)          // genre name, e.g. "Rock"
        case daypart(String)        // "morning" | "afternoon" | "evening" | "night"
        case mood(String)           // Mood.rawValue, e.g. "chill"
        case retrospective(String)  // period label, e.g. "2026" or "June 2026"
        case discovery              // New Picks / Fresh Finds
    }

    /// Map a Made for you mix id to a generated cover when it isn't a numbered Daily Mix.
    static func nature(for mix: DailyMix) -> Nature? {
        let id = mix.id
        if id.hasPrefix("mfy.daypart.") {
            return .daypart(String(id.dropFirst("mfy.daypart.".count)))
        }
        if id == "mfy.newpicks" || id == "mfy.discovery" {
            return .discovery
        }
        if id.hasPrefix("mfy.vibe.") {
            return .mood(String(id.dropFirst("mfy.vibe.".count)))
        }
        if id.hasPrefix("mfy.genre.") {
            return .genre(String(id.dropFirst("mfy.genre.".count)))
        }
        return nil
    }

    let nature: Nature
    var size: CGFloat = 160
    var cornerRadius: CGFloat = 12

    var body: some View {
        ZStack {
            // Base gradient keyed to the content nature.
            LinearGradient(colors: palette, startPoint: .topLeading, endPoint: .bottomTrailing)

            // Large decorative glyph bleeding off the top-right corner.
            Image(systemName: icon)
                .font(.system(size: size * 0.62, weight: .semibold))
                .foregroundStyle(.white.opacity(0.22))
                .rotationEffect(.degrees(-12))
                .offset(x: size * 0.22, y: -size * 0.20)
                .shadow(color: .black.opacity(0.15), radius: 4, y: 2)

            // Legibility scrim at the bottom for the label.
            LinearGradient(
                colors: [.clear, .black.opacity(0.35)],
                startPoint: .center, endPoint: .bottom
            )

            // Foreground label (hidden on very small thumbnails where it'd be noise).
            if size >= 70 {
                VStack(alignment: .leading, spacing: 2) {
                    Spacer()
                    if let kicker {
                        Text(kicker.uppercased())
                            .font(.system(size: max(size * 0.07, 9), weight: .heavy))
                            .foregroundStyle(.white.opacity(0.7))
                            .tracking(1)
                    }
                    Text(label)
                        .font(.system(size: max(size * 0.13, 14), weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(size * 0.09)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }

    // MARK: - Template resolution

    private var label: String {
        switch nature {
        case .genre(let g): return g
        case .daypart(let d): return Self.daypartTitle(d)
        case .mood(let m): return Self.moodTitle(m)
        case .retrospective(let period): return period
        case .discovery: return String(localized: "New Picks")
        }
    }

    private var kicker: String? {
        switch nature {
        case .genre: return String(localized: "Genre Mix")
        case .daypart: return String(localized: "For Right Now")
        case .mood: return String(localized: "Mood")
        case .retrospective: return String(localized: "Your Wrapped")
        case .discovery: return String(localized: "For You")
        }
    }

    private var icon: String {
        switch nature {
        case .genre(let g): return Self.genreIcon(g)
        case .daypart(let d): return Self.daypartIcon(d)
        case .mood(let m): return Self.moodIcon(m)
        case .retrospective: return "sparkles"
        case .discovery: return "sparkles"
        }
    }

    private var palette: [Color] { Self.previewPalette(for: nature) }

    /// Shared with page tint when the mix has no cover-art id yet.
    static func previewPalette(for nature: Nature) -> [Color] {
        switch nature {
        case .genre(let g): return genrePalette(g)
        case .daypart(let d): return daypartPalette(d)
        case .mood(let m): return moodPalette(m)
        case .retrospective: return [Color(hue: 0.78, saturation: 0.75, brightness: 0.85),
                                     Color(hue: 0.92, saturation: 0.80, brightness: 0.80),
                                     Color(hue: 0.05, saturation: 0.85, brightness: 0.90)]
        case .discovery:
            return [Color(hex: "#2A9D8F"), Color(hex: "#1D3557")]
        }
    }

    // MARK: - Genre (derived from a stable hash so a genre's colour never changes)

    /// Process-stable hash (Swift's `hashValue` is randomised per launch).
    static func stableHash(_ s: String) -> Int {
        var h = 5381
        for b in s.lowercased().utf8 { h = ((h &* 33) &+ Int(b)) & 0x7fffffff }
        return h
    }

    /// A stable two-stop gradient derived from any string seed. Shared by genre
    /// mixes and the generic missing-art placeholder so a given name always maps
    /// to the same colours.
    static func hashedPalette(_ seed: String) -> [Color] {
        let hue = Double(stableHash(seed) % 360) / 360.0
        return [
            Color(hue: hue, saturation: 0.72, brightness: 0.82),
            Color(hue: (hue + 0.09).truncatingRemainder(dividingBy: 1), saturation: 0.85, brightness: 0.62)
        ]
    }

    private static func genrePalette(_ genre: String) -> [Color] { hashedPalette(genre) }

    private static func genreIcon(_ genre: String) -> String {
        let g = genre.lowercased()
        let map: [(String, String)] = [
            ("rock", "guitars"), ("metal", "guitars"), ("punk", "guitars"),
            ("classic", "pianokeys"), ("piano", "pianokeys"), ("jazz", "pianokeys"),
            ("hip", "music.mic"), ("rap", "music.mic"), ("r&b", "music.mic"), ("soul", "music.mic"),
            ("electro", "waveform"), ("house", "waveform"), ("techno", "waveform"),
            ("dance", "waveform"), ("edm", "waveform"), ("trance", "waveform"),
            ("acoustic", "guitars"), ("folk", "guitars"), ("country", "guitars"),
            ("ambient", "waveform.path"), ("lo-fi", "waveform.path"), ("lofi", "waveform.path"),
            ("pop", "star.fill")
        ]
        return map.first(where: { g.contains($0.0) })?.1 ?? "music.note"
    }

    // MARK: - Daypart

    private static func daypartTitle(_ d: String) -> String {
        switch d {
        case "morning": return String(localized: "Morning Mix")
        case "afternoon": return String(localized: "Afternoon Mix")
        case "evening": return String(localized: "Evening Mix")
        default: return String(localized: "Late Night Mix")
        }
    }

    private static func daypartIcon(_ d: String) -> String {
        switch d {
        case "morning": return "sunrise.fill"
        case "afternoon": return "sun.max.fill"
        case "evening": return "sunset.fill"
        default: return "moon.stars.fill"
        }
    }

    private static func daypartPalette(_ d: String) -> [Color] {
        switch d {
        case "morning":   return [Color(hue: 0.09, saturation: 0.55, brightness: 0.98),
                                  Color(hue: 0.03, saturation: 0.70, brightness: 0.85)]
        case "afternoon": return [Color(hue: 0.55, saturation: 0.65, brightness: 0.95),
                                  Color(hue: 0.50, saturation: 0.80, brightness: 0.70)]
        case "evening":   return [Color(hue: 0.92, saturation: 0.55, brightness: 0.80),
                                  Color(hue: 0.78, saturation: 0.70, brightness: 0.55)]
        default:          return [Color(hue: 0.66, saturation: 0.70, brightness: 0.45),
                                  Color(hue: 0.70, saturation: 0.85, brightness: 0.22)]
        }
    }

    // MARK: - Mood

    private static func moodTitle(_ m: String) -> String {
        switch m {
        case "chill": return String(localized: "Chill Mix")
        case "focus": return String(localized: "Focus Mix")
        case "feel_good": return String(localized: "Feel Good Mix")
        default: return String(localized: "Energy Mix")
        }
    }

    private static func moodIcon(_ m: String) -> String {
        switch m {
        case "chill": return "leaf.fill"
        case "focus": return "scope"
        case "feel_good": return "face.smiling.fill"
        default: return "bolt.fill"
        }
    }

    private static func moodPalette(_ m: String) -> [Color] {
        switch m {
        case "chill":     return [Color(hue: 0.48, saturation: 0.55, brightness: 0.80),
                                  Color(hue: 0.55, saturation: 0.70, brightness: 0.55)]
        case "focus":     return [Color(hue: 0.62, saturation: 0.55, brightness: 0.78),
                                  Color(hue: 0.66, saturation: 0.75, brightness: 0.45)]
        case "feel_good": return [Color(hue: 0.08, saturation: 0.70, brightness: 0.97),
                                  Color(hue: 0.95, saturation: 0.65, brightness: 0.80)]
        default:          return [Color(hue: 0.02, saturation: 0.78, brightness: 0.92),
                                  Color(hue: 0.07, saturation: 0.88, brightness: 0.78)]
        }
    }
}
