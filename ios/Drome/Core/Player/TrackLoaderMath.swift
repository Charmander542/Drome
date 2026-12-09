import Foundation

/// Pure helpers behind `TrackStreamLoader` (no AVFoundation / app types), so
/// `ios/scripts/run-track-loader-tests.sh` can compile and test them alone.
enum TrackLoaderMath {
    // MARK: Byte ranges

    /// Sorted, non-overlapping half-open byte ranges already saved to disk.
    struct ByteRanges: Equatable {
        private(set) var ranges: [Range<Int64>] = []

        var byteCount: Int64 {
            ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        }

        var isEmpty: Bool { ranges.isEmpty }

        mutating func insert(_ new: Range<Int64>) {
            guard !new.isEmpty else { return }
            // Fast path: a sequential download keeps extending the last run.
            if let last = ranges.last,
               new.lowerBound >= last.lowerBound,
               new.lowerBound <= last.upperBound {
                if new.upperBound > last.upperBound {
                    ranges[ranges.count - 1] = last.lowerBound..<new.upperBound
                }
                return
            }
            var merged = new
            var result: [Range<Int64>] = []
            result.reserveCapacity(ranges.count + 1)
            var placed = false
            for run in ranges {
                if run.upperBound < merged.lowerBound {
                    result.append(run)
                } else if run.lowerBound > merged.upperBound {
                    if !placed {
                        result.append(merged)
                        placed = true
                    }
                    result.append(run)
                } else {
                    merged = min(run.lowerBound, merged.lowerBound)..<max(run.upperBound, merged.upperBound)
                }
            }
            if !placed { result.append(merged) }
            ranges = result
        }

        /// End of the saved run holding `offset`, or nil when that byte is missing.
        func runEnd(containing offset: Int64) -> Int64? {
            for run in ranges {
                if run.lowerBound > offset { return nil }
                if run.contains(offset) { return run.upperBound }
            }
            return nil
        }

        /// First missing byte at or after `offset` (nil when nothing is
        /// missing before `limit`).
        func firstGap(from offset: Int64, limit: Int64?) -> Int64? {
            var cursor = max(0, offset)
            for run in ranges where run.upperBound > cursor {
                if run.lowerBound > cursor { break }
                cursor = run.upperBound
            }
            if let limit, cursor >= limit { return nil }
            return cursor
        }

        /// Start of the first saved run that begins after `offset`.
        func nextRunStart(after offset: Int64) -> Int64? {
            ranges.first { $0.lowerBound > offset }?.lowerBound
        }

        func covers(_ range: Range<Int64>) -> Bool {
            guard !range.isEmpty else { return true }
            return ranges.contains {
                $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound
            }
        }
    }

    // MARK: HTTP

