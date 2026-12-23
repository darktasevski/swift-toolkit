//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumInternal

extension EPUBChapterEncoding {
    /// Whether WebKit finds the encoding of the HTML page `data` in the page: in an XML declaration, or in
    /// a `<meta>`.
    ///
    /// The rules are those of WebKit's `HTMLMetaCharsetParser`. It looks for the `<meta>` until the head
    /// ends, and at least in the first 1,024 bytes, past comments and the text of a script, a style or a
    /// title.
    static func declaresEncoding(_ data: Data) -> Bool {
        guard let page = String(data: data, encoding: .isoLatin1) else {
            return false
        }
        let source = page as NSString
        let range = NSRange(location: 0, length: source.length)
        if
            let match = xmlEncodingRegex.firstMatch(in: page, range: range),
            isEncodingName(source.substring(with: match.range(at: 1)))
        {
            return true
        }
        var (isDeclared, isInHead) = (false, true)
        markupRegex.enumerateMatches(in: page, range: range) { match, _, stop in
            guard let match, isInHead || match.range.location < 1024 else {
                stop.pointee = true
                return
            }
            let name = match.range(withName: "name")
            if name.location != NSNotFound {
                let tag = source.substring(with: name).lowercased()
                isDeclared = tag == "meta" && metaDeclaresEncoding(source.substring(with: match.range))
                isInHead = isInHead && headTags.contains(tag)
            }
            stop.pointee = ObjCBool(isDeclared)
        }
        return isDeclared
    }

    /// Whether the `<meta>` tag names an encoding: in a `charset`, or in the `content` of an
    /// `http-equiv="Content-Type"`.
    private static func metaDeclaresEncoding(_ tag: String) -> Bool {
        guard tag.hasSuffix(">") else {
            return false
        }
        var isContentType = false
        var contentEncoding: String?
        for attribute in attributeRegex.matches(in: tag, range: NSRange(tag.startIndex..., in: tag)) {
            let value = firstGroup(of: attribute, from: 2, in: tag) ?? ""
            switch firstGroup(of: attribute, from: 1, in: tag)?.lowercased() {
            case "charset":
                return isEncodingName(value)
            case "http-equiv":
                isContentType = isContentType || value.lowercased() == "content-type"
            case "content":
                contentEncoding = contentCharsetRegex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
                    .flatMap { firstGroup(of: $0, from: 1, in: value) } ?? contentEncoding
            default:
                break
            }
        }
        return isContentType && contentEncoding.map(isEncodingName) == true
    }

    private static func isEncodingName(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // The system finds a name that has other characters around it too, such as `gbk/`.
        guard name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_:.".contains($0)) }) else {
            return false
        }
        return CFStringConvertIANACharSetNameToEncoding(name as CFString) != kCFStringEncodingInvalidId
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
