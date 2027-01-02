//
//  Copyright 2027 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import Minizip

/// A ZIP ``Container`` using the Minizip library.
final class MinizipContainer: Container, Loggable {
    enum MakeError: Error {
        case notAZIP
        case reading(ReadError)
    }

    static func make(file: FileURL) async -> Result<MinizipContainer, MakeError> {
        guard await (try? file.exists()) ?? false else {
            return .failure(.reading(.access(.fileSystem(.fileNotFound(nil)))))
        }
        guard let zipFile = MinizipFile(url: file.url) else {
            return .failure(.notAZIP)
        }
        defer { try? zipFile.close() }

        do {
            let handle = try FileHandle(forReadingFrom: file.url)
            defer { try? handle.close() }
            let archiveLength = try handle.seekToEnd()

            var entries = [RelativeURL: MinizipEntryMetadata]()

            try zipFile.goToFirstEntry()
            repeat {
                switch try zipFile.entryMetadataAtCurrentOffset() {
                case let .file(path, length: length, compressedLength: compressedLength):
                    if let url = RelativeURL(zipEntryPath: path) {
                        // Key the entry under its normalized (slash-free)
                        // relative URL, but remember the original stored name
                        // so reads can locate it verbatim in the archive — some
                        // archives store leading-slash names (e.g. `/001.jpg`)
                        // that `unzLocateFile` only matches exactly.
                        entries[url] = MinizipEntryMetadata(
                            path: path,
                            length: length,
                            compressedLength: compressedLength,
                            archiveLength: archiveLength
                        )
                    }
                case .directory:
                    // Directories are ignored
                    break
                }
            } while try zipFile.goToNextEntry()

            return .success(Self(file: file, entries: entries))

        } catch {
            return .failure(.reading(.wrap(error) ?? .decoding(error)))
        }
    }

    private let file: FileURL
    private let entriesMetadata: [RelativeURL: MinizipEntryMetadata]

    var sourceURL: AbsoluteURL? {
        file
    }

    let entries: Set<AnyURL>

    private init(file: FileURL, entries: [RelativeURL: MinizipEntryMetadata]) {
        self.file = file
        entriesMetadata = entries
        self.entries = Set(entries.keys.map(\.anyURL))
    }

    subscript(url: any URLConvertible) -> (any Resource)? {
        guard
            let url = url.anyURL.relativeURL?.normalized,
            let metadata = entriesMetadata[url]
        else {
            return nil
        }
        return MinizipResource(file: file, entryPath: metadata.path, metadata: metadata)
    }
}

private struct MinizipEntryMetadata {
    /// The entry's name exactly as stored in the archive's central directory,
    /// which may differ from its normalized lookup key (e.g. a leading slash).
    /// Used to locate the entry verbatim when reading.
    let path: String

    /// The sizes the entry declares, or a failure when they pass the archive's length or deflate's
    /// limit. A size that passes can still be false, so `stream` reserves nothing by it.
    let sizes: ReadResult<Sizes>

    struct Sizes {
        let length: UInt64
        let compressedLength: UInt64?
    }

    /// Deflate encodes at most 258 bytes in two bits.
    private static let maximumDeflateRatio: UInt64 = 1032

    init(path: String, length: UInt64, compressedLength: UInt64?, archiveLength: UInt64) {
        self.path = path

        let storedLength = compressedLength ?? length
        let isPossible = storedLength <= archiveLength
            && length <= storedLength * Self.maximumDeflateRatio
        sizes = isPossible
            ? .success(Sizes(length: length, compressedLength: compressedLength))
            : .failure(.decoding("The ZIP entry declares a size its data cannot hold"))
    }
}

