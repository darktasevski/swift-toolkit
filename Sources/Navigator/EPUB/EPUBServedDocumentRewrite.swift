//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared

/// Rewrites a served HTML or XML document so that nothing in it names an outside host where
/// WebKit would contact that host before the reader chose to:
///
/// - a `<link>` resource hint (`preconnect`, `dns-prefetch`, …) naming an outside host is removed;
/// - an `href` naming an outside host is served as `x-hearth-outbound:` plus its absolute URL,
///   which has no host for WebKit to look up when the link is touched.
///   `EPUBOutboundLinkWrapper.unwrap(_:)` takes the wrapper off wherever a link URL reaches Swift;
/// - the markup a `srcdoc` attribute holds is a document of its own, and gets the same treatment.
///
/// The pass never decides where markup is not. An XML document is read by XML's grammar, which
/// says exactly where a comment, a CDATA section and a processing instruction end, and it is
/// served without its internal subset. An HTML document has no skipped spans: every tag a parser
/// can open is judged, wherever the HTML parser would have read it as text. That is a `<` and a
/// letter, unless an earlier one has no `>` after it yet. An `href` is judged on every element,
/// since which elements are links depends on their namespace.
///
/// It reads the bytes as markup without decoding them: every character it acts on is ASCII, so the
/// rest of the document passes through untouched in any ASCII-compatible encoding. A UTF-16
/// document is read as UTF-8 and written back in its own byte order. `EPUBServedDocumentEncoding`
/// names the encoding the bytes were read in, which the server states in its response.
struct EPUBServedDocumentRewrite {
    /// The grammar a served document is read by.
    enum Syntax {
        case xml
        case html

        /// `nil` for a media type WebKit does not render as a document.
        init?(mediaType: MediaType) {
            if mediaType.matches(.html) {
                self = .html
            } else if
                mediaType.structuredSyntaxSuffix == "+xml"
                || mediaType.matchesAny("application/xml", "text/xml", "text/xsl")
            {
                self = .xml
            } else {
                return nil
            }
        }
    }

    /// The scheme the document is served on, which a protocol-relative URL resolves to.
    private let scheme: [UInt8]
    /// The publication's `host[:port]`, lowercased.
    private let authority: [UInt8]
    private let syntax: Syntax

    init(publicationBaseURL: AbsoluteURL, syntax: Syntax) {
        self.syntax = syntax
        scheme = Array(publicationBaseURL.scheme.rawValue.lowercased().utf8)
        let afterScheme = publicationBaseURL.string.utf8.drop { $0 != UInt8(ascii: ":") }.dropFirst()
        authority = afterScheme
            .drop { $0 == UInt8(ascii: "/") }
            .prefix { $0 != UInt8(ascii: "/") && $0 != UInt8(ascii: "?") && $0 != UInt8(ascii: "#") }
            .map(Self.lowercased)
    }

    func callAsFunction(_ document: Data) -> Data {
        let bytes = [UInt8](document)
        if let utf16 = UTF16Document(bytes) {
            return rewritten(utf16.utf8, depth: 0, syntax: syntax).map { Data(utf16.encoded($0)) } ?? document
        }
        return rewritten(bytes, depth: 0, syntax: syntax).map { Data($0) } ?? document
    }

    /// How deep `srcdoc` documents are followed. A deeper one is served empty, since its links
    /// would go unread.
    private static let maximumSrcdocDepth = 8

    /// Bytes of the document to serve differently.
    private struct Edit {
        let range: Range<Int>
        let bytes: [UInt8]
    }

