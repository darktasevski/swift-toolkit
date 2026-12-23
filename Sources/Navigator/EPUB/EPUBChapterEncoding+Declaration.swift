//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumInternal
import ReadiumShared

extension EPUBChapterEncoding {
    /// Whether WebKit reads `data`, a chapter served as `kind`, as ISO-2022-JP. Its text is ASCII bytes
    /// between escapes, so it passes for UTF-8, and a step that reads UTF-8 loses the escapes.
    static func isISO2022JP(_ data: Data, servedAs kind: EPUBServedDocumentKind) -> Bool {
        guard
            !data.starts(with: byteOrderMark),
            data.contains(0x1B),
            let encoding = declaredEncoding(in: data, servedAs: kind)
        else {
            return false
        }
        return ["iso-2022-jp", "csiso2022jp"].contains(encoding.lowercased())
    }

    /// The name of the encoding WebKit finds in `data`, a chapter served as `kind`: in an XML
    /// declaration, or, for HTML, in a `<meta>`, which outranks it.
    ///
    /// The rules for the `<meta>` are those of WebKit's `HTMLMetaCharsetParser`. It looks for one until the
    /// head ends, and at least in the first 1,024 bytes, past comments and the text of a script, a style or
    /// a title.
    static func declaredEncoding(in data: Data, servedAs kind: EPUBServedDocumentKind = .html) -> String? {
        guard let page = String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let source = page as NSString
        let range = NSRange(location: 0, length: source.length)
        var encoding = xmlEncodingRegex.firstMatch(in: page, range: range)
            .flatMap { encodingName(source.substring(with: $0.range(at: 1))) }
        guard kind == .html else {
            return encoding
        }
        var isInHead = true
        markupRegex.enumerateMatches(in: page, range: range) { match, _, stop in
            guard let match, isInHead || match.range.location < 1024 else {
                stop.pointee = true
                return
            }
            let name = match.range(withName: "name")
            guard name.location != NSNotFound else {
                return
            }
            let tag = source.substring(with: name).lowercased()
            isInHead = isInHead && headTags.contains(tag)
            if tag == "meta", let metaEncoding = declaredEncoding(inMeta: source.substring(with: match.range)) {
                encoding = metaEncoding
                stop.pointee = true
            }
        }
        return encoding
    }

    /// The encoding a `<meta>` tag names: in a `charset`, or in the `content` of an
    /// `http-equiv="Content-Type"`.
    private static func declaredEncoding(inMeta tag: String) -> String? {
        guard tag.hasSuffix(">") else {
            return nil
        }
        var isContentType = false
        var contentEncoding: String?
        for attribute in attributeRegex.matches(in: tag, range: NSRange(tag.startIndex..., in: tag)) {
            let value = firstGroup(of: attribute, from: 2, in: tag) ?? ""
            switch firstGroup(of: attribute, from: 1, in: tag)?.lowercased() {
            case "charset":
                return encodingName(value)
            case "http-equiv":
                isContentType = isContentType || value.lowercased() == "content-type"
            case "content":
                contentEncoding = contentCharsetRegex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
                    .flatMap { firstGroup(of: $0, from: 1, in: value) } ?? contentEncoding
            default:
                break
            }
        }
        return isContentType ? contentEncoding.flatMap(encodingName) : nil
    }

    /// `name` without the spaces around it, if it names an encoding.
    private static func encodingName(_ name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // The system finds a name that has other characters around it too, such as `gbk/`.
        guard name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_:.".contains($0)) }) else {
            return nil
        }
        return CFStringConvertIANACharSetNameToEncoding(name as CFString) != kCFStringEncodingInvalidId ? name : nil
    }

    private static func firstGroup(of match: NSTextCheckingResult, from index: Int, in text: String) -> String? {
        (index ..< match.numberOfRanges).lazy.compactMap { Range(match.range(at: $0), in: text) }.first.map { String(text[$0]) }
    }

    private static let xmlEncodingRegex = NSRegularExpression(#"\A<\?xml[^>]*?encoding\s*=\s*["']([^"'>]*)"#, options: .caseInsensitive)

    /// A comment, an element whose text is not markup, or a tag. One that never closes runs to the end of
    /// the page, so that the search takes one pass.
    private static let markupRegex = NSRegularExpression(
        #"<!--(?:-?>|.*?(?:--!?>|\z))"#
            + #"|<(script|style|title)\b.*?(?:</\1\b|\z)"#
            + #"|<(?<name>/?[a-z][^\s/>]*)(?:[^>=]++|=\s*+(?:"[^"]*+(?:"|\z)|'[^']*+(?:'|\z))?)*+>?"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )

    /// An attribute's name, and its value in the group for the quotes around it.
    private static let attributeRegex = NSRegularExpression(
        #"(?<=[\s/"'])([^\s/>=]++)(?:\s*+=\s*+(?:"([^"]*+)"|'([^']*+)'|([^\s>]++)))?"#
    )

    private static let contentCharsetRegex = NSRegularExpression(
        #"charset\s*+=\s*+(?:"([^"]*+)"|'([^']*+)'|([^\s"';]++))"#,
        options: .caseInsensitive
    )

    /// The tags that do not end the head for WebKit's search.
    private static let headTags: Set<String> = [
        "html", "head", "meta", "link", "base", "object", "noscript",
        "/meta", "/link", "/base", "/object", "/noscript", "/script", "/style", "/title",
    ]
}
