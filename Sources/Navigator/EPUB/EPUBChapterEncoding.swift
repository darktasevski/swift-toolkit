//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared

/// Keeps a chapter readable in whatever encoding it is written.
///
/// Every step that edits a chapter inserts ASCII, and every encoding but UTF-16 holds ASCII as it is.
/// So a chapter keeps its bytes and its own declaration, and WebKit decodes it, by the labels and the
/// error recovery a browser has. Only UTF-16 is converted.
enum EPUBChapterEncoding {
    private static let byteOrderMark = Data([0xEF, 0xBB, 0xBF])

    /// `data`, converted when it is UTF-16: when it has that byte order mark, or opens with a `<` in it.
    static func convertingUTF16(_ data: Data) -> Data {
        let encoding: String.Encoding? = switch Array(data.prefix(2)) {
        case [0xFF, 0xFE], [0xFE, 0xFF]: .utf16
        case [0x3C, 0x00]: .utf16LittleEndian
        case [0x00, 0x3C]: .utf16BigEndian
        default: nil
        }
        return encoding.flatMap { String(data: data, encoding: $0) }.map { Data($0.utf8) } ?? data
    }

    /// `data`, edited by `transform`. A chapter that is not UTF-8 is read one byte to a character and
    /// written back the same way.
    static func editing(_ data: Data, _ transform: (String) async -> String) async -> Data {
        if let text = String(data: data, encoding: .utf8) {
            return await Data(transform(text).utf8)
        }
        guard let bytes = String(data: data, encoding: .isoLatin1) else {
            return data
        }
        return await transform(bytes).data(using: .isoLatin1, allowLossyConversion: true) ?? data
    }

    /// `data`, with a byte order mark when it is UTF-8 and declares nothing, which WebKit would read as
    /// Windows-1252 in HTML. A converted chapter that still declares UTF-16 needs none: WebKit reads
    /// that declaration as UTF-8.
    static func markingUTF8(_ data: Data) -> Data {
        guard !data.starts(with: byteOrderMark), String(data: data, encoding: .utf8) != nil else {
            return data
        }
        let start = String(decoding: data.prefix(1024), as: UTF8.self)
        return start.contains(#/(?i)(?:encoding|charset)\s*=/#) ? data : byteOrderMark + data
    }
}