    /// `input` rewritten, or `nil` when it needs no rewrite.
    private func rewritten(_ input: [UInt8], depth: Int, syntax: Syntax) -> [UInt8]? {
        var edits: [Edit] = []
        var index = 0
        // A terminator that is missing once is missing for every later construct too.
        var hasNoCommentEnd = false
        var hasNoSectionEnd = false
        var hasNoInstructionEnd = false
        var hasReadDoctype = false
        var tags = StartTagReader(input)

        func end(of terminator: StaticString, from start: Int, missing: inout Bool) -> Int? {
            guard !missing, let found = Self.find(terminator, in: input, from: start) else {
                missing = true
                return nil
            }
            return found + terminator.utf8CodeUnitCount
        }

        while let open = input[index...].firstIndex(of: UInt8(ascii: "<")) {
            index = open + 1
            guard index < input.count else { break }
            let next = input[index]

            switch syntax {
            case .xml:
                // A construct that does not end hides nothing: reading goes on inside it.
                if Self.hasPrefix(input, at: open, "<!--") {
                    index = end(of: "-->", from: open + 4, missing: &hasNoCommentEnd) ?? index
                    continue
                }
                if Self.hasPrefix(input, at: open, "<![CDATA[") {
                    index = end(of: "]]>", from: open + 9, missing: &hasNoSectionEnd) ?? index
                    continue
                }
                if next == UInt8(ascii: "?") {
                    index = end(of: "?>", from: open + 2, missing: &hasNoInstructionEnd) ?? index
                    continue
                }
                if !hasReadDoctype, Self.hasPrefix(input, at: open, "<!DOCTYPE", ignoringCase: true) {
                    hasReadDoctype = true
                    let declaration = Self.documentTypeDeclaration(in: input, at: open)
                    if let subset = declaration.subset {
                        edits.append(Edit(range: subset, bytes: []))
                    }
                    index = declaration.end ?? index
                    continue
                }
                if next == UInt8(ascii: "!") || next == UInt8(ascii: "/") || Self.isASCIIWhitespace(next) {
                    continue
                }
            case .html:
                guard Self.isASCIILetter(next) else { continue }
            }
            // No parser state that a start tag's `<` leaves comes back to markup without a `>`
            // (WHATWG HTML § Tokenization; in XML, a `<` inside a tag is fatal), so no `<` before
            // the next `>` opens a tag. Reading goes on there, never after the tag as read: where
            // a tag ends is the parser's call, and a tag inside a quoted value is judged too.
            index = input[index...].firstIndex(of: UInt8(ascii: ">")).map { $0 + 1 } ?? input.count
            guard let tag = tags.read(at: open) else { continue }

            // A tag that joined an earlier read has not seen all of its attributes, so it is not
            // judged as a hint. Its `href` is wrapped like any other, which leaves a hint no host.
            if
                let tagEnd = tag.end,
                Self.localName(of: input[tag.name]) == Self.link,
                isOutsideResourceHint(tag, in: input)
            {
                edits.append(Edit(range: open ..< endOfElement(tag, endingAt: tagEnd, in: input), bytes: []))
            }
            // A hint's attributes are judged too: no other tag reads them, and its removal is
            // not applied when it starts inside an earlier edit.
            for attribute in tag.attributes {
                guard let value = attribute.value else { continue }
                if input[attribute.name].map(Self.lowercased) == Self.srcdoc, let quoted = attribute.quotedValue {
                    if depth >= Self.maximumSrcdocDepth {
                        edits.append(Edit(range: quoted, bytes: Array("\"\"".utf8)))
                    } else if let document = rewritten(CharacterReference.decoded(input[value]), depth: depth + 1, syntax: .html) {
                        edits.append(Edit(range: quoted, bytes: Self.quotedAttributeValue(document)))
                    }
                } else if Self.isHref(input[attribute.name]), let wrap = outboundWrap(of: input[value]) {
                    edits.append(contentsOf: wrap)
                }
            }
        }

        guard !edits.isEmpty else {
            return nil
        }
        // Tags are judged where they overlap, so edits can too. The one that starts first wins:
        // it removes the bytes the other is in, rewrites them as a document of its own, or is
        // the same edit made twice.
        edits.sort { ($0.range.lowerBound, $1.range.upperBound) < ($1.range.lowerBound, $0.range.upperBound) }
        var output: [UInt8] = []
        output.reserveCapacity(input.count + 256)
        var copied = 0
        var applied: Range<Int>?
        for edit in edits where edit.range.lowerBound >= copied && edit.range != applied {
            output.append(contentsOf: input[copied ..< edit.range.lowerBound])
            output.append(contentsOf: edit.bytes)
            copied = edit.range.upperBound
            applied = edit.range
        }
        output.append(contentsOf: input[copied...])
        return output
    }

