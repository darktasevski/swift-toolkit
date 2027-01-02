//
//  Copyright 2027 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumShared
import XCTest

private let fixtures = Fixtures(path: "Archive")

class ZIPArchiveOpenerTests: XCTestCase {
    private let opener = ZIPArchiveOpener()
    private let zip = Format(specifications: .zip, mediaType: .zip, fileExtension: "zip")

    func testOpensALocalFile() async throws {
        let resource = FileResource(file: fixtures.url(for: "test.zip"))

        let opened = try await opener.open(resource: resource, format: zip).get()
        let sniffed = try await opener.sniffOpen(resource: resource).get()

        XCTAssertEqual(opened.container.entries.count, 7)
        XCTAssertEqual(sniffed.container.entries.count, 7)
    }

    func testOpensAResourceThatIsNotALocalFile() async throws {
        let resource = ResourceWithoutURL(FileResource(file: fixtures.url(for: "test.zip")))

        let opened = try await opener.open(resource: resource, format: zip).get()
        let sniffed = try await opener.sniffOpen(resource: resource).get()

        XCTAssertEqual(opened.container.entries.count, 7)
        XCTAssertEqual(sniffed.container.entries.count, 7)
    }

    /// The two entry counts of an archive's end record must agree. ZIPFoundation reads only one.
    func testALocalFileMinizipRefusesIsNotOpened() async throws {
        var archive = try Data(contentsOf: fixtures.url(for: "test.zip").url)
        let end = try XCTUnwrap(archive.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards)).lowerBound
        archive[end + 8] += 1
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).zip")
        try archive.write(to: url)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        let resource = try FileResource(file: XCTUnwrap(FileURL(url: url)))

        guard case .failure(.reading(.decoding)) = await opener.open(resource: resource, format: zip) else {
            return XCTFail("Expected a decoding error from open")
        }
        guard case .failure(.reading(.decoding)) = await opener.sniffOpen(resource: resource) else {
            return XCTFail("Expected a decoding error from sniffOpen")
        }
    }
}

private final class ResourceWithoutURL: Resource {
    private let resource: Resource

    init(_ resource: Resource) {
        self.resource = resource
    }

    let sourceURL: AbsoluteURL? = nil

    func estimatedLength() async -> ReadResult<UInt64?> {
        await resource.estimatedLength()
    }

    func properties() async -> ReadResult<ResourceProperties> {
        await resource.properties()
    }

    func stream(range: Range<UInt64>?, consume: @escaping (Data) -> Void) async -> ReadResult<Void> {
        await resource.stream(range: range, consume: consume)
    }
}