private actor MinizipResource: Resource, Loggable {
    private let file: FileURL
    private let entryPath: String
    private let metadata: MinizipEntryMetadata

    init(file: FileURL, entryPath: String, metadata: MinizipEntryMetadata) {
        self.file = file
        self.entryPath = entryPath
        self.metadata = metadata
    }

    nonisolated func close() {
        Task { await doClose() }
    }

    func doClose() async {
        do {
            try _zipFile?.getOrNil()?.close()
            _zipFile = .failure(.unsupportedOperation(DebugError("The Minizip resource is already closed")))
        } catch {
            log(.error, error)
        }
    }

    let sourceURL: AbsoluteURL? = nil

    func estimatedLength() async -> ReadResult<UInt64?> {
        metadata.sizes.map(\.length)
    }

    func properties() async -> ReadResult<ResourceProperties> {
        metadata.sizes.map { sizes in
            ResourceProperties {
                $0.filename = RelativeURL(path: entryPath)?.lastPathSegment
                $0.archive = ArchiveProperties(
                    entryLength: sizes.compressedLength ?? sizes.length,
                    isEntryCompressed: sizes.compressedLength != nil
                )
            }
        }
    }

    func stream(range: Range<UInt64>?, consume: @escaping (Data) -> Void) async -> ReadResult<Void> {
        let length: UInt64
        switch metadata.sizes {
        case let .success(sizes):
            length = sizes.length
        case let .failure(error):
            return .failure(error)
        }
        let range = (range ?? 0 ..< length).clamped(to: 0 ..< length)

        return await zipFile().flatMap { zipFile in
            do {
                try zipFile.openEntry(at: entryPath, offset: range.lowerBound)
                try zipFile.readFromCurrentOffset(length: range.upperBound - range.lowerBound) { bytes, count in
                    consume(Data(bytes: bytes, count: Int(count)))
                }
                return .success(())
            } catch {
                return .failure(.wrap(error) ?? .decoding(error))
            }
        }
    }

    private var _zipFile: ReadResult<MinizipFile>?
    private func zipFile() async -> ReadResult<MinizipFile> {
        if _zipFile == nil {
            if let zipFile = MinizipFile(url: file.url) {
                _zipFile = .success(zipFile)
            } else {
                _zipFile = .failure(.decoding("Failed to open the ZIP file with Minizip"))
            }
        }
        return _zipFile!
    }
}

/// Holds an opened Minizip file and provide a bridge to its C++ API.
private final class MinizipFile {
    enum MinizipError: Error {
        case status(Int32)
        case noEntryOpened
    }

    /// Holds an entry's metadata.
    enum Entry {
        case file(String, length: UInt64, compressedLength: UInt64?)
        case directory(String)
    }

    private let file: unzFile
    private var isClosed = false
    /// Information about the currently opened entry.
    private(set) var openedEntry: (path: String, offset: UInt64)?
    /// Length of the buffer used when reading an entry's data.
    private var bufferLength: Int {
        1024 * 32
    }

    init?(url: URL) {
        guard let file = unzOpen64(url.path) else {
            return nil
        }
        self.file = file
    }

    deinit {
        try? close()
    }

    func close() throws {
        guard !isClosed else {
            return
        }
        try closeEntry()
        try execute { unzClose(file) }
        isClosed = true
    }

    /// Moves offset to the first entry in the archive.
    func goToFirstEntry() throws {
        try closeEntry()
        try execute { unzGoToFirstFile(file) }
    }

    /// Moves offset to the next entry in the archive.
    ///
    /// - Returns: `false` when reaching the end of the archive.
    func goToNextEntry() throws -> Bool {
        try closeEntry()

        let status = unzGoToNextFile(file)
        switch status {
        case UNZ_END_OF_LIST_OF_FILE:
            return false
        case UNZ_OK:
            return true
        default:
            throw MinizipError.status(status)
        }
    }

    /// Moves the offset to the entry at `path`.
    func goToEntry(at path: String) throws {
        try closeEntry()
        // Locate by the exact stored name first — `unzLocateFile` matches the
        // central-directory name verbatim, so an entry stored with a leading
        // slash (e.g. `/001.jpg`) is only found by its full name. Fall back to
        // the slash-stripped name so a slash-prefixed query still resolves an
        // entry that was stored slash-free.
        do {
            try execute { unzLocateFile(file, path, nil) }
        } catch {
            try execute { unzLocateFile(file, path.removingPrefix("/"), nil) }
        }
    }