    // MARK: - Document type declaration

    /// Reads the XML document type declaration whose `<` is at `open`.
    ///
    /// - Returns: its internal subset, brackets included, and the index after the declaration.
    ///   A subset that never ends runs to the end of the document. `end` is `nil` when the
    ///   declaration never ends.
    private static func documentTypeDeclaration(in input: [UInt8], at open: Int) -> (subset: Range<Int>?, end: Int?) {
        var subset: Range<Int>?
        var index = open + 9
        while index < input.count {
            switch input[index] {
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                guard let close = input[(index + 1)...].firstIndex(of: input[index]) else {
                    return (subset, nil)
                }
                index = close + 1
            case UInt8(ascii: "["):
                guard let close = endOfInternalSubset(in: input, from: index + 1) else {
                    return (index ..< input.count, input.count)
                }
                subset = (subset?.lowerBound ?? index) ..< close
                index = close
            case UInt8(ascii: ">"):
                return (subset, index + 1)
            default:
                index += 1
            }
        }
        return (subset, nil)
    }

    /// The index after the `]` that closes the internal subset whose content starts at `start`.
    /// A `]` in a comment, a processing instruction or a literal closes nothing.
    private static func endOfInternalSubset(in input: [UInt8], from start: Int) -> Int? {
        var index = start
        while index < input.count {
            switch input[index] {
            case UInt8(ascii: "]"):
                return index + 1
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                guard let close = input[(index + 1)...].firstIndex(of: input[index]) else { return nil }
                index = close + 1
            case UInt8(ascii: "<") where hasPrefix(input, at: index, "<!--"):
                guard let end = find("-->", in: input, from: index + 4) else { return nil }
                index = end + 3
            case UInt8(ascii: "<") where hasPrefix(input, at: index, "<?"):
                guard let end = find("?>", in: input, from: index + 2) else { return nil }
                index = end + 2
            default:
                index += 1
            }
        }
        return nil
    }

    // MARK: - Resource hints

    private static let hintRelations: Set<[UInt8]> = [
        "preconnect", "dns-prefetch", "prefetch", "preload", "modulepreload", "prerender",
    ].reduce(into: []) { $0.insert(Array($1.utf8)) }

    private func isOutsideResourceHint(_ tag: StartTag, in input: [UInt8]) -> Bool {
        var isHint = false
        var isOutside = false
        for attribute in tag.attributes {
            guard let value = attribute.value else { continue }
            let name = input[attribute.name].map(Self.lowercased)
            if name == Self.rel {
                let relations = CharacterReference.decoded(input[value]).map(Self.lowercased).split(whereSeparator: Self.isASCIIWhitespace)
                isHint = isHint || relations.contains { Self.hintRelations.contains(Array($0)) }
            } else if name == Self.href {
                isOutside = isOutside || outboundWrap(of: input[value]) != nil
            }
        }
        return isHint && isOutside
    }

    /// Where the element `tag` starts ends: after the tag, or after an end tag that follows it with
    /// only whitespace between, as XHTML may write a `<link>`.
    private func endOfElement(_ tag: StartTag, endingAt end: Int, in input: [UInt8]) -> Int {
        guard !tag.isSelfClosing else {
            return end
        }
        var index = end
        while index < input.count, Self.isASCIIWhitespace(input[index]) {
            index += 1
        }
        guard
            Self.hasPrefix(input, at: index, "</"),
            input[(index + 2)...].starts(with: input[tag.name], by: { Self.lowercased($0) == Self.lowercased($1) })
        else {
            return end
        }
        index += 2 + tag.name.count
        while index < input.count, Self.isASCIIWhitespace(input[index]) {
            index += 1
        }
        guard index < input.count, input[index] == UInt8(ascii: ">") else {
            return end
        }
        return index + 1
    }

