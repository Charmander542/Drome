import Foundation

// Compiles against the real TrackLoaderMath.swift — do not mirror helpers here.
// Run: ios/scripts/run-track-loader-tests.sh

@main
enum TrackLoaderTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ message: String) {
        if cond {
            print("PASS  \(message)")
        } else {
            failures += 1
            print("FAIL  \(message)")
        }
    }

    typealias Ranges = TrackLoaderMath.ByteRanges

    static func runByteRangeChecks() {
        var r = Ranges()
        expect(r.isEmpty && r.byteCount == 0, "empty ranges")
        expect(r.firstGap(from: 0, limit: nil) == 0, "empty: first gap is 0")
        expect(r.firstGap(from: 0, limit: 0) == nil, "empty file with limit 0: nothing missing")

        // Sequential download keeps one run.
        r.insert(0..<100)
        r.insert(100..<250)
        r.insert(250..<400)
        expect(r.ranges == [0..<400], "sequential writes stay one run")
        expect(r.byteCount == 400, "byte count of one run")
        expect(r.runEnd(containing: 0) == 400, "run end from start")
        expect(r.runEnd(containing: 399) == 400, "run end at last byte")
        expect(r.runEnd(containing: 400) == nil, "byte past the run is missing")
        expect(r.firstGap(from: 0, limit: nil) == 400, "first gap after the run")
        expect(r.firstGap(from: 0, limit: 400) == nil, "nothing missing when the run reaches the limit")

        // Seek-ahead run, then the gap fills in.
        r.insert(1000..<1200)
        expect(r.ranges == [0..<400, 1000..<1200], "a seek-ahead run stays separate")
        expect(r.nextRunStart(after: 400) == 1000, "next run start after the gap")
        expect(r.nextRunStart(after: 1000) == nil, "no run starts after the last one")
        expect(r.firstGap(from: 1000, limit: nil) == 1200, "first gap from inside the second run")
        expect(r.firstGap(from: 500, limit: nil) == 500, "first gap inside the hole")
        expect(r.covers(1050..<1100), "covers a slice of the second run")
        expect(!r.covers(300..<1100), "does not cover across the hole")
        expect(r.covers(10..<10), "empty range is always covered")

        r.insert(400..<1000) // exactly fills the hole (adjacent both sides)
        expect(r.ranges == [0..<1200], "filling the hole merges everything")

        // Out-of-order insert overlapping two runs.
        var o = Ranges()
        o.insert(500..<600)
        o.insert(100..<200)
        o.insert(300..<400)
        expect(o.ranges == [100..<200, 300..<400, 500..<600], "out-of-order inserts sort")
        o.insert(150..<550)
        expect(o.ranges == [100..<600], "an overlapping insert merges three runs")
        o.insert(0..<50)
        expect(o.ranges == [0..<50, 100..<600], "insert before everything")
        o.insert(0..<0)
        expect(o.ranges == [0..<50, 100..<600], "empty insert is ignored")
        o.insert(20..<30)
        expect(o.ranges == [0..<50, 100..<600], "insert inside a run changes nothing")
        expect(o.byteCount == 550, "byte count across runs")
        expect(o.runEnd(containing: 75) == nil, "byte in a hole is missing")
    }

    static func runHTTPChecks() {
        let a = TrackLoaderMath.parseContentRange("bytes 100-199/1000")
        expect(a.start == 100 && a.total == 1000, "Content-Range start and total")
        let b = TrackLoaderMath.parseContentRange("bytes 0-99/*")
        expect(b.start == 0 && b.total == nil, "Content-Range with unknown total")
        let c = TrackLoaderMath.parseContentRange("Bytes 5-9/10")
        expect(c.start == 5 && c.total == 10, "Content-Range is case-insensitive")
        let d = TrackLoaderMath.parseContentRange(nil)
        expect(d.start == nil && d.total == nil, "missing Content-Range")
        let e = TrackLoaderMath.parseContentRange("items 1-2/3")
        expect(e.start == nil && e.total == nil, "non-byte Content-Range")

        expect(TrackLoaderMath.isErrorDocument(contentType: "text/xml; charset=utf-8"), "XML is an error document")
        expect(TrackLoaderMath.isErrorDocument(contentType: "application/json"), "JSON is an error document")
        expect(TrackLoaderMath.isErrorDocument(contentType: "text/html"), "HTML is an error document")
        expect(!TrackLoaderMath.isErrorDocument(contentType: "audio/flac"), "FLAC is audio")
        expect(!TrackLoaderMath.isErrorDocument(contentType: "audio/mpeg"), "MP3 is audio")
        expect(!TrackLoaderMath.isErrorDocument(contentType: "application/octet-stream"), "octet-stream is audio")
    }

    static func runTranscodeChecks() {
        // 200 s at 192 kbps: real CBR ≈ 4.8 MB, Navidrome's kibibit estimate
        // 4,915,200. Ours must sit above both so AVPlayer never runs short.
        let est = TrackLoaderMath.estimatedTranscodeLength(durationSeconds: 200, kbps: 192)
        expect(est == 5_029_888, "estimate = (s+2)·kbps·128 + 64 KB (\(est ?? -1))")
        expect((est ?? 0) > 4_915_200, "estimate above Navidrome's own")
        expect(TrackLoaderMath.estimatedTranscodeLength(durationSeconds: nil, kbps: 192) == nil, "no duration → no estimate")
        expect(TrackLoaderMath.estimatedTranscodeLength(durationSeconds: 200, kbps: 0) == nil, "no bitrate → no estimate")

        // MPEG-1 Layer III 128 kbps frame header after a 100-byte ID3 tag.
        var tagged = Data([0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x64])
        tagged.append(Data(count: 100))
        tagged.append(contentsOf: [0xFF, 0xFB, 0x90, 0x64])
        tagged.append(Data(count: 64))
        let layout = TrackLoaderMath.mp3Layout(tagged)
        expect(layout?.audioStart == 110 && layout?.kbps == 128, "MP3 layout after ID3 (\(String(describing: layout)))")

        let bare = Data([0xFF, 0xFB, 0xB0, 0x00] + [UInt8](repeating: 0, count: 32))
        let bareLayout = TrackLoaderMath.mp3Layout(bare)
        expect(bareLayout?.audioStart == 0 && bareLayout?.kbps == 192, "MP3 layout without a tag (192 kbps)")

        let mpeg2 = Data([0xFF, 0xF3, 0x90, 0x00] + [UInt8](repeating: 0, count: 32))
        expect(TrackLoaderMath.mp3Layout(mpeg2)?.kbps == 80, "MPEG-2 Layer III bitrate table")
        expect(TrackLoaderMath.mp3Layout(Data(repeating: 0x41, count: 64)) == nil, "no frame sync → nil")
        expect(TrackLoaderMath.mp3Layout(Data([0xFF])) == nil, "too short → nil")

        // Completeness: CBR math when the layout is known.
        let cbr = (audioStart: Int64(0), kbps: 192)
        expect(TrackLoaderMath.transcodeLooksComplete(
            length: 4_800_000, declaredLength: 4_915_200, durationSeconds: 200, layout: cbr),
               "full CBR transcode is complete even though shorter than declared")
        expect(TrackLoaderMath.transcodeLooksComplete(
            length: 4_770_000, declaredLength: 4_915_200, durationSeconds: 200, layout: cbr),
               "a frame or so short of the library length still counts")
        expect(!TrackLoaderMath.transcodeLooksComplete(
            length: 3_000_000, declaredLength: 4_915_200, durationSeconds: 200, layout: cbr),
               "connection dropped at 60% is not complete")
        // Without a layout: share of the declared length.
        expect(TrackLoaderMath.transcodeLooksComplete(
            length: 4_800_000, declaredLength: 4_915_200, durationSeconds: 200, layout: nil),
               "97.7% of declared counts as complete")
        expect(!TrackLoaderMath.transcodeLooksComplete(
            length: 4_500_000, declaredLength: 4_915_200, durationSeconds: 200, layout: nil),
               "91% of declared is a dropped connection")
        expect(!TrackLoaderMath.transcodeLooksComplete(
            length: 4_500_000, declaredLength: nil, durationSeconds: nil, layout: nil),
               "no information → not complete")
        expect(!TrackLoaderMath.transcodeLooksComplete(
            length: 0, declaredLength: 10, durationSeconds: 200, layout: cbr),
               "empty response is never complete")

        // Where a live transcode attempt ended (review 2026-12-08: a retry that
        // dropped earlier than the first attempt was saved as the whole song).
        func end(_ prefix: Int64, _ reached: Int64, clean: Bool, judge: Bool = true,
                 complete: Bool = false, last: Int64?) -> (whole: Bool, shortEnd: Int64?) {
            TrackLoaderMath.liveTranscodeEnd(
                prefix: prefix, reached: reached, clean: clean,
                canJudge: judge, looksComplete: complete, lastShortEnd: last)
        }
        let drop1 = end(2_100_000, 2_100_000, clean: false, last: nil)
        expect(!drop1.whole && drop1.shortEnd == nil, "a dropped connection is never the end")
        let drop2 = end(2_100_000, 600_000, clean: false, last: drop1.shortEnd)
        expect(!drop2.whole, "a retry dropping earlier than the first try is not the end")
        let short1 = end(2_100_000, 2_100_000, clean: true, last: nil)
        expect(!short1.whole && short1.shortEnd == 2_100_000, "a clean short end gets another try")
        let short2 = end(2_100_000, 600_000, clean: true, last: short1.shortEnd)
        expect(!short2.whole && short2.shortEnd == 600_000,
               "a clean end short of an earlier try's bytes is not 'the same end twice'")
        expect(end(2_100_000, 2_100_000, clean: true, last: 2_100_000).whole,
               "the same clean short end twice is the real end")
        expect(end(2_100_000, 2_100_000, clean: true, judge: false, last: nil).whole,
               "a clean end with nothing to judge it by is trusted")
        expect(end(4_800_000, 4_800_000, clean: false, complete: true, last: nil).whole,
               "a drop right at the end of a whole song still counts")
    }

    static func runContentTypeChecks() {
        func head(_ bytes: [UInt8]) -> Data { Data(bytes + [UInt8](repeating: 0, count: 16)) }
        func ascii(_ s: String, at offset: Int = 0) -> Data {
            Data([UInt8](repeating: 0, count: offset) + Array(s.utf8) + [UInt8](repeating: 0, count: 16))
        }
        expect(TrackLoaderMath.sniffUTI(ascii("fLaC"), suffixHint: "mp3", contentType: nil) == "org.xiph.flac",
               "FLAC magic beats a wrong hint")
        expect(TrackLoaderMath.sniffUTI(ascii("RIFF"), suffixHint: nil, contentType: nil) == "com.microsoft.waveform-audio",
               "WAV magic")
        expect(TrackLoaderMath.sniffUTI(ascii("ftypM4A ", at: 4), suffixHint: nil, contentType: nil) == "com.apple.m4a-audio",
               "MP4 ftyp at offset 4")
        expect(TrackLoaderMath.sniffUTI(ascii("OggS"), suffixHint: nil, contentType: nil) == "org.xiph.ogg",
               "Ogg magic")
        expect(TrackLoaderMath.sniffUTI(head([0xFF, 0xF1, 0x50, 0x80]), suffixHint: nil, contentType: nil) == "public.aac-audio",
               "ADTS AAC sync")
        expect(TrackLoaderMath.sniffUTI(head([0xFF, 0xFB, 0x90, 0x64]), suffixHint: "flac", contentType: nil) == "public.mp3",
               "MP3 frame sync beats a wrong hint")
        expect(TrackLoaderMath.sniffUTI(ascii("ID3"), suffixHint: "flac", contentType: nil) == "org.xiph.flac",
               "ID3-prefixed file falls back to the suffix")
        expect(TrackLoaderMath.sniffUTI(ascii("ID3"), suffixHint: nil, contentType: "audio/mpeg") == "public.mp3",
               "ID3-prefixed file falls back to the MIME type")
        expect(TrackLoaderMath.sniffUTI(Data(), suffixHint: nil, contentType: nil) == "public.mp3",
               "nothing known → MP3")

        expect(TrackLoaderMath.uti(forSuffix: "ALAC") == "com.apple.m4a-audio", "ALAC suffix → m4a")
        expect(TrackLoaderMath.uti(forSuffix: "ogg") == nil, "no UTI for Ogg suffix")
        expect(TrackLoaderMath.uti(forMIME: "audio/x-flac") == "org.xiph.flac", "FLAC MIME")

        expect(TrackLoaderMath.playsNatively(suffix: "flac", contentType: nil), "FLAC plays natively")
        expect(TrackLoaderMath.playsNatively(suffix: "MP3", contentType: nil), "suffix is case-insensitive")
        expect(!TrackLoaderMath.playsNatively(suffix: "ogg", contentType: "audio/ogg"), "Ogg needs a transcode")
        expect(!TrackLoaderMath.playsNatively(suffix: "opus", contentType: nil), "Opus needs a transcode")
        expect(!TrackLoaderMath.playsNatively(suffix: nil, contentType: "audio/ogg"), "Ogg MIME needs a transcode")
        expect(TrackLoaderMath.playsNatively(suffix: nil, contentType: nil), "unknown format: try the original")
    }

    static func runMiscChecks() {
        expect(TrackLoaderMath.retryDelay(attempt: 1) == 0.3, "first retry is quick")
        expect(TrackLoaderMath.retryDelay(attempt: 5) == 5, "fifth retry waits 5 s")
        expect(TrackLoaderMath.retryDelay(attempt: 6) == 8, "later retries settle at 8 s")
        expect(TrackLoaderMath.retryDelay(attempt: 500) == 8, "retries never stop or grow past 8 s")
        expect(TrackLoaderMath.retryDelay(attempt: 0) == 0.3, "attempt 0 is treated as the first")

        expect(TrackLoaderMath.safeComponent("a1B2-c3") == "a1B2-c3", "safe ids pass through")
        let odd = TrackLoaderMath.safeComponent("al/bum_01:é")
        expect(odd == TrackLoaderMath.safeComponent("al/bum_01:é"), "hashed ids are stable")
        expect(odd != TrackLoaderMath.safeComponent("al/bum_02:é"), "different ids hash differently")
        expect(!odd.contains("_") && !odd.contains("/"), "no separator or path characters (\(odd))")
        expect(!TrackLoaderMath.safeComponent("").isEmpty, "empty id still gets a name")
    }

    static func main() {
        runByteRangeChecks()
        runHTTPChecks()
        runTranscodeChecks()
        runContentTypeChecks()
        runMiscChecks()
        if failures > 0 {
            print("\n\(failures) check(s) failed")
            exit(1)
        }
        print("\nAll track loader checks passed")
    }
}
