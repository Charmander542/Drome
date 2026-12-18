#if os(iOS) || os(macOS)
import SwiftUI

// The singing screen's moving parts, shared by the phone and the TV stage.

enum KaraokeColors {
    static func judgement(_ judgement: KaraokeJudgement) -> Color {
        switch judgement {
        case .perfect: return ArcadeStyle.gold
        case .great: return ArcadeStyle.right
        case .good: return Color(red: 0.45, green: 0.72, blue: 1)
        case .miss: return ArcadeStyle.wrong.opacity(0.75)
        }
    }
}

/// The scrolling pitch lane: the artist's notes as bars sliding toward the
/// "now" line, your voice drawn over them (moved to whichever octave sits
/// nearest, so singing it lower still lands on the bars).
struct KaraokeLane: View {
    @ObservedObject var model: KaraokeGameModel
    var accent: Color
    var big = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !model.isLive)) { _ in
            Canvas(rendersAsynchronously: false) { context, size in
                draw(&context, size: size)
            }
        }
        .accessibilityLabel("Pitch lane")
        .accessibilityValue(model.flash.map { $0.judgement.title } ?? "")
    }

    private func draw(_ context: inout GraphicsContext, size: CGSize) {
        guard let melody = model.melody, let judge = model.judge, size.width > 10, size.height > 10 else { return }
        let now = model.nowMs
        let pastMs: Double = big ? 2_500 : 2_000
        let futureMs: Double = big ? 5_000 : 4_000
        let nowX = size.width * (big ? 0.25 : 0.28)
        let perMs = (size.width - nowX) / futureMs
        func x(_ t: Double) -> CGFloat { nowX + CGFloat(t - now) * perMs }
        let lag = judge.lagMs

        // The now line.
        var line = Path()
        line.move(to: CGPoint(x: nowX, y: 0))
        line.addLine(to: CGPoint(x: nowX, y: size.height))
        context.stroke(line, with: .color(.white.opacity(0.35)), lineWidth: big ? 3 : 2)

        if judge.spoken {
            drawSpoken(&context, size: size, judge: judge, now: now, x: x, pastMs: pastMs, futureMs: futureMs)
            return
        }

        let range = model.displayRange
        let span = range.upperBound - range.lowerBound
        let barHeight = max(big ? 14 : 8, size.height / CGFloat(span / 100) * 0.72)
        func y(_ cents: Double) -> CGFloat {
            let clamped = min(max(cents, range.lowerBound), range.upperBound)
            return size.height - CGFloat((clamped - range.lowerBound) / span) * (size.height - barHeight) - barHeight / 2
        }

        // Faint semitone guides on the scale's C and G.
        let low = Int((range.lowerBound / 100).rounded(.up))
        let high = Int((range.upperBound / 100).rounded(.down))
        if low <= high {
            for semitone in low...high where semitone % 12 == 0 || semitone % 12 == 7 {
                var guide = Path()
                let gy = y(Double(semitone * 100))
                guide.move(to: CGPoint(x: 0, y: gy))
                guide.addLine(to: CGPoint(x: size.width, y: gy))
                context.stroke(guide, with: .color(.white.opacity(semitone % 12 == 0 ? 0.08 : 0.04)), lineWidth: 1)
            }
        }

        // The artist's notes.
        for note in melody.notes(from: now - pastMs, to: now + futureMs) {
            let rect = CGRect(x: x(Double(note.startMs)), y: y(Double(note.cents)) - barHeight / 2,
                              width: max(4, x(Double(note.endMs)) - x(Double(note.startMs))), height: barHeight)
            let shape = Path(roundedRect: rect, cornerRadius: barHeight / 2)
            let fill: Color
            if note.index < judge.judgedCount, let result = judge.results[note.index] {
                fill = KaraokeColors.judgement(result.judgement).opacity(0.85)
            } else if Double(note.startMs) <= now, now < Double(note.endMs) {
                fill = accent
            } else {
                fill = .white.opacity(Double(note.endMs) < now ? 0.12 : 0.24)
            }
            context.fill(shape, with: .color(fill))
        }

        // Your voice: green on the note, white off it.
        let frames = judge.frames
        var start = frames.count
        var low2 = 0
        var high2 = frames.count
        let from = now - pastMs + lag
        while low2 < high2 {
            let mid = (low2 + high2) / 2
            if frames[mid].timeMs < from { low2 = mid + 1 } else { high2 = mid }
        }
        start = low2
        var onPath = Path()
        var offPath = Path()
        var previous: (point: CGPoint, time: Double)?
        var tip: CGPoint?
        for frame in frames[start...] where frame.voiced {
            let t = frame.timeMs - lag
            let reference = melody.noteIndex(atMs: t).map { Double(melody.notes[$0].cents) }
                ?? (range.lowerBound + range.upperBound) / 2
            let point = CGPoint(x: x(t), y: y(PitchMath.nearestOctave(frame.cents, to: reference)))
            if let previous, frame.timeMs - previous.time <= 40, abs(point.y - previous.point.y) < size.height * 0.3 {
                if judge.isOnPitch(frame) == true {
                    onPath.move(to: previous.point)
                    onPath.addLine(to: point)
                } else {
                    offPath.move(to: previous.point)
                    offPath.addLine(to: point)
                }
            }
            previous = (point, frame.timeMs)
            tip = now + lag - frame.timeMs < 160 ? point : nil
        }
        let width: CGFloat = big ? 6 : 4
        context.stroke(offPath, with: .color(.white.opacity(0.75)), style: StrokeStyle(lineWidth: width, lineCap: .round))
        context.stroke(onPath, with: .color(ArcadeStyle.right), style: StrokeStyle(lineWidth: width + 1, lineCap: .round))
        if let tip {
            let r: CGFloat = big ? 11 : 7
            context.fill(Path(ellipseIn: CGRect(x: tip.x - r, y: tip.y - r, width: 2 * r, height: 2 * r)), with: .color(.white))
        }
    }

    /// Rapped songs: the lines as one track and your voice's loudness.
    private func drawSpoken(_ context: inout GraphicsContext, size: CGSize, judge: KaraokeJudge, now: Double,
                            x: (Double) -> CGFloat, pastMs: Double, futureMs: Double) {
        let mid = size.height / 2
        let barHeight: CGFloat = big ? 34 : 22
        for unit in judge.units where Double(unit.endMs) > now - pastMs && Double(unit.startMs) < now + futureMs {
            let rect = CGRect(x: x(Double(unit.startMs)), y: mid - barHeight / 2,
                              width: max(4, x(Double(unit.endMs)) - x(Double(unit.startMs))), height: barHeight)
            let fill: Color
            if unit.index < judge.judgedCount, let result = judge.results[unit.index] {
                fill = KaraokeColors.judgement(result.judgement).opacity(0.8)
            } else if Double(unit.startMs) <= now, now < Double(unit.endMs) {
                fill = .white.opacity(0.4)
            } else {
                fill = .white.opacity(0.18)
            }
            context.fill(Path(roundedRect: rect, cornerRadius: barHeight / 2), with: .color(fill))
        }
        let lag = judge.lagMs
        var bars = Path()
        for frame in judge.frames.suffix(Int(pastMs / 10)) {
            let level = min(1, max(0, (frame.db - judge.activeDb) / 30))
            guard level > 0 else { continue }
            let h = CGFloat(level) * size.height * 0.42
            let px = x(frame.timeMs - lag)
            bars.addRect(CGRect(x: px, y: mid - h, width: big ? 3 : 2, height: 2 * h))
        }
        context.fill(bars, with: .color(ArcadeStyle.right.opacity(0.8)))
    }
}

