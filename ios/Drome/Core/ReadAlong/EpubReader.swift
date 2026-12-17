import Foundation

// Read-along text from an EPUB: a ZIP of XHTML chapters listed in reading
// order by the package file. Only the text matters here (headings and
// paragraphs, in order); styling, images and links are dropped. Plain
// Foundation so the tests can compile it with swiftc.

// MARK: - ZIP

/// Just enough ZIP to read an EPUB: the central directory plus stored and
/// deflated entries. No ZIP64, encryption or split archives.
struct ZipArchive {
    struct Entry: Equatable {
        let name: String
        let method: Int
        let flags: Int
        let compressedSize: Int
        let size: Int
        let headerOffset: Int
    }

    enum Failure: Error, Equatable {
        case notZip
        case missing(String)
        case unsupported(String)
        case corrupt(String)
    }

    private let bytes: [UInt8]
    private(set) var entries: [String: Entry] = [:]
    /// Entry names in archive order.
    private(set) var names: [String] = []

    init(data: Data) throws {
        bytes = [UInt8](data)
        guard bytes.count >= 22 else { throw Failure.notZip }
        // The end-of-directory record is last, after a comment of up to 64 KB.
        let lowest = max(0, bytes.count - 22 - 65_535)
        var eocd = -1
        var i = bytes.count - 22
        while i >= lowest {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4b, u32(i) == 0x0605_4b50 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0 else { throw Failure.notZip }
        let count = u16(eocd + 10)
        let directorySize = u32(eocd + 12)
        let directoryOffset = u32(eocd + 16)
        guard directoryOffset + directorySize <= bytes.count else {
            throw Failure.corrupt("central directory")
        }
        var p = directoryOffset
        for _ in 0..<count {
            guard p + 46 <= bytes.count, u32(p) == 0x0201_4b50 else {
                throw Failure.corrupt("directory entry")
            }
            let nameLength = u16(p + 28)
            let extraLength = u16(p + 30)
            let commentLength = u16(p + 32)
            guard p + 46 + nameLength <= bytes.count else { throw Failure.corrupt("entry name") }
            let raw = bytes[(p + 46)..<(p + 46 + nameLength)]
            let name = String(bytes: raw, encoding: .utf8)
                ?? String(bytes: raw, encoding: .isoLatin1) ?? ""
            let entry = Entry(
                name: name,
                method: u16(p + 10),
                flags: u16(p + 8),
                compressedSize: u32(p + 20),
                size: u32(p + 24),
                headerOffset: u32(p + 42))
            if entries[name] == nil { names.append(name) }
            entries[name] = entry
            p += 46 + nameLength + extraLength + commentLength
        }
    }

    /// Exact name first, then ignoring case (some books disagree with their
    /// own manifests about capitals).
    func entry(named name: String) -> Entry? {
        if let entry = entries[name] { return entry }
        let lower = name.lowercased()
        return entries.values.first { $0.name.lowercased() == lower }
    }

    func data(_ name: String) throws -> Data {
        guard let entry = entry(named: name) else { throw Failure.missing(name) }
        guard entry.flags & 1 == 0 else { throw Failure.unsupported("encrypted") }
        let header = entry.headerOffset
        guard header + 30 <= bytes.count, u32(header) == 0x0403_4b50 else {
            throw Failure.corrupt(name)
        }
        let start = header + 30 + u16(header + 26) + u16(header + 28)
        guard start + entry.compressedSize <= bytes.count else { throw Failure.corrupt(name) }
        let raw = Data(bytes[start..<(start + entry.compressedSize)])
        switch entry.method {
        case 0:
            return raw
        case 8:
            if entry.size == 0 { return Data() }
            // `.zlib` is raw DEFLATE (no header), which is what ZIP stores.
            guard let inflated = try? (raw as NSData).decompressed(using: .zlib) as Data else {
                throw Failure.corrupt(name)
            }
            return inflated
        default:
            throw Failure.unsupported("compression method \(entry.method)")
        }
    }

    private func u16(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
    private func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
}

// MARK: - Markup scanning

/// A forgiving tag-and-text scanner for EPUB XML and XHTML. It never
/// validates: unknown entities, stray `<` and unclosed tags pass through,
/// which real-world ebooks need.
enum MarkupScanner {
    enum Event: Equatable {
        case open(name: String, attributes: [String: String], selfClosing: Bool)
        case close(name: String)
        case text(String)
    }

    static func scan(_ data: Data, _ visit: (Event) -> Void) {
        scan(utf8Bytes(data), visit)
    }

    static func scan(_ bytes: [UInt8], _ visit: (Event) -> Void) {
        let n = bytes.count
        var i = 0
        var textStart = 0

        func flushText(_ end: Int) {
            guard end > textStart else { return }
            let raw = String(decoding: bytes[textStart..<end], as: UTF8.self)
            visit(.text(decodeEntities(raw)))
        }
        func find(_ pattern: [UInt8], from start: Int) -> Int? {
            guard !pattern.isEmpty, start <= n - pattern.count else { return nil }
            var k = start
            while k <= n - pattern.count {
                if bytes[k] == pattern[0] {
                    var match = true
                    for m in 1..<pattern.count where bytes[k + m] != pattern[m] {
                        match = false
                        break
                    }
                    if match { return k }
                }
                k += 1
            }
            return nil
        }
        func hasPrefix(_ pattern: [UInt8], at start: Int) -> Bool {
            guard start + pattern.count <= n else { return false }
            for m in 0..<pattern.count where bytes[start + m] != pattern[m] { return false }
            return true
        }

        let lt = UInt8(ascii: "<"), gt = UInt8(ascii: ">")
        let commentOpen = Array("<!--".utf8), commentClose = Array("-->".utf8)
        let cdataOpen = Array("<![CDATA[".utf8), cdataClose = Array("]]>".utf8)

        while i < n {
            guard bytes[i] == lt else {
                i += 1
                continue
            }
            if hasPrefix(commentOpen, at: i) {
                flushText(i)
                i = (find(commentClose, from: i + 4).map { $0 + 3 }) ?? n
                textStart = i
                continue
            }
            if hasPrefix(cdataOpen, at: i) {
                flushText(i)
                let end = find(cdataClose, from: i + 9) ?? n
                if end > i + 9 {
                    visit(.text(String(decoding: bytes[(i + 9)..<end], as: UTF8.self)))
                }
                i = min(n, end + 3)
                textStart = i
                continue
            }
            if i + 1 < n, bytes[i + 1] == UInt8(ascii: "!") || bytes[i + 1] == UInt8(ascii: "?") {
                // Doctype or processing instruction.
                flushText(i)
                var k = i + 2
                while k < n, bytes[k] != gt { k += 1 }
                i = min(n, k + 1)
                textStart = i
                continue
            }
            // A tag runs to the first `>` outside quotes.
            var k = i + 1
            var quote: UInt8 = 0
            while k < n {
                let b = bytes[k]
                if quote != 0 {
                    if b == quote { quote = 0 }
                } else if b == UInt8(ascii: "\"") || b == UInt8(ascii: "'") {
                    quote = b
                } else if b == gt {
                    break
                } else if b == lt {
                    break
                }
                k += 1
            }
            guard k < n, bytes[k] == gt, k > i + 1 else {
                // Not a tag after all: a literal "<" in the text.
                i += 1
                continue
            }
            flushText(i)
            if let event = parseTag(bytes[(i + 1)..<k]) { visit(event) }
            i = k + 1
            textStart = i
        }
        flushText(n)
    }

    /// Bytes as UTF-8, converting UTF-16 files (BOM-marked) first.
    static func utf8Bytes(_ data: Data) -> [UInt8] {
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
            if (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF),
               let text = String(data: data, encoding: .utf16) {
                return Array(text.utf8)
            }
        }
        var bytes = [UInt8](data)
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            bytes.removeFirst(3)
        }
        return bytes
    }

