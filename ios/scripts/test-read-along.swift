import Foundation

// Audiobook read-along (Core/ReadAlong): EPUB reading (ZIP, package,
// XHTML text), lines and matching keys, lining transcribed speech up with
// the text, the saved timings and the per-book store. The speech side
// needs a device; these cover the logic.

@main
struct ReadAlongTests {
    static var failures = 0

    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        if condition() {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)")
        }
    }

    static func main() {
        zipArchive()
        markup()
        epubDocument()
        epubEdgeCases()
        plainText()
        lines()
        matchingKeys()
        alignerClean()
        alignerNoisy()
        alignerRepeats()
        follower()
        syncMerge()
        syncPositions()
        store()
        if failures > 0 {
            print("\n\(failures) failure(s)")
            exit(1)
        }
        print("\nAll read-along tests passed")
    }

    // MARK: - Fixtures

    /// A real ZIP (stored or deflated entries); CRCs left at zero, which
    /// the reader doesn't check.
    static func makeZip(_ files: [(name: String, data: Data, deflate: Bool)]) -> Data {
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16((v >> 16) & 0xFFFF) }
        var out = Data()
        var central = Data()
        for file in files {
            let payload = file.deflate ? (try! (file.data as NSData).compressed(using: .zlib)) as Data : file.data
            let method = file.deflate ? 8 : 0
            let name = Array(file.name.utf8)
            let offset = out.count
            out += le32(0x0403_4B50) + le16(20) + le16(0) + le16(method) + le16(0) + le16(0)
            out += le32(0) + le32(payload.count) + le32(file.data.count) + le16(name.count) + le16(0)
            out += name
            out += payload
            central += le32(0x0201_4B50) + le16(20) + le16(20) + le16(0) + le16(method) + le16(0) + le16(0)
            central += le32(0) + le32(payload.count) + le32(file.data.count) + le16(name.count)
            central += le16(0) + le16(0) + le16(0) + le16(0) + le32(0) + le32(offset)
            central += name
        }
        let directoryOffset = out.count
        out += central
        out += le32(0x0605_4B50) + le16(0) + le16(0) + le16(files.count) + le16(files.count)
        out += le32(central.count) + le32(directoryOffset) + le16(0)
        return out
    }

    static func d(_ text: String) -> Data { Data(text.utf8) }

    static let container = """
    <?xml version="1.0"?>
    <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
      <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
    </container>
    """

    static let package = """
    <?xml version="1.0" encoding="UTF-8"?>
    <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
      <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:title>The   Test Book</dc:title>
        <dc:creator id="a">Ada Writer</dc:creator>
        <dc:language>en-GB</dc:language>
      </metadata>
      <manifest>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="c1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
        <item id="c2" href="Text/ch%202.xhtml#start" media-type="application/xhtml+xml"/>
        <item id="notes" href="Text/notes.xhtml" media-type="application/xhtml+xml"/>
        <item id="pic" href="Images/t.png" media-type="image/png"/>
      </manifest>
      <spine>
        <itemref idref="nav"/>
        <itemref idref="c1"/>
        <itemref idref="notes" linear="no"/>
        <itemref idref="pic"/>
        <itemref idref="c2"/>
      </spine>
    </package>
    """

    static let chapterOne = """
    <?xml version="1.0" encoding="utf-8"?>
    <!DOCTYPE html>
    <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
    <head><title>Not read</title><style>p { margin: 0 }</style></head>
    <body>
      <h1 class='title'>Chapter&#160;One<br/>The Start</h1>
      <p>It was a <em>dark</em> and stormy night; the rain fell in torrents<sup><a epub:type="noteref" href="#n1">1</a></sup>.
      <span epub:type="pagebreak" title="2">2</span>Mr. Smith&rsquo;s dog didn&#x2019;t bark.</p>
      <aside epub:type="footnote" id="n1"><p>A footnote nobody reads aloud.</p></aside>
      <p><img alt="T" src="../Images/t.png"/>he end &amp; more<sup>*</sup>, said the 1<sup>st</sup> man.</p>
      <!-- <p>commented out</p> -->
      <script>var x = "<p>not text</p>";</script>
      <nav><ol><li>Contents line</li></ol></nav>
    </body></html>
    """

    static func sampleEpub(deflate: Bool = true, extra: [(String, Data, Bool)] = []) -> Data {
        makeZip([
            ("mimetype", d("application/epub+zip"), false),
            ("META-INF/container.xml", d(container), deflate),
            ("OEBPS/content.opf", d(package), deflate),
            ("OEBPS/nav.xhtml", d("<html><body><p>Table of contents</p></body></html>"), deflate),
            ("OEBPS/Text/ch1.xhtml", d(chapterOne), deflate),
            ("OEBPS/Text/ch 2.xhtml", d("<html><body><h2>TWO</h2><p>Second chapter text.</p></body></html>"), false),
            ("OEBPS/Text/notes.xhtml", d("<html><body><p>Endnotes here.</p></body></html>"), deflate),
        ] + extra)
    }

    // MARK: - ZIP and markup

    static func zipArchive() {
        let zip = try? ZipArchive(data: makeZip([
            ("a.txt", d("stored text"), false),
            ("dir/b.txt", d(String(repeating: "deflate me ", count: 50)), true),
        ]))
        check(zip?.names == ["a.txt", "dir/b.txt"], "zip lists entries in order")
        check((try? zip?.data("a.txt")).flatMap { $0 }.map { String(decoding: $0, as: UTF8.self) } == "stored text",
              "stored entry reads back")
        check((try? zip?.data("DIR/B.TXT")).flatMap { $0 }.map { String(decoding: $0, as: UTF8.self) }
              == String(repeating: "deflate me ", count: 50), "deflated entry inflates (any case)")
        check((try? ZipArchive(data: d("not a zip at all, just text"))) == nil, "non-zip is refused")
        var missing = false
        do { _ = try zip?.data("nope") } catch { missing = true }
        check(missing, "missing entry throws")
    }

    static func markup() {
        check(MarkupScanner.decodeEntities("&amp;&lt;&#65;&#x42;&unknown;& x") == "&<AB&unknown;& x",
              "entities decode, unknown ones stay")
        var events: [MarkupScanner.Event] = []
        MarkupScanner.scan(d("<P CLASS='a' data-x=1 hidden>a < b<![CDATA[<raw>]]><br/></p>")) { events.append($0) }
        check(events.first == .open(name: "p", attributes: ["class": "a", "data-x": "1", "hidden": ""], selfClosing: false),
              "tag names and attributes (any quoting) parse")
        check(events.contains(.text("a < b")), "a stray < stays text")
        check(events.contains(.text("<raw>")), "CDATA is text")
        check(events.contains(.open(name: "br", attributes: [:], selfClosing: true)), "self-closing tags")
        check(events.last == .close(name: "p"), "closing tag")
        let utf16 = "<p>héllo</p>".data(using: .utf16)!
        var text = ""
        MarkupScanner.scan(utf16) { if case let .text(t) = $0 { text += t } }
        check(text == "héllo", "UTF-16 files read")
        check(EpubReader.collapseWhitespace("  a\u{00A0}\n b\u{00AD}c\u{200B} ") == "a bc", "whitespace and soft hyphens")
        check(EpubReader.resolve("../Images/x.png#f", relativeTo: "OEBPS/Text/") == "OEBPS/Images/x.png", "hrefs resolve")
        check(EpubReader.resolve("/abs.xhtml", relativeTo: "OEBPS/") == "abs.xhtml", "absolute hrefs resolve")
    }

    // MARK: - EPUB

    static func epubDocument() {
        guard let doc = try? EpubReader.read(sampleEpub()) else {
            check(false, "sample EPUB reads")
            return
        }
        check(doc.title == "The Test Book" && doc.author == "Ada Writer" && doc.language == "en-GB",
              "title, author and language come from the package")
        check(doc.sections.count == 2, "spine order without the nav, a non-linear item or an image")
        let first = doc.sections.first
        check(first?.title == "Chapter One The Start", "a heading broken by <br> stays one heading")
        check(first?.blocks.first?.isHeading == true, "headings are marked")
        let body = first?.blocks.dropFirst().map(\.text) ?? []
        check(body.first == "It was a dark and stormy night; the rain fell in torrents. Mr. Smith’s dog didn’t bark.",
              "paragraph text without the note marker or page number")
        check(body.count == 2 && body[1] == "The end & more, said the 1st man.",
              "drop cap joins its word, note stars go, real superscripts stay")
        let all = doc.sections.flatMap(\.blocks).map(\.text).joined(separator: " ")
        check(!all.contains("footnote") && !all.contains("not text") && !all.contains("commented")
              && !all.contains("Contents line") && !all.contains("Not read"),
              "footnotes, scripts, comments, nav and head are skipped")
        check(doc.sections.last?.title == "TWO" && doc.sections.last?.blocks.last?.text == "Second chapter text.",
              "percent-encoded href with a fragment finds its file")
        check((try? EpubReader.read(sampleEpub(deflate: false)))?.sections.count == 2, "stored-only EPUB reads too")
    }

    static func epubEdgeCases() {
        let drm = """
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <EncryptedData xmlns="http://www.w3.org/2001/04/xmlenc#">
            <CipherData><CipherReference URI="OEBPS/Text/ch1.xhtml"/></CipherData>
          </EncryptedData>
        </encryption>
        """
        var refused: EpubReader.Failure?
        do { _ = try EpubReader.read(sampleEpub(extra: [("META-INF/encryption.xml", d(drm), true)])) } catch {
            refused = error as? EpubReader.Failure
        }
        check(refused == .drmProtected, "DRM-encrypted chapters are refused with a reason")
        let fonts = drm.replacingOccurrences(of: "OEBPS/Text/ch1.xhtml", with: "OEBPS/Fonts/serif.otf")
        check((try? EpubReader.read(sampleEpub(extra: [("META-INF/encryption.xml", d(fonts), true)]))) != nil,
              "font obfuscation alone is fine")
        var notEpub: EpubReader.Failure?
        do { _ = try EpubReader.read(d("plain bytes")) } catch { notEpub = error as? EpubReader.Failure }
        check(notEpub == .notAnEpub, "random bytes aren't an EPUB")
        let noContainer = makeZip([("book.opf", d(package.replacingOccurrences(of: "Text/", with: "")), false),
                                   ("ch1.xhtml", d(chapterOne), true)])
        check((try? EpubReader.read(noContainer))?.sections.first?.title == "Chapter One The Start",
              "no container.xml: the .opf is found anyway")
    }

    static func plainText() {
        let doc = try? EpubReader.document(fromPlainText: "First para\nsame para.\r\n\r\nSecond para.\n\n\n", title: "T")
        check(doc?.sections.first?.blocks.map(\.text) == ["First para same para.", "Second para."],
              "blank lines split plain-text paragraphs")
        let lineEach = try? EpubReader.document(fromPlainText: "One line.\nAnother line.")
        check(lineEach?.sections.first?.blocks.count == 2, "no blank lines: each line is a paragraph")
        check((try? EpubReader.document(fromPlainText: " \n \n")) == nil, "empty text is refused")
    }

    // MARK: - Lines and keys

    static func lines() {
        let long = (1...40).map { $0 == 21 ? "word\($0)," : "word\($0)" }.joined(separator: " ") + "."
        let doc = EpubDocument(title: "T", author: nil, language: "en", sections: [
            EpubDocument.Section(title: "II. THE RED-HEADED LEAGUE", blocks: [
                EpubDocument.Block(text: "II. THE RED-HEADED LEAGUE", isHeading: true),
                EpubDocument.Block(text: long, isHeading: false),
                EpubDocument.Block(text: "“No.” “Why not?” He asked it again and again, louder each time.", isHeading: false),
            ]),
            EpubDocument.Section(title: nil, blocks: [
                EpubDocument.Block(text: "Mr. Holmes sat down. Then he spoke.", isHeading: false),
                EpubDocument.Block(text: "Mr. Holmes sat down beside the fire and waited for a long while. Dr. Watson read the paper quietly.",
                                   isHeading: false),
            ]),
        ])
        let text = ReadAlongText(document: doc)
        check(text.lineFlags[0].contains(.heading) && text.lineFlags[0].contains(.sectionStart), "heading line flags")
        check(text.sections.first?.title == "II. The Red-Headed League" && text.sections.first?.line == 0,
              "section titles leave capitals (keeping Roman numerals)")
        let longLines = (1..<text.lineCount).filter { text.lineText($0).contains("word1 ") || text.lineText($0).contains("word40") }
        check(longLines.count == 2 && text.lineText(longLines[0]).hasSuffix("word21,"),
              "a long sentence splits at the comma nearest its middle")
        check((0..<text.lineCount).allSatisfy { text.wordRange(ofLine: $0).count <= ReadAlongText.maxLineWords },
              "no line is longer than the limit")
        check((0..<text.lineCount).contains { text.lineText($0) == "“No.” “Why not?”" } ||
              (0..<text.lineCount).contains { text.lineText($0).hasPrefix("“No.” “Why not?” He asked") },
              "tiny sentences join a neighbour")
        let holmes = (0..<text.lineCount).first { text.lineText($0).hasPrefix("Mr. Holmes") }
        check(holmes.map { text.lineText($0) } == "Mr. Holmes sat down. Then he spoke.",
              "a three-word sentence joins the one before")
        check(holmes.map { text.lineFlags[$0].contains(.sectionStart) && text.lineFlags[$0].contains(.paragraphStart) } == true,
              "a new section starts a paragraph too")
        let fire = (0..<text.lineCount).first { text.lineText($0).hasPrefix("Mr. Holmes sat down beside") }
        check(fire.map { text.lineText($0) } == "Mr. Holmes sat down beside the fire and waited for a long while."
              && fire.map { text.lineText($0 + 1) } == "Dr. Watson read the paper quietly.",
              "Mr. and Dr. don't end sentences")
        let last = text.words.count - 1
        check(text.line(containing: 0) == 0 && text.line(containing: last) == text.lineCount - 1,
              "finding a word's line")

        // Large type: the same words in shorter lines.
        let short = text.relined(maxWords: 8)
        check(short.words == text.words && short.signature == text.signature, "shorter lines keep every word")
        check(short.lineStarts.first == 0 && zip(short.lineStarts, short.lineStarts.dropFirst()).allSatisfy { $0 < $1 },
              "shorter lines run back to back")
        check((0..<short.lineCount).allSatisfy {
            short.lineFlags[$0].contains(.heading) || short.wordRange(ofLine: $0).count <= 8
        }, "no line is over the shorter limit")
        check(short.lineCount > text.lineCount && short.lineText(0) == text.lineText(0)
              && short.lineFlags[0] == text.lineFlags[0], "headings stay whole")
        let firstPiece = (0..<short.lineCount).first { short.lineText($0).hasPrefix("word1 ") }
        check(firstPiece.map {
            short.lineFlags[$0].contains(.paragraphStart) && !short.lineFlags[$0 + 1].contains(.paragraphStart)
        } == true, "only the first piece of a cut line starts the paragraph")
        check(short.sections.map(\.line) == text.sections.map { short.line(containing: text.lineStarts[$0.line]) },
              "sections move with their lines")
        check(text.relined(maxWords: ReadAlongText.maxLineWords).lineStarts == text.lineStarts,
              "nothing changes at the usual limit")
        check(text.signature == ReadAlongText(document: doc).signature, "signature is stable")
        var changed = text
        changed.words[3] = "different"
        check(changed.signature != text.signature, "signature follows the words")
        check(ReadAlongText.shortTitle("CHAPTER IV. DID IT") == "Chapter IV. Did It", "DID isn't a Roman numeral")
    }

    static func matchingKeys() {
        check(ReadAlongText.keys(for: "Well-known,") == ["well", "known"], "hyphens split keys")
        check(ReadAlongText.keys(for: "Don’t") == ["dont"] && ReadAlongText.keys(for: "don't") == ["dont"],
              "apostrophes vanish (curly or straight)")
        check(ReadAlongText.keys(for: "—").isEmpty && ReadAlongText.keys(for: "“").isEmpty, "punctuation has no keys")
        check(ReadAlongText.keys(for: "Café!") == ["cafe"], "accents fold")
        check(ReadAlongText.keys(for: "Two") == ["2"] && ReadAlongText.keys(for: "2") == ["2"], "small numbers match digits")
        check(ReadAlongText.keys(for: "rock&roll") == ["rock", "and", "roll"], "& reads as and")
        check(ReadAlongAligner.isClose(Array("holmess".utf8), Array("holmes".utf8)), "near-miss long words match")
        check(ReadAlongAligner.isClose(Array("colour".utf8), Array("color".utf8)), "spelling variants match")
        check(!ReadAlongAligner.isClose(Array("the".utf8), Array("then".utf8)), "short words must match exactly")
        check(!ReadAlongAligner.isClose(Array("garden".utf8), Array("wonder".utf8)), "different words don't")
        check(ReadAlongAligner.editDistance(Array("kitten".utf8), Array("sitting".utf8), limit: 5) == 3, "edit distance")
    }

    // MARK: - Aligner

    struct Rng {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    }

    static let vocabulary: [String] = {
        let starts = ["b", "c", "d", "f", "g", "h", "l", "m", "n", "p", "r", "s", "t", "w", "br", "st", "gr", "sh"]
        let vowels = ["a", "e", "i", "o", "u", "ai", "ou", "ee"]
        let ends = ["", "n", "t", "rd", "ll", "ng", "s", "ck", "mp"]
        var words: [String] = ["the", "and", "of", "to", "a", "in", "he", "was", "it", "said"]
        var rng = Rng(state: 7)
        while words.count < 700 {
            let syllables = 1 + rng.int(3)
            var word = ""
            for _ in 0..<syllables {
                word += starts[rng.int(starts.count)] + vowels[rng.int(vowels.count)]
            }
            word += ends[rng.int(ends.count)]
            if !words.contains(word) { words.append(word) }
        }
        return words
    }()

    /// A 20,000-word "book" with an ordinary spread of common and rare words.
    static func syntheticBook(seed: UInt64 = 11, words count: Int = 20_000) -> ReadAlongText {
        var rng = Rng(state: seed)
        var words: [String] = []
        var lineStarts: [Int] = []
        while words.count < count {
            lineStarts.append(words.count)
            let length = 8 + rng.int(13)
            for k in 0..<length {
                let index = Int(pow(rng.unit(), 2.4) * Double(vocabulary.count))
                var word = vocabulary[min(index, vocabulary.count - 1)]
                if k == 0 { word = word.prefix(1).uppercased() + word.dropFirst() }
                if k == length - 1 { word += "." }
                words.append(word)
            }
        }
        return ReadAlongText(title: "Synthetic", author: nil, language: "en", words: words,
                             lineStarts: lineStarts,
                             lineFlags: Array(repeating: [], count: lineStarts.count), sections: [])
    }

    /// The narrator reading words `range`, 0.32 s a word from `start`. With
    /// noise: misheard (10%), unheard (5%) and extra (5%) words.
    static func narrate(_ text: ReadAlongText, _ range: Range<Int>, start: TimeInterval,
                        noisy: Bool, seed: UInt64 = 3) -> (words: [SpokenWord], truth: [TimeInterval: Int]) {
        var rng = Rng(state: seed)
        var spoken: [SpokenWord] = []
        var truth: [TimeInterval: Int] = [:]
        var t = start
        for i in range {
            let roll = rng.unit()
            if noisy, roll < 0.05 {
                t += 0.32
                continue
            }
            var word = text.words[i].trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if noisy, roll < 0.15 {
                word = "zq" + vocabulary[rng.int(vocabulary.count)]
            } else {
                truth[t] = i
            }
            spoken.append(SpokenWord(text: word, start: t, end: t + 0.26))
            t += 0.32
            if noisy, rng.unit() < 0.05 {
                spoken.append(SpokenWord(text: "um", start: t, end: t + 0.2))
                t += 0.3
            }
        }
        return (spoken, truth)
    }

    static func correctness(_ anchors: [ReadAlongAnchor], truth: [TimeInterval: Int]) -> (right: Int, wrong: Int) {
        var right = 0, wrong = 0
        for anchor in anchors {
            if let expected = truth[anchor.start] {
                if expected == anchor.word { right += 1 } else { wrong += 1 }
            } else {
                wrong += 1
            }
        }
        return (right, wrong)
    }

    static func alignerClean() {
        let text = syntheticBook()
        let index = ReadAlongIndex(text: text)
        let aligner = ReadAlongAligner(index: index)
        let (spoken, truth) = narrate(text, 12_000..<12_300, start: 100, noisy: false)
        let outcome = aligner.align(spoken, near: nil)
        let score = correctness(outcome.anchors, truth: truth)
        check(score.wrong == 0 && score.right >= 290, "clean speech found anywhere in the book, every word right (\(score.right)/300)")
        check(outcome.nextKey.map { index.keyWords[$0 - 1] } == 12_299, "the next window starts after the last word")
        let (next, nextTruth) = narrate(text, 12_300..<12_500, start: 196, noisy: false)
        let followed = aligner.align(next, near: outcome.nextKey)
        check(correctness(followed.anchors, truth: nextTruth).right >= 195, "the next window follows on from the hint")
        let gibberish = (0..<200).map { SpokenWord(text: "xx\($0)yy", start: Double($0), end: Double($0) + 0.2) }
        check(aligner.align(gibberish, near: nil).anchors.isEmpty, "speech that isn't in the book matches nothing")
        check(aligner.align(Array(spoken.prefix(2)), near: nil).anchors.isEmpty, "too little speech is left alone")
    }

    static func alignerNoisy() {
        let text = syntheticBook()
        let aligner = ReadAlongAligner(index: ReadAlongIndex(text: text))
        // An intro that isn't in the book, then the narration, misheard bits and all.
        var intro: [SpokenWord] = []
        for (k, word) in "this is a recording read for you by somebody kind enjoy listening".split(separator: " ").enumerated() {
            intro.append(SpokenWord(text: String(word), start: 40 + Double(k) * 0.3, end: 40 + Double(k) * 0.3 + 0.25))
        }
        let (spoken, truth) = narrate(text, 5_000..<5_400, start: 50, noisy: true)
        let outcome = aligner.align(intro + spoken, near: nil)
        let score = correctness(outcome.anchors, truth: truth)
        check(score.right >= Int(Double(truth.count) * 0.9), "noisy speech still matches most words (\(score.right)/\(truth.count))")
        check(Double(score.wrong) <= Double(score.right) * 0.01, "and almost never the wrong word (\(score.wrong) wrong)")
        check(!outcome.anchors.contains { $0.start < 50 }, "the intro isn't pinned to the book")
    }

    static func alignerRepeats() {
        var text = syntheticBook(seed: 21)
        // The same 30-word passage twice, far apart (a refrain, an epigraph).
        let passage = Array(text.words[2_000..<2_030])
        text.words.replaceSubrange(15_000..<15_030, with: passage)
        let index = ReadAlongIndex(text: text)
        let aligner = ReadAlongAligner(index: index)
        let (spoken, truth) = narrate(text, 15_000..<15_060, start: 10, noisy: false)
        let hinted = aligner.align(spoken, near: index.keyPosition(ofWord: 14_990))
        check(correctness(hinted.anchors, truth: truth).wrong == 0 && hinted.anchors.count >= 55,
              "a repeated passage is placed where the narrator is")
        let open = aligner.align(spoken, near: nil)
        check(correctness(open.anchors, truth: truth).wrong == 0, "without a hint, the words after it decide")
        let onlyPassage = Array(spoken.prefix(30))
        let ambiguous = aligner.align(onlyPassage, near: nil)
        check(ambiguous.anchors.isEmpty || ambiguous.anchors.allSatisfy { $0.word >= 15_000 || $0.word < 2_030 },
              "a passage found twice is never split between both places")
    }

    static func follower() {
        let text = syntheticBook(seed: 5)
        let aligner = ReadAlongAligner(index: ReadAlongIndex(text: text))
        var follower = ReadAlongFollower(aligner: aligner)
        let credits = (0..<40).map { SpokenWord(text: "credit\($0)", start: Double($0) * 0.3, end: Double($0) * 0.3 + 0.2) }
        let (book, truth) = narrate(text, 8_000..<8_004, start: 12, noisy: false)
        let first = follower.add(credits + book, heardFrom: 0, through: 13.5)
        check(first.anchors.isEmpty && first.span == .init(start: 0, end: 13.5),
              "credits and a few words: nothing yet, but the time is accounted for")
        let (more, moreTruth) = narrate(text, 8_004..<8_150, start: 13.28, noisy: false)
        let second = follower.add(more, heardFrom: 13.5, through: 60)
        let all = truth.merging(moreTruth) { a, _ in a }
        let score = correctness(second.anchors, truth: all)
        check(score.wrong == 0 && second.anchors.contains { $0.word == 8_000 },
              "the carried words are matched with the next batch")
        check(second.span.start == 0, "the retried batch covers from where the carried words began")
        check(follower.hint.map { aligner.index.keyWords[$0 - 1] } == 8_149, "the place carries forward")
    }

    // MARK: - Timings

    static func anchors(_ words: [Int], from start: TimeInterval, step: TimeInterval = 0.4) -> [ReadAlongAnchor] {
        words.enumerated().map { k, word in
            ReadAlongAnchor(word: word, start: start + Double(k) * step, end: start + Double(k) * step + 0.3)
        }
    }

    static func syncMerge() {
        var sync = ReadAlongSync(textSignature: "t", audioSignature: "a")
        sync.merge(anchors(Array(0..<10), from: 0), heard: .init(start: 0, end: 4))
        sync.merge(anchors(Array(20..<30), from: 10), heard: .init(start: 9, end: 14))
        check(sync.anchorCount == 20 && sync.covered == [.init(start: 0, end: 4), .init(start: 9, end: 14)],
              "two stretches, two covered spans")
        sync.merge(anchors(Array(10..<20), from: 4.2), heard: .init(start: 4, end: 9))
        check(sync.covered == [.init(start: 0, end: 14)], "touching spans join")
        check((0..<sync.anchorCount).map { sync.anchor(at: $0).word } == Array(0..<30), "words stay in order")
        // Re-hearing the same stretch replaces what was there.
        sync.merge(anchors(Array(20..<30), from: 10.1), heard: .init(start: 9, end: 14))
        check(sync.anchorCount == 30 && sync.anchor(at: 20).start == 10.1, "a re-heard stretch replaces its old timings")
        // A new stretch that contradicts old ones wins.
        sync.merge([ReadAlongAnchor(word: 5, start: 20, end: 20.3)], heard: .init(start: 19.5, end: 21))
        let words = (0..<sync.anchorCount).map { sync.anchor(at: $0).word }
        let starts = (0..<sync.anchorCount).map { sync.anchor(at: $0).start }
        check(words == words.sorted() && starts == starts.sorted(), "timings never run backwards")
        check(sync.firstGap(from: 0, before: 30) == 14, "first unheard moment")
        check(sync.firstGap(from: 2, before: 13) == nil, "nothing to do inside heard audio")
        check(sync.isCovered(3) && !sync.isCovered(16), "heard or not")
        check(abs(sync.coveredSeconds(from: 10, to: 25) - 5.5) < 0.001, "seconds heard in a window")
    }

    static func syncPositions() {
        var sync = ReadAlongSync(textSignature: "t", audioSignature: "a")
        // Words 0-4 at 10.0, 10.4 … ; a pause; word 5 at 15; words 6-8 missed; word 9 at 18.
        sync.merge(anchors(Array(0..<5), from: 10), heard: .init(start: 9, end: 30))
        sync.merge([ReadAlongAnchor(word: 5, start: 15, end: 15.3),
                    ReadAlongAnchor(word: 9, start: 18, end: 18.3),
                    ReadAlongAnchor(word: 10, start: 30, end: 30.3)], heard: .init(start: 14, end: 31))
        check(sync.position(at: 9.5) == nil, "before the first word: nothing")
        check(sync.position(at: 10.05) == .init(word: 0, exact: true), "on a word")
        check(sync.position(at: 11.9)?.word == 4 && sync.position(at: 14.9)?.word == 4,
              "a pause between sentences stays on the last word")
        check(sync.position(at: 16.2) == .init(word: 5, exact: true), "before the missed words start, still the last word")
        // Words 6-8 go at an ordinary pace (0.42 s) up to word 9: 16.74, 17.16, 17.58.
        let guess = sync.position(at: 17.3)
        check(guess?.word == 7 && guess?.exact == false && sync.position(at: 17.7)?.word == 8,
              "missed words are worked out from their neighbours")
        check(sync.position(at: 18.1) == .init(word: 9, exact: true), "back on a matched word")
        check(sync.position(at: 19) != nil && sync.position(at: 24) == nil,
              "a long silence lets go after a moment")
        check(sync.time(ofWord: 2) == 10.8, "time of a matched word")
        if let t = sync.time(ofWord: 7) {
            check(t > 15.3 && t < 18, "time of a missed word lies between its neighbours")
        } else {
            check(false, "time of a missed word lies between its neighbours")
        }
        check(sync.time(ofWord: 0) == 10 && sync.time(ofWord: 11) == nil, "no time past the last match")
        check(sync.lastWord(before: 17, within: 5) == 5 && sync.lastWord(before: 29, within: 5) == nil,
              "the last word heard, if recent")
        check(sync.nextStart(after: 16)?.word == 9 && sync.nextStart(after: 16)?.start == 18, "the next matched word")
    }

    // MARK: - Store

    static func store() {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("readalong-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = ReadAlongStore(serverKey: "https://music.example.com|me", base: base)
        let epub = sampleEpub()
        guard let text = try? ReadAlongStore.makeText(from: epub, fileExtension: "epub") else {
            check(false, "EPUB bytes become text")
            return
        }
        check(text.words.contains("stormy") && text.title == "The Test Book", "EPUB bytes become text")
        check((try? ReadAlongStore.makeText(from: epub, fileExtension: "bin")) != nil, "an EPUB under another name still reads")
        var unsupported: ReadAlongStore.TextFailure?
        do { _ = try ReadAlongStore.makeText(from: d("%PDF-1.7"), fileExtension: "pdf") } catch {
            unsupported = error as? ReadAlongStore.TextFailure
        }
        check(unsupported == .unsupportedFormat("pdf"), "PDFs are refused with a reason")
        check((try? ReadAlongStore.makeText(from: d("One.\n\nTwo."), fileExtension: "txt"))?.lineCount == 2,
              "text files work")

        let source = ReadAlongSource(kind: .file, reference: "book.epub", title: "Book", added: Date(timeIntervalSince1970: 0))
        check(!store.hasText(bookID: "al-1"), "nothing saved yet")
        do {
            try store.saveText(text, source: source, original: epub, fileExtension: "epub", bookID: "al-1")
            var sync = ReadAlongSync(textSignature: text.signature, audioSignature: "a")
            sync.merge(anchors([1, 2, 3], from: 5), heard: .init(start: 4, end: 7))
            try store.saveSync(sync, bookID: "al-1")
            check(store.hasText(bookID: "al-1") && store.loadText(bookID: "al-1") == text, "text round-trips")
            check(store.loadSync(bookID: "al-1") == sync, "timings round-trip")
            check(store.source(bookID: "al-1") == source, "source round-trips")
            try store.saveText(text, source: source, original: d("One."), fileExtension: "txt", bookID: "al-1")
            let files = (try? FileManager.default.contentsOfDirectory(atPath: store.folder(bookID: "al-1").path)) ?? []
            check(store.loadSync(bookID: "al-1") == nil && files.contains("book.txt") && !files.contains("book.epub"),
                  "a new text drops the old timings and file")
        } catch {
            check(false, "saving works (\(error))")
        }
        store.remove(bookID: "al-1")
        check(!store.hasText(bookID: "al-1"), "removing a book's text")
        let shelf = ReadAlongSource(kind: .companion, reference: "Arthur Conan Doyle/The Test Book",
                                    title: "The Test Book", added: Date(timeIntervalSince1970: 0))
        try? store.saveText(text, source: shelf, original: epub, fileExtension: "epub", bookID: "al-2")
        check(store.source(bookID: "al-2") == shelf && store.source(bookID: "al-2")?.label == "From your server",
              "an EPUB from the server remembers its shelf id")
        store.remove(bookID: "al-2")
        check(!store.folder(bookID: "../../etc").path.contains("/../"), "book ids can't climb out of the folder")
        let a = ReadAlongStore.audioSignature(parts: [("s1", 100), ("s2", 200.4)])
        check(a == ReadAlongStore.audioSignature(parts: [("s1", 100), ("s2", 200.2)]), "audio signature ignores rounding")
        check(a != ReadAlongStore.audioSignature(parts: [("s1", 100), ("s3", 200)]), "different files, different signature")
    }
}
