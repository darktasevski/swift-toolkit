//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumShared
import XCTest

class StreamableTests: XCTestCase {
    private let resource = ChunkedResource(chunks: ["012", "345", "678"])

    func testReadFailsOnceTheBytesPassTheLimit() async {
        let result = await resource.read(range: nil, limit: { 8 })

        guard case .failure(.outOfMemory) = result else {
            return XCTFail("Expected an out of memory error, got \(result)")
        }
    }

    func testReadReturnsBytesThatFillTheLimit() async throws {
        let data = try await resource.read(range: nil, limit: { 9 }).get()

        XCTAssertEqual(String(data: data, encoding: .utf8), "012345678")
    }

    func testReadLimitIsTheAvailableMemoryUpToOneGibibyte() {
        XCTAssertEqual(readLimit(availableMemory: 5), 5)
        XCTAssertEqual(readLimit(availableMemory: 1_073_741_825), 1_073_741_824)
        XCTAssertEqual(readLimit(availableMemory: 0), 1_073_741_824, "The system sets no limit")
    }
}

private struct ChunkedResource: Resource {
    let chunks: [String]

    let sourceURL: AbsoluteURL? = nil

    func estimatedLength() async -> ReadResult<UInt64?> {
        .success(nil)
    }

    func properties() async -> ReadResult<ResourceProperties> {
        .success(ResourceProperties())
    }

    func stream(range: Range<UInt64>?, consume: @escaping (Data) -> Void) async -> ReadResult<Void> {
        for chunk in chunks {
            consume(Data(chunk.utf8))
        }
        return .success(())
    }
}