    // MARK: - Outbound links

    private static let specialSchemes: Set<[UInt8]> = ["http", "https", "ws", "wss", "ftp"]
        .reduce(into: []) { $0.insert(Array($1.utf8)) }

    /// The edits that wrap the URL attribute value `value`, when the URL names a host other than
    /// the publication's; `nil` when it names none, or the publication's.
    ///
    /// The value is read the way the page's parsers read it: character references are decoded,
    /// leading spaces and embedded tabs and newlines are dropped, and `http:`, `https:`, `ws:`,
    /// `wss:` and `ftp:` have a host however many slashes follow them. Only the scheme, its slashes
    /// and the backslashes such a scheme reads as slashes are rewritten; the rest of the value is
    /// served as written, so that a tag judged inside the value keeps its own edits.
    private func outboundWrap(of value: ArraySlice<UInt8>) -> [Edit]? {
        var reader = ValueReader(value)
        reader.skipLeadingSpace()

        var urlScheme: [UInt8]
        if reader.consume(UInt8(ascii: "/")) {
            // `//host/…` takes the document's scheme.
            guard reader.consume(UInt8(ascii: "/")) else { return nil }
            urlScheme = scheme
        } else {
            guard let parsed = reader.consumeScheme() else { return nil }
            urlScheme = parsed
            if Self.specialSchemes.contains(urlScheme) {
                while reader.consumeSlash() {}
            } else if urlScheme == Self.file {
                guard reader.consumeSlash(), reader.consumeSlash() else { return nil }
            } else {
                // The wrapper scheme included: `x-hearth-outbound://host` has a host too.
                guard reader.consume(UInt8(ascii: "/")), reader.consume(UInt8(ascii: "/")) else { return nil }
            }
        }
        let readsBackslashAsSlash = Self.specialSchemes.contains(urlScheme) || urlScheme == Self.file

        var rest = value[reader.index...]
        while let last = rest.last, last <= 0x20 {
            rest = rest.dropLast()
        }
        let host = rest.prefix { !Self.isAuthorityEnd($0) }
        guard !host.isEmpty || Self.specialSchemes.contains(urlScheme) else {
            return nil
        }
        if urlScheme == scheme, host.map(Self.lowercased) == authority {
            return nil
        }
        var edits = [Edit(
            range: value.startIndex ..< reader.index,
            bytes: Self.wrapperScheme + [UInt8(ascii: ":")] + urlScheme + Array("://".utf8)
        )]
        if readsBackslashAsSlash {
            // Inside the wrapper a backslash is no longer a separator, so it is written as the
            // slash the page's parser reads it as, up to the query.
            let pathEnd = rest.firstIndex { $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "#") } ?? rest.endIndex
            for index in rest[..<pathEnd].indices where rest[index] == UInt8(ascii: "\\") {
                edits.append(Edit(range: index ..< index + 1, bytes: [UInt8(ascii: "/")]))
            }
        }
        if rest.endIndex < value.endIndex {
            edits.append(Edit(range: rest.endIndex ..< value.endIndex, bytes: []))
        }
        return edits
    }

    // MARK: - Bytes

    private static let link = Array("link".utf8)
    private static let srcdoc = Array("srcdoc".utf8)
    private static let rel = Array("rel".utf8)
    private static let href = Array("href".utf8)
    private static let file = Array("file".utf8)
    private static let wrapperScheme = Array(EPUBOutboundLinkWrapper.scheme.utf8)

    fileprivate static func lowercased(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A") ... UInt8(ascii: "Z")).contains(byte) ? byte + 0x20 : byte
    }

    fileprivate static func isASCIILetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(lowercased(byte))
    }

    fileprivate static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
    }

    fileprivate static func isNameEnd(_ byte: UInt8) -> Bool {
        isASCIIWhitespace(byte) || byte == UInt8(ascii: "/") || byte == UInt8(ascii: ">")
    }

    private static func isAuthorityEnd(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "/") || byte == UInt8(ascii: "\\") || byte == UInt8(ascii: "?") || byte == UInt8(ascii: "#")
    }

    /// The name without its namespace prefix, lowercased.
    private static func localName(of name: ArraySlice<UInt8>) -> [UInt8] {
        let local = name.lastIndex(of: UInt8(ascii: ":")).map { name[(name.index(after: $0))...] } ?? name
        return local.map(lowercased)
    }

    /// `href`, or `href` in a namespace such as `xlink:href`.
    private static func isHref(_ name: ArraySlice<UInt8>) -> Bool {
        localName(of: name) == href
    }

    private static func hasPrefix(_ input: [UInt8], at index: Int, _ prefix: StaticString, ignoringCase: Bool = false) -> Bool {
        prefix.withUTF8Buffer { prefix in
            input[index...].starts(with: prefix) { ignoringCase ? lowercased($0) == lowercased($1) : $0 == $1 }
        }
    }

    private static func find(_ needle: StaticString, in input: [UInt8], from start: Int) -> Int? {
        needle.withUTF8Buffer { needle in
            var index = start
            while let candidate = input[index...].firstIndex(of: needle[0]) {
                if input[candidate...].starts(with: needle) {
                    return candidate
                }
                index = candidate + 1
            }
            return nil
        }
    }

    /// `value` as a double-quoted attribute value that decodes back to it.
    private static func quotedAttributeValue(_ value: [UInt8]) -> [UInt8] {
        var quoted: [UInt8] = [UInt8(ascii: "\"")]
        quoted.reserveCapacity(value.count + value.count / 8 + 2)
        for byte in value {
            switch byte {
            case UInt8(ascii: "&"): quoted.append(contentsOf: Array("&amp;".utf8))
            case UInt8(ascii: "\""): quoted.append(contentsOf: Array("&quot;".utf8))
            case UInt8(ascii: "<"): quoted.append(contentsOf: Array("&lt;".utf8))
            default: quoted.append(byte)
            }
        }
        quoted.append(UInt8(ascii: "\""))
        return quoted
    }
}

