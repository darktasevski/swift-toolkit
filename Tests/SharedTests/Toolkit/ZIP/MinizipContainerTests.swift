//
//  Copyright 2027 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumShared
import XCTest

private let fixtures = Fixtures(path: "Archive")

class MinizipContainerTests: XCTestCase {
    private func container(for filename: String) async throws -> Container {
        try await MinizipContainer.make(file: fixtures.url(for: filename)).get()
    }

    func testOpenSuccess() async throws {
        _ = try await container(for: "test.zip")
    }

    func testOpenNotFound() async {
        do {
            _ = try await container(for: "unknown.zip")
            XCTFail("Expected an error")
        } catch {}
    }

    func testOpenNotAZIP() async {
        do {
            _ = try await container(for: "not-a.zip")
            XCTFail("Expected an error")
        } catch {}
    }

    func testGetNonExistingEntry() async throws {
        let container = try await container(for: "test.zip")
        XCTAssertNil(try container[XCTUnwrap(AnyURL(path: "unknown"))])
    }

    func testEntries() async throws {
        let container = try await container(for: "test.zip")

        XCTAssertEqual(
            container.entries,
            try Set([
                XCTUnwrap(AnyURL(path: ".hidden")),
                XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file.txt")),
                XCTUnwrap(AnyURL(path: "A folder/wasteland-cover.jpg")),
                XCTUnwrap(AnyURL(path: "root.txt")),
                XCTUnwrap(AnyURL(path: "uncompressed.jpg")),
                XCTUnwrap(AnyURL(path: "uncompressed.txt")),
                XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file-compressed.txt")),
            ])
        )
    }

    func testResources() async throws {
        let container = try await container(for: "test.zip")

        try await AssertEntry(path: ".hidden", in: container, isCompressed: false, length: 0, originalLength: 0)
        try await AssertEntry(path: "A folder/Sub.folder%/file.txt", in: container, isCompressed: false, length: 20, originalLength: 20)
        try await AssertEntry(path: "A folder/wasteland-cover.jpg", in: container, isCompressed: true, length: 82374, originalLength: 103_477)
        try await AssertEntry(path: "root.txt", in: container, isCompressed: false, length: 0, originalLength: 0)
        try await AssertEntry(path: "uncompressed.jpg", in: container, isCompressed: false, length: 279_551, originalLength: 279_551)
        try await AssertEntry(path: "uncompressed.txt", in: container, isCompressed: false, length: 30, originalLength: 30)
        try await AssertEntry(path: "A folder/Sub.folder%/file-compressed.txt", in: container, isCompressed: true, length: 8659, originalLength: 29609)
    }