    private static func parseTag(_ slice: ArraySlice<UInt8>) -> Event? {
        var bytes = Array(slice)
        guard !bytes.isEmpty else { return nil }
        if bytes[0] == UInt8(ascii: "/") {
            let name = String(decoding: bytes.dropFirst(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return name.isEmpty ? nil : .close(name: name)
        }
        var selfClosing = false
        while let last = bytes.last, last == 0x20 || last == 0x0A || last == 0x0D || last == 0x09 {
            bytes.removeLast()
        }
        if bytes.last == UInt8(ascii: "/") {
            selfClosing = true
            bytes.removeLast()
        }
        let n = bytes.count
        var i = 0
        func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 }
        while i < n, !isSpace(bytes[i]) { i += 1 }
        let name = String(decoding: bytes[0..<i], as: UTF8.self).lowercased()
        guard !name.isEmpty else { return nil }
        var attributes: [String: String] = [:]
        while i < n {
            while i < n, isSpace(bytes[i]) { i += 1 }
            let nameStart = i
            while i < n, !isSpace(bytes[i]), bytes[i] != UInt8(ascii: "=") { i += 1 }
            let key = String(decoding: bytes[nameStart..<i], as: UTF8.self).lowercased()
            while i < n, isSpace(bytes[i]) { i += 1 }
            var value = ""
            if i < n, bytes[i] == UInt8(ascii: "=") {
                i += 1
                while i < n, isSpace(bytes[i]) { i += 1 }
                if i < n, bytes[i] == UInt8(ascii: "\"") || bytes[i] == UInt8(ascii: "'") {
                    let quote = bytes[i]
                    i += 1
                    let valueStart = i
                    while i < n, bytes[i] != quote { i += 1 }
                    value = String(decoding: bytes[valueStart..<i], as: UTF8.self)
                    i += 1
                } else {
                    let valueStart = i
                    while i < n, !isSpace(bytes[i]) { i += 1 }
                    value = String(decoding: bytes[valueStart..<i], as: UTF8.self)
                }
            }
            if !key.isEmpty { attributes[key] = decodeEntities(value) }
        }
        return .open(name: name, attributes: attributes, selfClosing: selfClosing)
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
        "mdash": "—", "ndash": "–", "hellip": "…", "lsquo": "‘", "rsquo": "’",
        "ldquo": "“", "rdquo": "”", "sbquo": "‚", "bdquo": "„", "laquo": "«", "raquo": "»",
        "lsaquo": "‹", "rsaquo": "›", "shy": "\u{00AD}", "thinsp": "\u{2009}", "ensp": "\u{2002}",
        "emsp": "\u{2003}", "zwsp": "\u{200B}", "zwnj": "\u{200C}", "zwj": "\u{200D}",
        "copy": "©", "reg": "®", "trade": "™", "deg": "°", "middot": "·", "bull": "•",
        "times": "×", "divide": "÷", "frac12": "½", "frac14": "¼", "frac34": "¾",
        "sect": "§", "para": "¶", "dagger": "†", "Dagger": "‡", "prime": "′", "Prime": "″",
        "pound": "£", "euro": "€", "cent": "¢", "yen": "¥", "iexcl": "¡", "iquest": "¿",
        "aacute": "á", "eacute": "é", "iacute": "í", "oacute": "ó", "uacute": "ú", "yacute": "ý",
        "Aacute": "Á", "Eacute": "É", "Iacute": "Í", "Oacute": "Ó", "Uacute": "Ú",
        "agrave": "à", "egrave": "è", "igrave": "ì", "ograve": "ò", "ugrave": "ù",
        "Agrave": "À", "Egrave": "È",
        "acirc": "â", "ecirc": "ê", "icirc": "î", "ocirc": "ô", "ucirc": "û",
        "auml": "ä", "euml": "ë", "iuml": "ï", "ouml": "ö", "uuml": "ü", "yuml": "ÿ",
        "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü",
        "atilde": "ã", "ntilde": "ñ", "otilde": "õ", "Ntilde": "Ñ",
        "ccedil": "ç", "Ccedil": "Ç", "szlig": "ß", "aelig": "æ", "AElig": "Æ",
        "oelig": "œ", "OElig": "Œ", "oslash": "ø", "Oslash": "Ø", "aring": "å", "Aring": "Å",
    ]

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var rest = text[...]
        while let amp = rest.firstIndex(of: "&") {
            out += rest[rest.startIndex..<amp]
            let afterAmp = rest.index(after: amp)
            // Entities are short; look for the ";" within a few characters.
            var semicolon: Substring.Index?
            var probe = afterAmp
            var steps = 0
            while probe < rest.endIndex, steps < 12 {
                let ch = rest[probe]
                if ch == ";" {
                    semicolon = probe
                    break
                }
                if !(ch.isLetter || ch.isNumber || ch == "#") { break }
                probe = rest.index(after: probe)
                steps += 1
            }
            guard let semicolon else {
                out.append("&")
                rest = rest[afterAmp...]
                continue
            }
            let name = String(rest[afterAmp..<semicolon])
            if let decoded = decodeEntity(name) {
                out += decoded
            } else {
                out += rest[amp...semicolon]
            }
            rest = rest[rest.index(after: semicolon)...]
        }
        out += rest
        return out
    }