/// A start tag's name and attributes, as byte ranges of the document.
private struct StartTag {
    struct Attribute {
        let name: Range<Int>
        /// Without its quotes. `nil` for an attribute written without a value.
        let value: Range<Int>?
        /// With its quotes, when it has them.
        let quotedValue: Range<Int>?
    }

    let name: Range<Int>
    /// The attributes no earlier read had reached.
    var attributes: [Attribute] = []
    var isSelfClosing = false
    /// The index after the closing `>`; `nil` when the read joined an earlier one.
    var end: Int?
}

/// Reads the start tags of one document, so that all of them together cost one pass.
///
/// A `>` inside a quoted value lets tags overlap, and from one attribute on, two overlapping reads
/// see the same bytes. So an attribute is read once, by the first tag to reach it, and a later tag
/// stops there. Each kind of scan remembers where its last one ended.
private struct StartTagReader {
    private let input: [UInt8]
    private var readAttributes = Set<Int>()
    private var nameEnd = NextIndex(of: .nameEnd)
    private var attributeNameEnd = NextIndex(of: .attributeNameEnd)
    private var unquotedValueEnd = NextIndex(of: .unquotedValueEnd)
    private var doubleQuote = NextIndex(of: .byte(UInt8(ascii: "\"")))
    private var singleQuote = NextIndex(of: .byte(UInt8(ascii: "'")))

    init(_ input: [UInt8]) {
        self.input = input
    }

