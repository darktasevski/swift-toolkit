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
/// A pass never decides where markup is not. An XML document is read by XML's grammar, which
/// says exactly where a comment, a CDATA section and a processing instruction end, and it is
/// served without its internal subset. An HTML document has no skipped spans: every tag a parser
/// can open is judged, wherever the HTML parser would have read it as text. A tag opens at a `<`
/// and a letter, unless a tag opened earlier has had no `>` yet. An `href` is judged on every
/// element, since which elements are links depends on their namespace.
///
/// Only a document in which a pass finds nothing to rewrite is served. One that does not settle is
/// served empty, and so is a `srcdoc` nested too deep or past its budget.
///
/// Every character a pass acts on is ASCII, so a document in any ASCII-compatible encoding is read
/// as its bytes, and the rest of it passes through untouched. A UTF-16 document is converted to
/// UTF-8, and written back in its own byte order. `EPUBServedDocumentEncoding` names the encoding
/// the document was read in, which the server states in its response.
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
            return settled(utf16.utf8).map { Data(utf16.encoded($0)) } ?? document
        }
        return settled(bytes).map { Data($0) } ?? document
    }

    /// How deep `srcdoc` documents are followed. A deeper one is served empty, since its links
    /// would go unread.
    private static let maximumSrcdocDepth = 8

    /// How many passes a document may take to settle before it is served empty.
    private static let maximumPasses = 4

    /// The bytes `srcdoc` documents may still be read and written for, over every pass. A `srcdoc`
    /// past either limit is served empty, as one nested too deep is.
    private struct SrcdocBudget {
        /// Three overlapping tags can own one `srcdoc` at every depth, so without a limit a
        /// chapter's `srcdoc` documents could be read thousands of times over. Enough for each
        /// pass to read every depth of the chapter once.
        var toRead: Int
        /// Re-quoting a `srcdoc` escapes what the chapter wrote bare, once for each `srcdoc`
        /// around it, so without a limit a chapter could be served 32 times its size. Enough to
        /// write every depth of the chapter once, and a megabyte more, for a small chapter that
        /// nests deep.
        var toWrite: Int

        init(chapterSize: Int) {
            toRead = maximumPasses * maximumSrcdocDepth * chapterSize
            toWrite = maximumSrcdocDepth * chapterSize + 1024 * 1024
        }
    }

    /// `input` rewritten until a pass finds nothing to change in it: `nil` when the first pass finds
    /// nothing, empty when the last one still finds something.
    ///
    /// A pass judges tags no parser opens, and an edit to one of them can change how a real tag
    /// around it reads: a removed hint can take the real tag's closing quote with it. So a pass
    /// reads the previous one's output, and only bytes in which it finds nothing are served.
    private func settled(_ input: [UInt8]) -> [UInt8]? {
        var srcdocBudget = SrcdocBudget(chapterSize: input.count)
        guard var current = rewritten(input, depth: 0, syntax: syntax, srcdocBudget: &srcdocBudget) else {
            return nil
        }
        for _ in 1 ..< Self.maximumPasses {
            guard let next = rewritten(current, depth: 0, syntax: syntax, srcdocBudget: &srcdocBudget) else {
                return current
            }
            current = next
        }
        return []
    }

    /// Bytes of the document to serve differently.
    private struct Edit {
        let range: Range<Int>
        let bytes: [UInt8]
    }

    /// `input` rewritten, or `nil` when it needs no rewrite.
    private func rewritten(_ input: [UInt8], depth: Int, syntax: Syntax, srcdocBudget: inout SrcdocBudget) -> [UInt8]? {
        var edits: [Edit] = []
        // `input` with the slashes a wrapped URL reads its backslashes as. They change no length,
        // so they are written in place: a value can hold millions, and an edit each would cost
        // many times the document.
        var slashed = input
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
                    if let served = servedSrcdoc(input[value], depth: depth, srcdocBudget: &srcdocBudget) {
                        edits.append(Edit(range: quoted, bytes: served))
                    }
                } else if Self.isHref(input[attribute.name]), let url = outsideURL(in: input[value]) {
                    edits.append(contentsOf: wrap(url, in: value))
                    if let path = url.backslashedPath {
                        for index in path where input[index] == UInt8(ascii: "\\") {
                            slashed[index] = UInt8(ascii: "/")
                        }
                    }
                }
            }
        }

        guard !edits.isEmpty else {
            return nil
        }
        // Tags are judged where they overlap, so edits can too. The one that starts first wins:
        // it removes the bytes the other is in, or rewrites them as a document of its own.
        edits.sort { ($0.range.lowerBound, $1.range.upperBound) < ($1.range.lowerBound, $0.range.upperBound) }
        var output: [UInt8] = []
        output.reserveCapacity(input.count + 256)
        var copied = 0
        for edit in edits where edit.range.lowerBound >= copied {
            output.append(contentsOf: slashed[copied ..< edit.range.lowerBound])
            output.append(contentsOf: edit.bytes)
            copied = edit.range.upperBound
        }
        output.append(contentsOf: slashed[copied...])
        return output
    }

    /// The quoted value to serve for a `srcdoc` attribute holding `value` in a document at `depth`;
    /// `nil` to serve it as written.
    private func servedSrcdoc(_ value: ArraySlice<UInt8>, depth: Int, srcdocBudget: inout SrcdocBudget) -> [UInt8]? {
        // Already what a `srcdoc` past a limit is served as, so a later pass leaves it alone.
        guard !value.isEmpty else { return nil }
        let empty = Array("\"\"".utf8)
        guard depth < Self.maximumSrcdocDepth else { return empty }
        let decoded = CharacterReference.decoded(value)
        srcdocBudget.toRead -= decoded.count
        guard srcdocBudget.toRead >= 0 else { return empty }
        guard let document = rewritten(decoded, depth: depth + 1, syntax: .html, srcdocBudget: &srcdocBudget) else {
            return nil
        }
        // Counted before it is built, so that a value past the budget is never held.
        srcdocBudget.toWrite -= document.reduce(2) { $0 + (Self.escaped($1)?.utf8CodeUnitCount ?? 1) }
        guard srcdocBudget.toWrite >= 0 else { return empty }
        return Self.quotedAttributeValue(document)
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
                isOutside = isOutside || outsideURL(in: input[value]) != nil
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

    /// A URL attribute value that names a host other than the publication's.
    private struct OutsideURL {
        /// Lowercased.
        let scheme: [UInt8]
        /// What follows the scheme and its slashes, without trailing spaces.
        let rest: Range<Int>
        /// The part of `rest` in which the scheme reads a backslash as a slash, up to the query;
        /// `nil` for a scheme that does not. Inside the wrapper a backslash is no longer a
        /// separator, so it is served as the slash.
        let backslashedPath: Range<Int>?
    }

    /// The outside URL `value` holds; `nil` when it names no host, or the publication's.
    ///
    /// The value is read the way the page's parsers read it: character references are decoded,
    /// leading spaces and embedded tabs and newlines are dropped, and `http:`, `https:`, `ws:`,
    /// `wss:` and `ftp:` have a host however many slashes follow them.
    private func outsideURL(in value: ArraySlice<UInt8>) -> OutsideURL? {
        var reader = ValueReader(value)
        reader.skipLeadingSpace()

        var urlScheme: [UInt8]
        if reader.consumeSlash() {
            // `//host/…` takes the document's scheme. Some WebKit versions read a backslash as
            // either slash whatever that scheme is.
            guard reader.consumeSlash() else { return nil }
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
        // In any other scheme a backslash is part of the authority: `//publication\@host` names
        // `host`.
        let host = rest.prefix { !Self.isAuthorityEnd($0) && !(readsBackslashAsSlash && $0 == UInt8(ascii: "\\")) }
        guard !host.isEmpty || Self.specialSchemes.contains(urlScheme) else {
            return nil
        }
        if urlScheme == scheme, host.map(Self.lowercased) == authority {
            return nil
        }
        let pathEnd = rest.firstIndex { $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "#") } ?? rest.endIndex
        return OutsideURL(
            scheme: urlScheme,
            rest: rest.indices,
            backslashedPath: readsBackslashAsSlash ? rest.startIndex ..< pathEnd : nil
        )
    }

    /// The edits that wrap `url`, which the attribute value at `value` holds. Only its scheme and
    /// slashes are rewritten; the rest of the value is served as written, so that a tag judged
    /// inside the value keeps its own edits.
    private func wrap(_ url: OutsideURL, in value: Range<Int>) -> [Edit] {
        var edits = [Edit(
            range: value.lowerBound ..< url.rest.lowerBound,
            bytes: Self.wrapperScheme + [UInt8(ascii: ":")] + url.scheme + Array("://".utf8)
        )]
        if url.rest.upperBound < value.upperBound {
            edits.append(Edit(range: url.rest.upperBound ..< value.upperBound, bytes: []))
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
        byte == UInt8(ascii: "/") || byte == UInt8(ascii: "?") || byte == UInt8(ascii: "#")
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
            if let reference = escaped(byte) {
                reference.withUTF8Buffer { quoted.append(contentsOf: $0) }
            } else {
                quoted.append(byte)
            }
        }
        quoted.append(UInt8(ascii: "\""))
        return quoted
    }

    /// The reference a double-quoted value writes `byte` as; `nil` for a byte it holds as written.
    private static func escaped(_ byte: UInt8) -> StaticString? {
        switch byte {
        case UInt8(ascii: "&"): "&amp;"
        case UInt8(ascii: "\""): "&quot;"
        case UInt8(ascii: "<"): "&lt;"
        default: nil
        }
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
/// stops there.
private struct StartTagReader {
    private let input: [UInt8]
    private var readAttributes = Set<Int>()

    init(_ input: [UInt8]) {
        self.input = input
    }

    /// The start tag whose `<` is at `open`; `nil` when the document ends inside it.
    mutating func read(at open: Int) -> StartTag? {
        guard var index = input[(open + 1)...].firstIndex(where: EPUBServedDocumentRewrite.isNameEnd) else { return nil }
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
            index = input[(index + 1)...].firstIndex { EPUBServedDocumentRewrite.isNameEnd($0) || $0 == UInt8(ascii: "=") }
                ?? input.count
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
                let quote = input[index]
                guard let close = input[(index + 1)...].firstIndex(of: quote) else { return nil }
                tag.attributes.append(.init(name: attributeName, value: (index + 1) ..< close, quotedValue: index ..< (close + 1)))
                index = close + 1
            } else {
                let valueStart = index
                index = input[index...].firstIndex { EPUBServedDocumentRewrite.isASCIIWhitespace($0) || $0 == UInt8(ascii: ">") }
                    ?? input.count
                tag.attributes.append(.init(name: attributeName, value: valueStart ..< index, quotedValue: valueStart ..< index))
            }
        }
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
        var bytes: [UInt8] = []
        bytes.reserveCapacity(value.count)
        var index = value.startIndex
        while index < value.endIndex {
            let (decodedBytes, end) = character(in: value, at: index)
            bytes.append(contentsOf: decodedBytes)
            index = end
        }
        return bytes
    }

    /// The bytes the character written at `index` decodes to, and the index after it.
    static func character(in value: ArraySlice<UInt8>, at index: Int) -> (bytes: ArraySlice<UInt8>, end: Int) {
        if value[index] == UInt8(ascii: "&"), let (bytes, end) = reference(in: value, at: index) {
            return (bytes[...], end)
        }
        return (value[index ... index], index + 1)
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

/// Reads an attribute value one decoded character at a time, the way a URL parser sees it. It
/// decodes only as far as it reads, which is rarely past the scheme and its slashes.
private struct ValueReader {
    /// A decoded byte: the index the character holding it is written at, and which of the bytes
    /// that character decodes to it is.
    private struct Position {
        var written: Int
        var offset = 0
    }

    private let value: ArraySlice<UInt8>
    private var position: Position
    /// The index of the first byte of the value not yet read.
    private(set) var index: Int

    init(_ value: ArraySlice<UInt8>) {
        self.value = value
        position = Position(written: value.startIndex)
        index = value.startIndex
    }

    /// The decoded byte at `position`, the index after the character holding it, and the position
    /// after it; `nil` at the end of the value.
    private func byte(at position: Position) -> (byte: UInt8, end: Int, next: Position)? {
        guard position.written < value.endIndex else { return nil }
        let (bytes, end) = CharacterReference.character(in: value, at: position.written)
        let next = position.offset + 1 < bytes.count
            ? Position(written: position.written, offset: position.offset + 1)
            : Position(written: end)
        return (bytes[bytes.startIndex + position.offset], end, next)
    }

    private mutating func advance(past read: (byte: UInt8, end: Int, next: Position)) {
        position = read.next
        index = read.end
    }

    /// Drops the leading control characters and spaces a URL parser drops.
    mutating func skipLeadingSpace() {
        while let read = byte(at: position), read.byte <= 0x20 {
            advance(past: read)
        }
    }

    /// The position of the next byte a URL parser reads: tabs and newlines are not part of a URL.
    private func skippingTabsAndNewlines(from start: Position) -> Position {
        var position = start
        while let read = byte(at: position), [0x09, 0x0A, 0x0D].contains(read.byte) {
            position = read.next
        }
        return position
    }

    /// Consumes `expected` when it is the next character.
    mutating func consume(_ expected: UInt8) -> Bool {
        guard let read = byte(at: skippingTabsAndNewlines(from: position)), read.byte == expected else {
            return false
        }
        advance(past: read)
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
        while let read = byte(at: cursor) {
            let byte = read.byte
            if byte == UInt8(ascii: ":") {
                guard !scheme.isEmpty else { return nil }
                advance(past: read)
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
            cursor = skippingTabsAndNewlines(from: read.next)
        }
        return nil
    }
}