    private static func decodeEntity(_ name: String) -> String? {
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let value: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                value = UInt32(digits.dropFirst(), radix: 16)
            } else {
                value = UInt32(digits)
            }
            guard let value, let scalar = Unicode.Scalar(value) else { return nil }
            return String(Character(scalar))
        }
        return namedEntities[name]
    }
}

// MARK: - EPUB

/// The readable text of an ebook, chapter by chapter.
struct EpubDocument: Equatable, Sendable {
    struct Block: Equatable, Sendable {
        var text: String
        var isHeading: Bool
    }

    struct Section: Equatable, Sendable {
        /// The chapter's first heading, if it has one.
        var title: String?
        var blocks: [Block]
    }

    var title: String?
    var author: String?
    /// BCP 47 tag from the package, e.g. "en" or "en-US".
    var language: String?
    var sections: [Section]

    var wordCount: Int {
        sections.reduce(0) { total, section in
            total + section.blocks.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        }
    }
}

enum EpubReader {
    enum Failure: Error, Equatable, LocalizedError {
        case notAnEpub
        case drmProtected
        case noText

        var errorDescription: String? {
            switch self {
            case .notAnEpub: return "That file isn't an EPUB Boop can read."
            case .drmProtected: return "This EPUB is copy-protected (DRM), so Boop can't read its text."
            case .noText: return "This book has no text Boop can read along with."
            }
        }
    }