    func testReadCompressedEntry() async throws {
        let container = try await container(for: "test.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file-compressed.txt"))])
        let data = try await entry.read().get()
        let string = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertEqual(string.count, 29609)
        XCTAssertTrue(string.hasPrefix("I'm inside\nthe ZIP."))
    }

    func testReadUncompressedEntry() async throws {
        let container = try await container(for: "test.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file.txt"))])
        let data = try await entry.read().get()
        XCTAssertNotNil(data)
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            "I'm inside\nthe ZIP.\n"
        )
    }

    func testReadUncompressedRange() async throws {
        // FIXME: It looks like unzseek64 starts from the beginning of the file header, instead of the content. Reading a first byte solves this but then Minizip crashes randomly... Note that this only fails in the test case. I didn't see actual issues in LCPDF or videos embedded in EPUBs.
        let container = try await container(for: "test.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file.txt"))])
        let data = try await entry.read(range: 14 ..< 20).get()
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            " ZIP.\n"
        )
    }

    func testReadCompressedRange() async throws {
        let container = try await container(for: "test.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file-compressed.txt"))])
        let data = try await entry.read(range: 14 ..< 20).get()
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            " ZIP.\n"
        )
    }

    func testRandomCompressedRead() async throws {
        for _ in 0 ..< 100 {
            let container = try await container(for: "test.zip")
            let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/wasteland-cover.jpg"))])
            let length: UInt64 = 103_477
            let lower = UInt64.random(in: 0 ..< length - 100)
            let upper = UInt64.random(in: lower ..< length)
            let range = lower ..< upper
            _ = try await entry.read(range: range).get()
        }
    }

    func testRandomStoredRead() async throws {
        for _ in 0 ..< 100 {
            let container = try await container(for: "test.zip")
            let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "uncompressed.jpg"))])
            let length: UInt64 = 279_551
            let lower = UInt64.random(in: 0 ..< length - 100)
            let upper = UInt64.random(in: lower ..< length)
            let range = lower ..< upper
            _ = try await entry.read(range: range).get()
        }
    }

    /// Some archives (notably CBZ comics) carry spec-noncompliant entry names
    /// with a leading slash (e.g. `/001.jpg`). APPNOTE 4.4.17.1 mandates entry
    /// names be relative, so they must be normalized to slash-free relative
    /// URLs.
    func testEntriesWithLeadingSlashAreNormalized() async throws {
        let container = try await container(for: "leading-slash.zip")

        XCTAssertEqual(
            container.entries,
            try Set([
                XCTUnwrap(AnyURL(path: "root.txt")),
                XCTUnwrap(AnyURL(path: "folder/file.txt")),
                XCTUnwrap(AnyURL(path: "normal.txt")),
            ])
        )
    }

    func testReadEntryWithLeadingSlash() async throws {
        let container = try await container(for: "leading-slash.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "root.txt"))])
        let data = try await entry.read().get()
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            "I am at the forged root.\n"
        )
    }

    /// `damaged-deflate.zip` holds a healthy entry and two whose deflate data hits a block of the
    /// reserved type: `damaged.txt` at its first byte, `damaged-late.txt` after 40,000 good bytes,
    /// more than one read of Minizip's.
    func testReadDamagedCompressedEntryFails() async throws {
        let container = try await container(for: "damaged-deflate.zip")
        for path in ["damaged.txt", "damaged-late.txt"] {
            let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: path))])
            guard case .failure(.decoding) = await entry.read() else {
                XCTFail("Expected a decoding error reading \(path)")
                continue
            }
        }

        let healthy = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "healthy.txt"))])
        let data = try await healthy.read().get()
        XCTAssertEqual(String(data: data, encoding: .utf8), "Healthy entry.\n")
    }

    /// The good bytes past those the failed read delivered are still readable from the same resource.
    func testReadAfterAFailedReadStartsTheEntryAgain() async throws {
        let container = try await container(for: "damaged-deflate.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "damaged-late.txt"))])
        guard case .failure = await entry.read() else {
            return XCTFail("Setup: the entry is damaged")
        }

        let data = try await entry.read(range: 35000 ..< 35010).get()

        XCTAssertEqual(String(data: data, encoding: .utf8), "0123456789")
    }

    /// 2^46 bytes are more than `Data` can hold, and 2^63 does not fit `Int`.
    func testReadEntryDeclaringMoreThanItsDataCanHoldFails() async throws {
        for exponent in [46, 62, 63] {
            let entry = try await forgedEntry(length: 1 << exponent)
            await AssertDecodingError(entry.read(), "read, 2^\(exponent)")
            await AssertDecodingError(entry.read(range: 0 ..< 4), "ranged read, 2^\(exponent)")
            await AssertDecodingError(entry.estimatedLength(), "length, 2^\(exponent)")
        }
    }

    /// The compressed size is checked too: a reflowable chapter's page count is derived from it.
    func testEntryDeclaringMoreDataThanTheArchiveHoldsHasNoProperties() async throws {
        let entry = try await forgedEntry(length: 10, compressedLength: 1 << 62)
        await AssertDecodingError(entry.properties(), "properties")
        await AssertDecodingError(entry.read(), "read")
    }

    func testStoredEntryDeclaringMoreThanTheArchiveHoldsFails() async throws {
        let entry = try await forgedEntry(length: 1 << 62, compressedLength: 1 << 62, isStored: true)
        await AssertDecodingError(entry.read(), "read")
        await AssertDecodingError(entry.properties(), "properties")
    }

    func testReadEntryAtTheDeflateLimitReadsWhole() async throws {
        let content = Data(repeating: 0x20, count: 8 * 1024 * 1024)
        let deflated = try (content as NSData).compressed(using: .zlib) as Data
        XCTAssertGreaterThan(content.count / deflated.count, 1000, "Setup: close to the 1032:1 limit")

        let entry = try await entry(ofArchive: zip(
            data: deflated,
            crc32: 0x693A_1888,
            length: UInt64(content.count),
            compressedLength: UInt64(deflated.count)
        ))

        let data = try await entry.read().get()
        XCTAssertEqual(data, content)

        // A size within the limit can still be false, so no buffer may be as large as it says.
        var largestChunk = 0
        try await entry.stream { largestChunk = max(largestChunk, $0.count) }.get()
        XCTAssertEqual(largestChunk, 32 * 1024)
    }

    func testReadRangePastTheEndStopsAtTheEnd() async throws {
        let container = try await container(for: "test.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file.txt"))])
        let whole = try await entry.read().get()

        let data = try await entry.read(range: 2 ..< .max).get()

        XCTAssertEqual(data, whole.dropFirst(2))
    }

    func testEntryWithALongNameIsListed() async throws {
        let name = String(repeating: "a", count: 1500) + ".txt"
        let content = Data("0123456789".utf8)
        let entry = try await entry(
            ofArchive: zip(name: name, data: content, crc32: 0xA684_C7C6, length: 10, compressedLength: 10, isStored: true),
            named: name
        )

        let length = try await entry.estimatedLength().get()

        XCTAssertEqual(length, 10)
    }

    private func AssertDecodingError<T>(
        _ result: ReadResult<T>,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .failure(.decoding) = result else {
            return XCTFail("Expected a decoding error: \(message)", file: file, line: line)
        }
    }

    /// A single entry of "0123456789" whose headers declare the given sizes.
    private func forgedEntry(
        length: UInt64,
        compressedLength: UInt64? = nil,
        isStored: Bool = false
    ) async throws -> Resource {
        let content = Data("0123456789".utf8)
        let data = try isStored ? content : (content as NSData).compressed(using: .zlib) as Data
        return try await entry(ofArchive: zip(
            data: data,
            crc32: 0xA684_C7C6,
            length: length,
            compressedLength: compressedLength ?? UInt64(data.count),
            isStored: isStored
        ))
    }

    private func entry(ofArchive archive: Data, named name: String = "a.txt") async throws -> Resource {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).zip")
        try archive.write(to: url)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        let container = try await MinizipContainer.make(file: XCTUnwrap(FileURL(url: url))).get()
        return try XCTUnwrap(container[XCTUnwrap(AnyURL(string: name))])
    }

    /// A ZIP64 archive with one entry whose sizes are written as given.
    private func zip(
        name: String = "a.txt",
        data: Data,
        crc32: UInt32,
        length: UInt64,
        compressedLength: UInt64,
        isStored: Bool = false
    ) -> Data {
        func le<T: FixedWidthInteger>(_ value: T) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        let name = Data(name.utf8)
        let zip64 = le(UInt16(1)) + le(UInt16(16)) + le(length) + le(compressedLength)
        let common = le(UInt16(45)) + le(UInt16(0)) + le(UInt16(isStored ? 0 : 8)) + le(UInt32(0))
            + le(crc32) + le(UInt32.max) + le(UInt32.max)
            + le(UInt16(name.count)) + le(UInt16(zip64.count))

        let local = le(UInt32(0x0403_4B50)) + common + name + zip64 + data
        let central = le(UInt32(0x0201_4B50)) + le(UInt16(45)) + common
            + le(UInt16(0)) + le(UInt16(0)) + le(UInt16(0)) + le(UInt32(0)) + le(UInt32(0)) + name + zip64
        let end = le(UInt32(0x0605_4B50)) + le(UInt16(0)) + le(UInt16(0)) + le(UInt16(1)) + le(UInt16(1))
            + le(UInt32(central.count)) + le(UInt32(local.count)) + le(UInt16(0))
        return local + central + end
    }

    private func AssertEntry(
        path: String,
        in container: Container,
        isCompressed: Bool,
        length: UInt64,
        originalLength: UInt64
    ) async throws {
        let resource = try XCTUnwrap(container[AnyURL(path: path)!])

        let estimatedLength = try await resource.estimatedLength().get()
        XCTAssertEqual(estimatedLength, originalLength)

        let properties = try await resource.properties().get()
        XCTAssertEqual(
            properties.archive,
            ArchiveProperties(
                entryLength: length,
                isEntryCompressed: isCompressed
            )
        )
        XCTAssertEqual(properties.filename, RelativeURL(path: path)!.lastPathSegment)
    }
}