    /// The start tag whose `<` is at `open`; `nil` when the document ends inside it.
    mutating func read(at open: Int) -> StartTag? {
        guard var index = nameEnd(from: open + 1, in: input) else { return nil }
        var tag = StartTag(name: (open + 1) ..< index)

        while true {
            while index < input.count, EPUBServedDocumentRewrite.isASCIIWhitespace(input[index]) {
                index += 1
            }
            guard index < input.count else { return nil }
            if input[index] == UInt8(ascii: ">") {
                tag.end = index + 1
                return tag
            }
            if input[index] == UInt8(ascii: "/") {
                index += 1
                tag.isSelfClosing = index < input.count && input[index] == UInt8(ascii: ">")
                continue
            }
            guard readAttributes.insert(index).inserted else {
                return tag
            }

            // Whatever starts an attribute name is part of it, an `=` included.
            let attributeStart = index
            index = attributeNameEnd(from: index + 1, in: input) ?? input.count
            let attributeName = attributeStart ..< index
            while index < input.count, EPUBServedDocumentRewrite.isASCIIWhitespace(input[index]) {
                index += 1
            }
            guard index < input.count, input[index] == UInt8(ascii: "=") else {
                tag.attributes.append(.init(name: attributeName, value: nil, quotedValue: nil))
                continue
            }
            index += 1
            while index < input.count, EPUBServedDocumentRewrite.isASCIIWhitespace(input[index]) {
                index += 1
            }
            guard index < input.count else { return nil }

            if input[index] == UInt8(ascii: "\"") || input[index] == UInt8(ascii: "'") {
                let close = input[index] == UInt8(ascii: "\"")
                    ? doubleQuote(from: index + 1, in: input)
                    : singleQuote(from: index + 1, in: input)
                guard let close else { return nil }
                tag.attributes.append(.init(name: attributeName, value: (index + 1) ..< close, quotedValue: index ..< (close + 1)))
                index = close + 1
            } else {
                let valueStart = index
                index = unquotedValueEnd(from: index, in: input) ?? input.count
                tag.attributes.append(.init(name: attributeName, value: valueStart ..< index, quotedValue: valueStart ..< index))
            }
        }
    }
}

/// The first index at or after a position whose byte is of one kind. It remembers its last
/// answer, so scans that start inside the stretch an earlier one covered read nothing again.
private struct NextIndex {
    enum Kind {
        /// Whitespace, `/` or `>`.
        case nameEnd
        /// A name's end or `=`.
        case attributeNameEnd
        /// Whitespace or `>`.
        case unquotedValueEnd
        case byte(UInt8)

        func matches(_ byte: UInt8) -> Bool {
            switch self {
            case .nameEnd: EPUBServedDocumentRewrite.isNameEnd(byte)
            case .attributeNameEnd: EPUBServedDocumentRewrite.isNameEnd(byte) || byte == UInt8(ascii: "=")
            case .unquotedValueEnd: EPUBServedDocumentRewrite.isASCIIWhitespace(byte) || byte == UInt8(ascii: ">")
            case let .byte(expected): byte == expected
            }
        }
    }

    private let kind: Kind
    /// No byte of the kind lies in `covered.from ..< (covered.found ?? end of input)`.
    private var covered: (from: Int, found: Int?)?

    init(of kind: Kind) {
        self.kind = kind
    }

    mutating func callAsFunction(from start: Int, in input: [UInt8]) -> Int? {
        if let covered, start >= covered.from, covered.found.map({ start <= $0 }) ?? true {
            return covered.found
        }
        // A scan that starts before the covered stretch reads only up to it.
        let known = covered.flatMap { start < $0.from ? $0 : nil }
        var index = start
        let limit = known?.from ?? input.count
        while index < limit {
            if kind.matches(input[index]) {
                covered = (start, index)
                return index
            }
            index += 1
        }
        covered = (start, known?.found)
        return known?.found
    }
}

/// A document read as UTF-16: one that starts with a byte order mark or with the UTF-16 bytes of
/// `<?`.
private struct UTF16Document {
    private let isBigEndian: Bool
    private let byteOrderMark: [UInt8]
    /// The document as UTF-8, without its byte order mark.
    let utf8: [UInt8]

    init?(_ bytes: [UInt8]) {
        guard let (isBigEndian, byteOrderMark) = EPUBServedDocumentEncoding.utf16Start(of: bytes) else {
            return nil
        }
        (self.isBigEndian, self.byteOrderMark) = (isBigEndian, byteOrderMark)
        let content = bytes[byteOrderMark.count...]
        var units: [UInt16] = []
        units.reserveCapacity(content.count / 2)
        var index = content.startIndex
        while index + 1 < content.endIndex {
            let (first, second) = (UInt16(content[index]), UInt16(content[index + 1]))
            units.append(isBigEndian ? first << 8 | second : second << 8 | first)
            index += 2
        }
        utf8 = Array(String(decoding: units, as: UTF16.self).utf8)
    }