/// The line being sung, filling word by word, and the one after it.
struct KaraokeLyricsPanel: View {
    var lines: [LRCParser.Line]
    var nowMs: Double
    var big = false

    var body: some View {
        let now = Int(nowMs)
        let index = lines.lastIndex { ($0.startMs ?? .max) <= now + 120 }
        let current = index.map { lines[$0] }
        let next = lines.indices.contains((index ?? -1) + 1) ? lines[(index ?? -1) + 1] : nil
        // Between lines with a long gap, show what's coming.
        let showCurrent: LRCParser.Line? = {
            guard let current, let next, let nextStart = next.startMs,
                  let lastWord = current.lastSungWord, now > (lastWord.endMs ?? lastWord.startMs) + 2_500,
                  nextStart - now > 1_500 else { return current }
            return nil
        }()
        VStack(spacing: big ? 18 : 8) {
            if let line = showCurrent {
                sweep(line, now: now, cap: next?.startMs)
                    .font(.system(size: big ? 52 : 26, weight: .bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .id(line.id)
            }
            if let next {
                Text(next.text)
                    .font(.system(size: big ? 34 : 17, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.45))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.2), value: index)
    }

    private func sweep(_ line: LRCParser.Line, now: Int, cap: Int?) -> some View {
        let words = line.words
        let text: Text
        if words.isEmpty {
            text = Text(line.text)
        } else {
            text = words.enumerated().reduce(Text("")) { partial, item in
                let (i, word) = item
                let gap = Text(i == 0 ? "" : " ")
                guard !word.marker else { return partial + gap + Text(word.text).foregroundColor(.white.opacity(0.6)) }
                let progress = LyricsClock.wordSweep(
                    elapsedMs: word.elapsed(atMs: now),
                    durationMs: LyricsClock.sweepDurationMs(words: words, index: i, lineCapMs: cap))
                return partial + gap + Text(word.text).customAttribute(KaraokeSweepProgress(value: progress))
            }
        }
        return text.textRenderer(KaraokeSweepRenderer(unlitOpacity: 0.42, feather: big ? 16 : 10))
    }
}

/// A little bar meter for the mic.
struct KaraokeMicMeter: View {
    var level: Double
    var tint: Color

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<8, id: \.self) { i in
                Capsule()
                    .fill(Double(i) / 8 < level ? tint : Color.white.opacity(0.15))
                    .frame(width: 4, height: 6 + CGFloat(i) * 2)
            }
        }
        .frame(height: 22, alignment: .bottom)
        .animation(.linear(duration: 0.08), value: level)
        .accessibilityHidden(true)
    }
}