    /// Reads the metadata of the entry at the current offset in the archive.
    func entryMetadataAtCurrentOffset() throws -> Entry {
        // The longest name a ZIP can hold, and the zero that ends it.
        let filenameMaxSize = Int(UInt16.max) + 1
        var fileInfo = unz_file_info64()
        let filename = UnsafeMutablePointer<CChar>.allocate(capacity: filenameMaxSize)
        defer {
            free(filename)
        }
        memset(&fileInfo, 0, MemoryLayout<unz_file_info64>.size)
        try execute { unzGetCurrentFileInfo64(file, &fileInfo, filename, UInt(filenameMaxSize), nil, 0, nil, 0) }
        let path = String(cString: filename)

        if path.hasSuffix("/") {
            return .directory(path)
        } else {
            let isCompressed = (fileInfo.compression_method != 0)
            return .file(path,
                         length: UInt64(fileInfo.uncompressed_size),
                         compressedLength: isCompressed ? UInt64(fileInfo.compressed_size) : nil)
        }
    }

    /// Opens the entry at the given `path` and file `offset`, to read its content.
    func openEntry(at path: String, offset: UInt64 = 0) throws {
        if let entry = openedEntry, entry.path == path, entry.offset <= offset {
            if entry.offset < offset {
                try seek(by: offset - entry.offset)
            }

        } else {
            try goToEntry(at: path)
            try execute { unzOpenCurrentFile(file) }
            openedEntry = (path: path, offset: 0)
            try seek(by: offset)
        }
    }

    /// Closes the current entry if it is opened.
    func closeEntry() throws {
        guard openedEntry != nil else {
            return
        }
        openedEntry = nil
        try execute { unzCloseCurrentFile(file) }
    }

    /// Advances the current position in the archive by the given `offset`.
    func seek(by offset: UInt64) throws {
        // Deflate is stream-based, and can't be used for random access. Therefore, if the file
        // is compressed we need to read and discard the content from the start until we reach
        // the desired offset.
        try readFromCurrentOffset(length: offset) { _, _ in }

        // For non-compressed entries, we can seek directly in the content.
        // FIXME: https://github.com/readium/r2-shared-swift/issues/98
//        return execute { return unzseek64(archive, offset, SEEK_CUR) }
    }

    typealias Consumer = (_ bytes: UnsafePointer<UInt8>, _ length: UInt64) -> Void

    /// Consumes the given `length` of data at the current offset in the archive.
    func readFromCurrentOffset(length: UInt64, consumer: Consumer) throws {
        guard openedEntry != nil else {
            throw MinizipError.noEntryOpened
        }
        guard length > 0 else {
            return
        }

        var totalBytesRead: UInt64 = 0
        defer {
            openedEntry?.offset += totalBytesRead
        }

        while totalBytesRead < length {
            let bytesToRead = min(UInt64(bufferLength), length - totalBytesRead)
            var buffer = [CUnsignedChar](repeating: 0, count: Int(bytesToRead))
            let bytesRead = unzReadCurrentFile(file, &buffer, UInt32(bytesToRead))
            guard bytesRead >= 0 else {
                // The position of Minizip in the entry is unknown after a
                // failure, so the next read opens it again.
                try? closeEntry()
                throw MinizipError.status(bytesRead)
            }
            if bytesRead == 0 {
                break
            }
            totalBytesRead += UInt64(bytesRead)
            consumer(buffer, UInt64(bytesRead))
        }
    }

    /// Executes a Minizip statement and checks its status.
    private func execute(_ block: () -> Int32) throws {
        let status = block()
        guard status == UNZ_OK else {
            throw MinizipError.status(status)
        }
    }
}