    /// `utf8` in the document's own byte order, behind its byte order mark.
    func encoded(_ utf8: [UInt8]) -> [UInt8] {
        var bytes = byteOrderMark
        bytes.reserveCapacity(byteOrderMark.count + utf8.count * 2)
        for unit in String(decoding: utf8, as: UTF8.self).utf16 {
            let (high, low) = (UInt8(unit >> 8), UInt8(unit & 0xFF))
            bytes.append(contentsOf: isBigEndian ? [high, low] : [low, high])
        }
        return bytes
    }
}

/// The character references an HTML or XHTML parser decodes in an attribute value, as far as what
/// they decode to starts with an ASCII character. Every other reference is left as written: what
/// it decodes to is never markup, a URL scheme, or a slash.
private enum CharacterReference {
    /// `value` with its references decoded.
    static func decoded(_ value: ArraySlice<UInt8>) -> [UInt8] {
        characters(of: value).map(\.byte)
    }

    /// Each decoded byte of `value`, with the index after the bytes it was written as.
    static func characters(of value: ArraySlice<UInt8>) -> [(byte: UInt8, end: Int)] {
        var characters: [(byte: UInt8, end: Int)] = []
        characters.reserveCapacity(value.count)
        var index = value.startIndex
        while index < value.endIndex {
            if value[index] == UInt8(ascii: "&"), let (bytes, end) = reference(in: value, at: index) {
                characters.append(contentsOf: bytes.map { ($0, end) })
                index = end
            } else {
                characters.append((value[index], index + 1))
                index += 1
            }
        }
        return characters
    }

    /// The ASCII a reference starting at `index` decodes to, and the index after it.
    private static func reference(in value: ArraySlice<UInt8>, at index: Int) -> (bytes: [UInt8], end: Int)? {
        var cursor = index + 1
        guard cursor < value.endIndex else {
            return nil
        }
        if value[cursor] == UInt8(ascii: "#") {
            // HTML reads a numeric reference that lacks its semicolon.
            cursor += 1
            var radix: UInt32 = 10
            if cursor < value.endIndex, EPUBServedDocumentRewrite.lowercased(value[cursor]) == UInt8(ascii: "x") {
                radix = 16
                cursor += 1
            }
            var scalar: UInt32 = 0
            var digits = 0
            while
                cursor < value.endIndex,
                let digit = UInt32(String(UnicodeScalar(value[cursor])), radix: Int(radix)),
                scalar < 0x110000
            {
                scalar = scalar * radix + digit
                digits += 1
                cursor += 1
            }
            if cursor < value.endIndex, value[cursor] == UInt8(ascii: ";") {
                cursor += 1
            }
            guard digits > 0, scalar > 0, scalar < 0x80 else {
                return nil
            }
            return ([UInt8(scalar)], cursor)
        }

        let name = value[cursor...].prefix(longestName).prefix(while: isASCIIAlphanumeric)
        let end = cursor + name.count
        if end < value.endIndex, value[end] == UInt8(ascii: ";") {
            if let decoded = named[String(decoding: name, as: UTF8.self)] {
                return (Array(decoded.utf8), end + 1)
            }
        }
        // A few names are read without their semicolon, unless what follows makes the text read as
        // part of a query string.
        for legacyName in legacy where name.starts(with: legacyName.utf8) {
            let after = cursor + legacyName.utf8.count
            if after < value.endIndex, value[after] == UInt8(ascii: "=") || isASCIIAlphanumeric(value[after]) {
                return nil
            }
            return (Array(named[legacyName, default: ""].utf8), after)
        }
        return nil
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        EPUBServedDocumentRewrite.isASCIILetter(byte) || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
    }

    private static let longestName = 16