    static func read(_ data: Data) throws -> EpubDocument {
        let zip: ZipArchive
        do {
            zip = try ZipArchive(data: data)
        } catch {
            throw Failure.notAnEpub
        }
        // Encrypted content (Adobe / Apple / Kindle DRM) lists its files here.
        if let rights = try? zip.data("META-INF/encryption.xml"), isContentEncrypted(rights) {
            throw Failure.drmProtected
        }
        guard let packagePath = packagePath(in: zip),
              let packageData = try? zip.data(packagePath) else {
            throw Failure.notAnEpub
        }
        let package = parsePackage(packageData)
        let base = directory(of: packagePath)
        var sections: [EpubDocument.Section] = []
        for href in package.readingOrder {
            let path = resolve(href, relativeTo: base)
            guard let data = (try? zip.data(path))
                ?? (try? zip.data(percentDecoded(path))) else { continue }
            let (title, blocks) = textBlocks(fromXHTML: data)
            if !blocks.isEmpty {
                sections.append(EpubDocument.Section(title: title, blocks: blocks))
            }
        }
        guard !sections.isEmpty else { throw Failure.noText }
        return EpubDocument(title: package.title, author: package.creator,
                            language: package.language, sections: sections)
    }

    /// A plain-text book: blank lines separate paragraphs (or every line is
    /// one, when the file has no blank lines at all).
    static func document(fromPlainText text: String, title: String? = nil) throws -> EpubDocument {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let hasBlankLines = normalized.contains("\n\n")
        let rawParagraphs = hasBlankLines
            ? normalized.components(separatedBy: "\n\n")
            : normalized.components(separatedBy: "\n")
        let blocks = rawParagraphs
            .map { collapseWhitespace($0) }
            .filter { !$0.isEmpty }
            .map { EpubDocument.Block(text: $0, isHeading: false) }
        guard !blocks.isEmpty else { throw Failure.noText }
        return EpubDocument(title: title, author: nil, language: nil,
                            sections: [EpubDocument.Section(title: nil, blocks: blocks)])
    }

    // MARK: Package

    struct Package: Equatable {
        var title: String?
        var creator: String?
        var language: String?
        /// Spine documents in reading order (manifest hrefs, still relative).
        var readingOrder: [String]
    }

    static func packagePath(in zip: ZipArchive) -> String? {
        if let container = try? zip.data("META-INF/container.xml") {
            var path: String?
            MarkupScanner.scan(container) { event in
                if path == nil, case let .open(name, attributes, _) = event,
                   localName(name) == "rootfile", let full = attributes["full-path"], !full.isEmpty {
                    path = full
                }
            }
            if let path { return path }
        }
        return zip.names.first { $0.lowercased().hasSuffix(".opf") }
    }

