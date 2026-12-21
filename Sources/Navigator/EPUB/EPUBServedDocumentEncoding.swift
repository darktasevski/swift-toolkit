//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared

/// The encoding `EPUBServedDocumentRewrite` reads a document in. The server states it in the
/// response, so that the bytes the rewrite judged are the bytes WebKit decodes: a charset in the
/// response outranks every declaration inside the document, and only a byte order mark outranks
/// it.
enum EPUBServedDocumentEncoding: Equatable {
    /// A byte order mark or the UTF-16 bytes of `<?` start the document.
    case utf16(isBigEndian: Bool)
    case utf8
    /// Bytes that are not UTF-8. They are read one byte to a character.
    case singleByte

    init(_ bytes: [UInt8]) {
        if let (isBigEndian, _) = Self.utf16Start(of: bytes) {
            self = .utf16(isBigEndian: isBigEndian)
        } else if String(bytes: bytes, encoding: .utf8) != nil {
            self = .utf8
        } else {
            self = .singleByte
        }
    }

    /// The byte order and byte order mark of a document that starts as UTF-16.
    static func utf16Start(of bytes: [UInt8]) -> (isBigEndian: Bool, byteOrderMark: [UInt8])? {
        if bytes.starts(with: [0xFF, 0xFE]) {
            (false, [0xFF, 0xFE])
        } else if bytes.starts(with: [0xFE, 0xFF]) {
            (true, [0xFE, 0xFF])
        } else if bytes.starts(with: [0x3C, 0x00, 0x3F, 0x00]) {
            (false, [])
        } else if bytes.starts(with: [0x00, 0x3C, 0x00, 0x3F]) {
            (true, [])
        } else {
            nil
        }
    }

    private var charset: String {
        switch self {
        case let .utf16(isBigEndian): isBigEndian ? "utf-16be" : "utf-16le"
        case .utf8: "utf-8"
        case .singleByte: "windows-1252"
        }
    }

    /// The media type to answer with for `document`, which the rewrite judged: `mediaType`
    /// stating the charset the document was read in, in place of any the publication declared.
    static func stated(in mediaType: MediaType, for document: Data) -> MediaType {
        let charset = EPUBServedDocumentEncoding([UInt8](document)).charset
        return MediaType("\(mediaType.type)/\(mediaType.subtype);charset=\(charset)") ?? mediaType
    }
}
