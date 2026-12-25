//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumShared
import Testing

/// Reading a whole publication tries a resource that cannot be read once, and returns the others.
struct UnreadableResourceTests {
    /// A `nil` body is a resource that cannot be read.
    static let publications: [[String?]] = [
        [nil, "needle one", "needle two"],
        ["needle one", nil, "needle two"],
        ["needle one", nil, nil, "needle two"],
        ["needle one", "needle two", nil],
    ]

    @Test(arguments: publications)
    func elementsReturnsTheReadableResources(bodies: [String?]) async throws {
        let limit = FailureLimit()
        let content = try #require(makePublication(bodies, limit: limit).content())

        let texts = await content.elements().compactMap { ($0 as? TextContentElement)?.text }

        #expect(limit.failures == bodies.filter { $0 == nil }.count)
        #expect(texts == ["needle one", "needle two"])
    }

    @Test(arguments: publications)
    func searchFindsTheMatchesInTheReadableResources(bodies: [String?]) async throws {
        let limit = FailureLimit()
        let iterator = try await makePublication(bodies, limit: limit).search(query: "needle").get()

        var hrefs: [String] = []
        while let page = try await iterator.next().get() {
            hrefs += page.locators.map(\.href.string)
        }

        #expect(limit.failures == bodies.filter { $0 == nil }.count)
        #expect(hrefs == bodies.indices.filter { bodies[$0] != nil }.map { "chapter\($0).xhtml" })
    }

    @Test func aPublicationWithNothingReadableHasNoText() async throws {
        let limit = FailureLimit()
        let content = try #require(makePublication([nil, nil], limit: limit).content())

        #expect(await content.text() == nil)
        #expect(limit.failures == 2)
    }

    /// An iterator that cannot pass over a resource may throw the same error forever.
    @Test func anIteratorThatCannotPassOverAResourceEndsAtItsError() async {
        let iterator = FailingIterator()

        _ = await ContentSequence.Iterator(iterator: iterator).next()

        #expect(iterator.reads == 1)
    }

    @Test func aReadThatThrowsInACancelledTaskEndsTheIteration() async throws {
        let limit = FailureLimit(cancelsTask: true)
        let content = try #require(makePublication([nil, "needle"], limit: limit).content())

        #expect(await Task { await content.elements().count }.value == 0)
    }
}

/// Counts the reads that fail, and keeps an endless retry from hanging the tests: after 50 of them, a
/// failing resource iterator answers that it has no more elements.
private final class FailureLimit: ResourceContentIteratorFactory {
    private let cancelsTask: Bool
    private(set) var failures = 0

    /// - Parameter cancelsTask: Whether a failing read also cancels the task that made it.
    init(cancelsTask: Bool = false) {
        self.cancelsTask = cancelsTask
    }

    func make(
        publication: Publication,
        readingOrderIndex: Int,
        resource: Resource,
        locator: Locator
    ) -> ContentIterator? {
        HTMLResourceContentIterator.Factory()
            .make(publication: publication, readingOrderIndex: readingOrderIndex, resource: resource, locator: locator)
            .map { Iterator(base: $0, limit: self) }
    }

    private final class Iterator: ContentIterator {
        private let base: ContentIterator
        private let limit: FailureLimit

        init(base: ContentIterator, limit: FailureLimit) {
            self.base = base
            self.limit = limit
        }

        func next() async throws -> ContentElement? {
            try await limited { try await base.next() }
        }

        func previous() async throws -> ContentElement? {
            try await limited { try await base.previous() }
        }

        private func limited(_ read: () async throws -> ContentElement?) async throws -> ContentElement? {
            do {
                return try await read()
            } catch {
                guard limit.failures < 50 else { return nil }
                limit.failures += 1
                if limit.cancelsTask {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                throw error
            }
        }
    }
}

/// Throws at each read, up to 50 of them.
private final class FailingIterator: ContentIterator {
    private(set) var reads = 0

    func next() async throws -> ContentElement? {
        guard reads < 50 else { return nil }
        reads += 1
        throw ReadError.decoding("Unreadable")
    }

    func previous() async throws -> ContentElement? {
        nil
    }
}

private func makePublication(_ bodies: [String?], limit: FailureLimit) -> Publication {
    let hrefs = bodies.indices.map { "chapter\($0).xhtml" }
    return Publication(
        manifest: Manifest(
            metadata: Metadata(title: "Unreadable"),
            readingOrder: hrefs.map { Link(href: $0, mediaType: .xhtml) }
        ),
        container: CompositeContainer(zip(hrefs, bodies).map { href, body in
            let resource: Resource = if let body {
                DataResource(string: "<html><body><p>\(body)</p></body></html>")
            } else {
                FailureResource(error: .decoding("Unreadable"))
            }
            return SingleResourceContainer(resource: resource, at: AnyURL(string: href)!)
        }),
        servicesBuilder: PublicationServicesBuilder(
            content: DefaultContentService.makeFactory(resourceContentIteratorFactories: [limit]),
            search: ContentSearchService.makeFactory()
        )
    )
}