    static func parsePackage(_ data: Data) -> Package {
        var title: String?, creator: String?, language: String?
        var capturing: String?
        var captured = ""
        var manifest: [String: (href: String, type: String, properties: String)] = [:]
        var spine: [String] = []
        MarkupScanner.scan(data) { event in
            switch event {
            case let .open(name, attributes, selfClosing):
                let local = localName(name)
                switch local {
                case "item":
                    if let id = attributes["id"], let href = attributes["href"] {
                        manifest[id] = (href, (attributes["media-type"] ?? "").lowercased(),
                                        (attributes["properties"] ?? "").lowercased())
                    }
                case "itemref":
                    if let idref = attributes["idref"], (attributes["linear"] ?? "yes").lowercased() != "no" {
                        spine.append(idref)
                    }
                case "title", "creator", "language":
                    if !selfClosing, name.hasPrefix("dc:") || name == local {
                        capturing = local
                        captured = ""
                    }
                default:
                    break
                }
            case let .text(text):
                if capturing != nil { captured += text }
            case let .close(name):
                let local = localName(name)
                guard let field = capturing, field == local else { return }
                let value = collapseWhitespace(captured)
                capturing = nil
                guard !value.isEmpty else { return }
                switch field {
                case "title": if title == nil { title = value }
                case "creator": if creator == nil { creator = value }
                default: if language == nil { language = value }
                }
            }
        }
        let readable: Set<String> = ["application/xhtml+xml", "text/html", "application/xml", "text/xml", ""]
        let order = spine.compactMap { id -> String? in
            guard let item = manifest[id], readable.contains(item.type),
                  !item.properties.split(separator: " ").contains("nav") else { return nil }
            return item.href
        }
        return Package(title: title, creator: creator, language: language, readingOrder: order)
    }

    // MARK: XHTML text

    /// Elements whose whole content is skipped: not part of the narration.
    private static let skippedElements: Set<String> = [
        "head", "script", "style", "svg", "math", "nav", "template", "noscript",
        "iframe", "object", "rt", "rp", "audio", "video", "title",
    ]

    /// Elements that start and end a block of text.
    private static let blockElements: Set<String> = [
        "p", "div", "li", "blockquote", "section", "article", "header", "footer", "aside",
        "figure", "figcaption", "pre", "table", "tr", "dt", "dd", "ul", "ol", "dl", "hr",
        "address", "center", "main", "caption", "body", "br",
        "h1", "h2", "h3", "h4", "h5", "h6",
    ]

    private static let skippedTypes = ["footnote", "endnote", "rearnote", "noteref", "pagebreak", "toc"]