/// The score in the corner, karaoke-machine style.
struct KaraokeScoreBadge: View {
    var score: Double
    var combo: Int
    var big = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(score, format: .number.precision(.fractionLength(1)))
                .font(ArcadeStyle.numerals(big ? 72 : 40))
                .monospacedDigit()
                .foregroundStyle(.white)
                .contentTransition(.numericText(value: score))
                .animation(.spring(response: 0.4, dampingFraction: 0.85), value: score)
            if combo >= 3 {
                Text("\(combo) IN A ROW")
                    .font(ArcadeStyle.label(big ? 18 : 10))
                    .foregroundStyle(ArcadeStyle.gold)
                    .transition(.opacity)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Score \(Int(score.rounded()))")
    }
}

/// "PERFECT" and friends, popping as each note is judged.
struct KaraokeJudgementFlash: View {
    var flash: KaraokeGameModel.Flash?
    var big = false

    var body: some View {
        ZStack {
            if let flash {
                Text(flash.judgement.title.uppercased())
                    .font(ArcadeStyle.display(big ? 44 : 24))
                    .foregroundStyle(KaraokeColors.judgement(flash.judgement))
                    .shadow(color: .black.opacity(0.4), radius: 6)
                    .id(flash.index)
                    .transition(.asymmetric(insertion: .scale(scale: 0.6).combined(with: .opacity),
                                            removal: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: flash)
        .allowsHitTesting(false)
    }
}
#endif