    /// `Content-Range: bytes 100-199/1000` → (100, 1000). Total is nil for `/*`.
    static func parseContentRange(_ value: String?) -> (start: Int64?, total: Int64?) {
        guard let raw = value?.lowercased().trimmingCharacters(in: .whitespaces),
              raw.hasPrefix("bytes") else { return (nil, nil) }
        let spec = raw.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " ="))
        let halves = spec.split(separator: "/", maxSplits: 1)
        let start = halves.first
            .flatMap { $0.split(separator: "-").first }
            .flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
        let total = halves.count > 1
            ? Int64(halves[1].trimmingCharacters(in: .whitespaces))
            : nil
        return (start, total)
    }

    /// Navidrome answers a stream it can't serve with a Subsonic error
    /// document (XML / JSON) and HTTP 200 — never write that into a song.
    static func isErrorDocument(contentType: String) -> Bool {
        let type = contentType.lowercased()
        return type.hasPrefix("text/") || type.contains("xml") || type.contains("json")
            || type.contains("html")
    }

    // MARK: Transcodes

    /// Upper-bound length for a transcode the server sent without a
    /// Content-Length (kibibit math, like Navidrome, plus room for tags).
    static func estimatedTranscodeLength(durationSeconds: Double?, kbps: Int?) -> Int64? {
        guard let seconds = durationSeconds, seconds > 0, let kbps, kbps > 0 else { return nil }
        return Int64((seconds + 2) * Double(kbps) * 128) + 64 * 1024
    }

    /// Where MP3 audio starts (after an ID3v2 tag) and the first frame's bitrate.
    static func mp3Layout(_ head: Data) -> (audioStart: Int64, kbps: Int)? {
        let bytes = [UInt8](head)
        var start = 0
        if bytes.count >= 10, bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 {
            let size = (Int(bytes[6] & 0x7F) << 21) | (Int(bytes[7] & 0x7F) << 14)
                | (Int(bytes[8] & 0x7F) << 7) | Int(bytes[9] & 0x7F)
            let footer = (bytes[5] & 0x10) != 0 ? 10 : 0
            start = 10 + size + footer
        }
        let limit = min(bytes.count - 3, start + 8192)
        guard start < limit else { return nil }
        let mpeg1: [Int] = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
        let mpeg2: [Int] = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
        for i in start..<limit where bytes[i] == 0xFF && (bytes[i + 1] & 0xE0) == 0xE0 {
            let version = (bytes[i + 1] >> 3) & 0x03 // 3 = MPEG-1, 2 = MPEG-2, 0 = MPEG-2.5
            let layer = (bytes[i + 1] >> 1) & 0x03 // 1 = Layer III
            let index = Int(bytes[i + 2] >> 4)
            guard version != 1, layer == 1, index > 0, index < 15 else { continue }
            return (Int64(i), version == 3 ? mpeg1[index] : mpeg2[index])
        }
        return nil
    }

    /// A live transcode's connection ended at `length` bytes. Navidrome
    /// declares ~2.4% more than it sends (kibibit estimate) and then closes
    /// the connection, so "ended early" is normal — decide whether this is
    /// the whole song or a dropped connection worth resuming.
    static func transcodeLooksComplete(
        length: Int64,
        declaredLength: Int64?,
        durationSeconds: Double?,
        layout: (audioStart: Int64, kbps: Int)?
    ) -> Bool {
        guard length > 0 else { return false }
        // CBR math is exact to a frame: trust it whenever we can do it.
        if let seconds = durationSeconds, seconds > 3, let layout, layout.kbps > 0 {
            let expected = Double(layout.audioStart) + (seconds - 1.5) * Double(layout.kbps) * 125
            return Double(length) >= expected
        }
        if let declared = declaredLength, declared > 0 {
            return Double(length) >= Double(declared) * 0.965
        }
        return false
    }

    /// A live transcode's download attempt ended. Is the song whole?
    /// - Parameters:
    ///   - prefix: bytes saved from byte 0, across every attempt.
    ///   - reached: where this attempt got to — a 200 re-sends from byte 0, so
    ///     bytes an earlier, longer attempt saved say nothing about this one.
    ///   - clean: the server ended the stream (no error).
    ///   - canJudge: there's a duration and a layout / declared length to
    ///     check the length against.
    ///   - looksComplete: `transcodeLooksComplete` for `prefix`.
    ///   - lastShortEnd: where an earlier clean attempt ended short.
    /// - Returns: whether to call it complete, and the short end to remember.
    ///   A clean end is trusted only when there's nothing to judge it by; a
    ///   clean end short of the song gets another try, and the same clean
    ///   short end twice is taken as the real end. A dropped connection never is.
    static func liveTranscodeEnd(
        prefix: Int64,
        reached: Int64,
        clean: Bool,
        canJudge: Bool,
        looksComplete: Bool,
        lastShortEnd: Int64?
    ) -> (whole: Bool, shortEnd: Int64?) {
        if (clean && !canJudge) || looksComplete { return (true, lastShortEnd) }
        if clean, reached == prefix, lastShortEnd == reached { return (true, lastShortEnd) }
        return (false, clean ? reached : lastShortEnd)
    }

    // MARK: Content type

    /// UTI for AVFoundation from the first bytes, falling back to the
    /// library suffix / response type (ID3-prefixed files can be MP3 or FLAC).
    static func sniffUTI(_ head: Data, suffixHint: String?, contentType: String?) -> String {
        let b = [UInt8](head.prefix(16))
        func has(_ ascii: String, at index: Int) -> Bool {
            let marker = Array(ascii.utf8)
            guard b.count >= index + marker.count else { return false }
            return Array(b[index..<(index + marker.count)]) == marker
        }
        if has("fLaC", at: 0) { return "org.xiph.flac" }
        if has("RIFF", at: 0) { return "com.microsoft.waveform-audio" }
        if has("FORM", at: 0) { return "public.aiff-audio" }
        if has("caff", at: 0) { return "com.apple.coreaudio-format" }
        if has("ftyp", at: 4) { return "com.apple.m4a-audio" }
        if has("OggS", at: 0) { return "org.xiph.ogg" }
        if b.count >= 2, b[0] == 0xFF, (b[1] & 0xF6) == 0xF0 { return "public.aac-audio" }
        if b.count >= 2, b[0] == 0xFF, (b[1] & 0xE0) == 0xE0 { return "public.mp3" }
        return uti(forSuffix: suffixHint) ?? uti(forMIME: contentType) ?? "public.mp3"
    }

    static func uti(forSuffix suffix: String?) -> String? {
        switch (suffix ?? "").lowercased() {
        case "flac": return "org.xiph.flac"
        case "mp3", "mpeg", "mpga": return "public.mp3"
        case "m4a", "mp4", "m4b", "alac": return "com.apple.m4a-audio"
        case "aac", "adts": return "public.aac-audio"
        case "wav", "wave": return "com.microsoft.waveform-audio"
        case "aif", "aiff", "aifc": return "public.aiff-audio"
        case "caf": return "com.apple.coreaudio-format"
        default: return nil
        }
    }

    static func uti(forMIME mime: String?) -> String? {
        let type = (mime ?? "").lowercased()
        if type.isEmpty { return nil }
        if type.contains("flac") { return "org.xiph.flac" }
        if type.contains("mpeg") || type.contains("mp3") { return "public.mp3" }
        if type.contains("mp4") || type.contains("m4a") || type.contains("alac") { return "com.apple.m4a-audio" }
        if type.contains("aac") { return "public.aac-audio" }
        if type.contains("wav") || type.contains("wave") { return "com.microsoft.waveform-audio" }
        if type.contains("aiff") { return "public.aiff-audio" }
        return nil
    }

    /// Library formats AVPlayer decodes itself. Anything else (Ogg, Opus,
    /// WMA, APE, DSD…) has to come from the server as an MP3 transcode.
    static func playsNatively(suffix: String?, contentType: String?) -> Bool {
        let native: Set<String> = [
            "mp3", "m4a", "mp4", "m4b", "aac", "alac", "flac", "wav", "aif", "aiff", "aifc", "caf",
        ]
        let ext = (suffix ?? "").lowercased()
        if !ext.isEmpty { return native.contains(ext) }
        let type = (contentType ?? "").lowercased()
        if type.isEmpty { return true }
        return ["mpeg", "mp3", "mp4", "m4a", "aac", "alac", "flac", "wav", "wave", "aiff"]
            .contains { type.contains($0) }
    }

    // MARK: Retry

    /// Wait before reconnect attempt `attempt` (1-based): quick at first,
    /// then every few seconds for as long as the song is wanted.
    static func retryDelay(attempt: Int) -> TimeInterval {
        let steps: [TimeInterval] = [0.3, 0.8, 1.5, 3, 5]
        guard attempt >= 1 else { return steps[0] }
        return attempt <= steps.count ? steps[attempt - 1] : 8
    }

    /// Cache file name part for a song id (ids are usually safe already).
    static func safeComponent(_ value: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        if !value.isEmpty, value.count <= 96, value.allSatisfy({ allowed.contains($0) }) {
            return value
        }
        // FNV-1a — stable across launches (unlike `hashValue`).
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        let readable = String(value.filter { allowed.contains($0) }.prefix(24))
        return "\(readable)-\(String(hash, radix: 16))"
    }
}