    /// Longest first, so that a longer name is not read as a shorter one.
    private static let legacy = ["QUOT", "quot", "AMP", "amp", "GT", "LT", "gt", "lt"]

    /// Every named reference whose decoded text starts with an ASCII character, without its
    /// semicolon.
    private static let named: [String: String] = [
        "AMP": "&",
        "DiacriticalGrave": "`",
        "GT": ">",
        "Hat": "^",
        "LT": "<",
        "NewLine": "\n",
        "QUOT": "\"",
        "Tab": "\t",
        "UnderBar": "_",
        "VerticalLine": "|",
        "amp": "&",
        "apos": "'",
        "ast": "*",
        "bne": "=\u{20E5}",
        "bsol": "\\",
        "colon": ":",
        "comma": ",",
        "commat": "@",
        "dollar": "$",
        "equals": "=",
        "excl": "!",
        "fjlig": "fj",
        "grave": "`",
        "gt": ">",
        "lbrace": "{",
        "lbrack": "[",
        "lcub": "{",
        "lowbar": "_",
        "lpar": "(",
        "lsqb": "[",
        "lt": "<",
        "midast": "*",
        "num": "#",
        "nvgt": ">\u{20D2}",
        "nvlt": "<\u{20D2}",
        "percnt": "%",
        "period": ".",
        "plus": "+",
        "quest": "?",
        "quot": "\"",
        "rbrace": "}",
        "rbrack": "]",
        "rcub": "}",
        "rpar": ")",
        "rsqb": "]",
        "semi": ";",
        "sol": "/",
        "verbar": "|",
        "vert": "|",
    ]
}

/// Reads an attribute value one decoded character at a time, the way a URL parser sees it.
private struct ValueReader {
    private let characters: [(byte: UInt8, end: Int)]
    private let start: Int
    private var position = 0

    init(_ value: ArraySlice<UInt8>) {
        characters = CharacterReference.characters(of: value)
        start = value.startIndex
    }

    /// The index of the first byte of the value not yet read.
    var index: Int {
        position == 0 ? start : characters[position - 1].end
    }

    /// Drops the leading control characters and spaces a URL parser drops.
    mutating func skipLeadingSpace() {
        while position < characters.count, characters[position].byte <= 0x20 {
            position += 1
        }
    }

    /// The position of the next character a URL parser reads: tabs and newlines are not part of a
    /// URL.
    private func skippingTabsAndNewlines(from start: Int) -> Int {
        var position = start
        while position < characters.count, [0x09, 0x0A, 0x0D].contains(characters[position].byte) {
            position += 1
        }
        return position
    }

    /// Consumes `expected` when it is the next character.
    mutating func consume(_ expected: UInt8) -> Bool {
        let next = skippingTabsAndNewlines(from: position)
        guard next < characters.count, characters[next].byte == expected else {
            return false
        }
        position = next + 1
        return true
    }

    /// Consumes a `/` or a `\`, which a special scheme reads alike.
    mutating func consumeSlash() -> Bool {
        consume(UInt8(ascii: "/")) || consume(UInt8(ascii: "\\"))
    }

    /// Consumes a URL scheme and its colon, and returns the scheme lowercased; `nil`, consuming
    /// nothing, when the value does not start with one.
    mutating func consumeScheme() -> [UInt8]? {
        var scheme: [UInt8] = []
        var cursor = skippingTabsAndNewlines(from: position)
        while cursor < characters.count {
            let byte = characters[cursor].byte
            if byte == UInt8(ascii: ":") {
                guard !scheme.isEmpty else { return nil }
                position = cursor + 1
                return scheme
            }
            let isLetter = EPUBServedDocumentRewrite.isASCIILetter(byte)
            let isSchemeCharacter = isLetter
                || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".")
            guard scheme.isEmpty ? isLetter : isSchemeCharacter else {
                return nil
            }
            scheme.append(EPUBServedDocumentRewrite.lowercased(byte))
            cursor = skippingTabsAndNewlines(from: cursor + 1)
        }
        return nil
    }
}
