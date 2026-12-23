//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumInternal
import ReadiumShared

/// Keeps a chapter readable in whatever encoding it is written.
///
/// Every step that edits a chapter inserts ASCII, and every encoding but UTF-16 holds ASCII as it is.
/// So a chapter keeps its bytes and its own declaration, and WebKit decodes it, by the labels and the
/// error recovery a browser has. Only UTF-16 is converted.
enum EPUBChapterEncoding {
    private static let byteOrderMark = Data([0xEF, 0xBB, 0xBF])

    /// `data` as the later steps can edit it and WebKit still reads it.
    ///
    /// UTF-16, which has that byte order mark or opens with a `<` in it, becomes UTF-8. A byte order
    /// mark outranks what a chapter declares, so a converted one carries it: its declaration names other
    /// bytes. UTF-8 that declares nothing gets one too, or WebKit reads it as Windows-1252 in HTML.
    static func prepared(_ data: Data) -> Data {
        let utf16: String.Encoding? = switch Array(data.prefix(2)) {
        case [0xFF, 0xFE], [0xFE, 0xFF]: .utf16
        case [0x3C, 0x00]: .utf16LittleEndian
        case [0x00, 0x3C]: .utf16BigEndian
        default: nil
        }
        if let utf16 {
            let text = String(data: data, encoding: utf16) ?? replacingUnpairedSurrogates(inUTF16: data)
            return byteOrderMark + Data(text.utf8)
        }
        guard
            !data.starts(with: byteOrderMark),
            String(data: data, encoding: .utf8) != nil,
            !declaresEncoding(data)
        else {
            return data
        }
        return byteOrderMark + data
    }

    /// UTF-16 `data`, which opens with a byte order mark or a `<`, with U+FFFD for each unpaired
    /// surrogate, as WebKit reads it. Foundation refuses the whole chapter for one.
    private static func replacingUnpairedSurrogates(inUTF16 data: Data) -> String {
        let bytes = [UInt8](data)
        let isBigEndian = bytes.starts(with: [0xFE, 0xFF]) || bytes.starts(with: [0x00, 0x3C])
        let units = stride(from: 0, to: bytes.count - 1, by: 2).map { index in
            let (first, second) = (UInt16(bytes[index]), UInt16(bytes[index + 1]))
            return isBigEndian ? first << 8 | second : second << 8 | first
        }
        return String(decoding: units.first == 0xFEFF ? units.dropFirst() : units[...], as: UTF16.self)
    }

    /// Whether WebKit finds an encoding named in `data`: in an XML declaration, or in a `<meta>`. It
    /// looks for the `<meta>` until the head ends, and at least in the first 1,024 bytes, past comments
    /// and the text of a script, a style or a title.
    private static func declaresEncoding(_ data: Data) -> Bool {
        guard let page = String(data: data, encoding: .isoLatin1) else {
            return false
        }
        let source = page as NSString
        let range = NSRange(location: 0, length: source.length)
        guard xmlEncodingRegex.firstMatch(in: page, range: range) == nil else {
            return true
        }
        var (isDeclared, isInHead) = (false, true)
        markupRegex.enumerateMatches(in: page, range: range) { match, _, stop in
            guard let match else {
                return
            }
            let name = match.range(withName: "name")
            if name.location != NSNotFound {
                let tag = source.substring(with: name).lowercased()
                isDeclared = tag == "meta" && charsetRegex.firstMatch(in: page, range: match.range) != nil
                isInHead = isInHead && headTags.contains(tag)
            }
            stop.pointee = ObjCBool(isDeclared || (!isInHead && match.range.upperBound >= 1024))
        }
        return isDeclared
    }

    private static let xmlEncodingRegex = NSRegularExpression(#"\A<\?xml[^>]*encoding\s*="#, options: .caseInsensitive)

    private static let charsetRegex = NSRegularExpression(#"charset\s*="#, options: .caseInsensitive)

    /// A comment, an element whose text is not markup, or a tag. One that never closes runs to the end of
    /// the page, so that the search takes one pass.
    private static let markupRegex = NSRegularExpression(
        #"<!--(?:-?>|.*?(?:--!?>|\z))|<(script|style|title)\b.*?(?:</\1\b|\z)|<(?<name>/?[a-z][^\s/>]*)[^>]*"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )

    /// The tags that do not end the head for WebKit's search.
    private static let headTags: Set<String> = [
        "html", "head", "meta", "link", "base", "object", "noscript",
        "/meta", "/link", "/base", "/object", "/noscript", "/script", "/style", "/title",
    ]

    /// `data`, edited by `transform`, which does not see a byte order mark. A chapter that is not UTF-8
    /// is read one byte to a character and written back the same way.
    static func editing(_ data: Data, _ transform: (String) async -> String) async -> Data {
        let mark = data.starts(with: byteOrderMark) ? byteOrderMark : Data()
        let content = data.dropFirst(mark.count)
        if let text = String(data: content, encoding: .utf8) {
            return await mark + Data(transform(text).utf8)
        }
        guard let bytes = String(data: content, encoding: .isoLatin1) else {
            return data
        }
        return await transform(bytes).data(using: .isoLatin1, allowLossyConversion: true).map { mark + $0 } ?? data
    }
}
