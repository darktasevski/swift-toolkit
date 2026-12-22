//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared

/// Reads a chapter's bytes as text for the Readium CSS step, which writes it back as UTF-8.
enum EPUBChapterDecoding {
    /// UTF-16 is recognised by its byte order mark, or by how a document that opens with `<` starts.
    /// Bytes that are not UTF-8 are read in the encoding the chapter declares, or as Windows-1252,
    /// which a browser falls back to.
    static func text(of data: Data) -> String {
        if let encoding = utf16Encoding(of: data), let text = String(data: data, encoding: encoding) {
            return text
        }
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        let declared = declaredEncoding(in: data)
        if declared != .utf8, let text = String(data: data, encoding: declared ?? .windowsCP1252) {
            return text
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// `mediaType` for a chapter the Readium CSS step has written. The charset of a response outranks
    /// what the chapter declares, which named the bytes the step read.
    static func mediaTypeInUTF8(_ mediaType: MediaType) -> MediaType {
        MediaType("\(mediaType.type)/\(mediaType.subtype);charset=utf-8") ?? mediaType
    }

    private static func utf16Encoding(of data: Data) -> String.Encoding? {
        switch Array(data.prefix(2)) {
        case [0xFF, 0xFE], [0xFE, 0xFF]: .utf16
        case [0x3C, 0x00]: .utf16LittleEndian
        case [0x00, 0x3C]: .utf16BigEndian
        default: nil
        }
    }

    /// The encoding an XML declaration or a `<meta>` names, both within the first 1,024 bytes.
    private static func declaredEncoding(in data: Data) -> String.Encoding? {
        let start = String(decoding: data.prefix(1024), as: UTF8.self)
        guard let match = start.firstMatch(of: #/(?i)(?:encoding|charset)\s*=\s*["']?\s*([a-z0-9._:-]+)/#) else {
            return nil
        }
        return MediaType("text/html;charset=\(match.1)")?.encoding
    }
}

extension Resource {
    /// `mapAsString`, for a chapter in any encoding.
    func mapAsChapter(transform: @escaping (String) async -> String) -> Resource {
        TransformingResource(self) {
            await $0.asyncMap { data in
                await transform(EPUBChapterDecoding.text(of: data)).data(using: .utf8) ?? Data()
            }
        }
    }
}