    /// Paragraph and heading text of one XHTML document, plus its first
    /// heading as a title.
    static func textBlocks(fromXHTML data: Data) -> (title: String?, blocks: [EpubDocument.Block]) {
        var blocks: [EpubDocument.Block] = []
        var current = ""
        var headingDepth = 0
        var skipName: String?
        var skipDepth = 0
        var superscript: String?
        var superscriptDepth = 0
        var title: String?

        func flush() {
            let text = collapseWhitespace(current)
            if !text.isEmpty {
                let heading = headingDepth > 0
                blocks.append(EpubDocument.Block(text: text, isHeading: heading))
                if heading, title == nil { title = text }
            }
            current = ""
        }
        func isHeadingTag(_ local: String) -> Bool {
            local.count == 2 && local.hasPrefix("h") && local != "hr" && local != "br"
        }

        func shouldSkip(_ local: String, _ attributes: [String: String]) -> Bool {
            if skippedElements.contains(local) { return true }
            let type = (attributes["epub:type"] ?? "") + " " + (attributes["role"] ?? "")
            if !type.trimmingCharacters(in: .whitespaces).isEmpty {
                let lowered = type.lowercased()
                if skippedTypes.contains(where: { lowered.contains($0) }) { return true }
            }
            if (attributes["aria-hidden"] ?? "").lowercased() == "true" { return true }
            return false
        }

        MarkupScanner.scan(data) { event in
            switch event {
            case let .open(name, attributes, selfClosing):
                let local = localName(name)
                if let skipping = skipName {
                    if local == skipping, !selfClosing { skipDepth += 1 }
                    return
                }
                if shouldSkip(local, attributes) {
                    if !selfClosing {
                        skipName = local
                        skipDepth = 1
                    }
                    return
                }
                if local == "sup" {
                    if superscript == nil { superscript = "" }
                    if !selfClosing { superscriptDepth += 1 }
                    return
                }
                if local == "br", headingDepth > 0 {
                    // "II.<br/>THE RED-HEADED LEAGUE" is one heading.
                    current += " "
                } else if blockElements.contains(local) {
                    flush()
                    if isHeadingTag(local), !selfClosing { headingDepth += 1 }
                } else if local == "td" || local == "th" {
                    current += " "
                } else if local == "img", let alt = attributes["alt"], alt.count == 1,
                          alt.first?.isLetter == true {
                    // A drop-cap picture stands for its letter: "T" + "he day".
                    current += alt
                }
            case let .close(name):
                let local = localName(name)
                if let skipping = skipName {
                    if local == skipping {
                        skipDepth -= 1
                        if skipDepth <= 0 {
                            skipName = nil
                            skipDepth = 0
                        }
                    }
                    return
                }
                if local == "sup", superscript != nil {
                    superscriptDepth -= 1
                    if superscriptDepth <= 0 {
                        let note = superscript ?? ""
                        superscript = nil
                        superscriptDepth = 0
                        // Footnote markers ("12", "*", "†") aren't read aloud.
                        if !isNoteMarker(note) { current += note }
                    }
                    return
                }
                if blockElements.contains(local) {
                    flush()
                    if isHeadingTag(local), headingDepth > 0 { headingDepth -= 1 }
                }
            case let .text(text):
                guard skipName == nil else { return }
                if superscript != nil {
                    superscript! += text
                } else {
                    current += text
                }
            }
        }
        flush()
        return (title, blocks)
    }

    private static func isNoteMarker(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        guard trimmed.count <= 4 else { return false }
        return trimmed.allSatisfy { $0.isNumber || "*†‡§¶[]()".contains($0) }
    }

    private static func isContentEncrypted(_ data: Data) -> Bool {
        // Font obfuscation (IDPF / Adobe) is harmless; anything else is DRM.
        var encryptedData = 0
        var fontsOnly = true
        var inEncryptedData = false
        MarkupScanner.scan(data) { event in
            switch event {
            case let .open(name, attributes, _):
                let local = localName(name)
                if local == "encrypteddata" {
                    encryptedData += 1
                    inEncryptedData = true
                } else if inEncryptedData, local == "cipherreference",
                          let uri = attributes["uri"]?.lowercased() {
                    let isFont = [".ttf", ".otf", ".woff", ".woff2"].contains { uri.hasSuffix($0) }
                    if !isFont { fontsOnly = false }
                }
            case let .close(name):
                if localName(name) == "encrypteddata" { inEncryptedData = false }
            case .text:
                break
            }
        }
        return encryptedData > 0 && !fontsOnly
    }

    // MARK: Paths and text helpers

    static func localName(_ name: String) -> String {
        guard let colon = name.lastIndex(of: ":") else { return name }
        return String(name[name.index(after: colon)...])
    }

    static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[...slash])
    }

    /// A manifest href joined to the package folder: no fragment, no `./` or
    /// `../`, still percent-encoded (callers retry decoded).
    static func resolve(_ href: String, relativeTo base: String) -> String {
        var path = href
        if let hash = path.firstIndex(of: "#") { path = String(path[..<hash]) }
        if let query = path.firstIndex(of: "?") { path = String(path[..<query]) }
        let joined = path.hasPrefix("/") ? String(path.dropFirst()) : base + path
        var parts: [Substring] = []
        for part in joined.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(part)
        }
        return parts.joined(separator: "/")
    }

    static func percentDecoded(_ path: String) -> String {
        path.removingPercentEncoding ?? path
    }

    /// Runs of whitespace (no-break spaces included) become one space; soft
    /// hyphens and zero-width characters go.
    static func collapseWhitespace(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x00AD, 0x200B, 0x200C, 0x200D, 0xFEFF:
                continue
            default:
                break
            }
            if scalar.properties.isWhitespace {
                pendingSpace = true
                continue
            }
            if pendingSpace, !out.isEmpty { out.unicodeScalars.append(" ") }
            pendingSpace = false
            out.unicodeScalars.append(scalar)
        }
        return out
    }
}
