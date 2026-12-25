//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumShared
import Testing

struct PublicationContentIteratorTests {
    /// Entering a resource backward starts with its last element.
    @Test func iteratingBackwardAcrossResourcesReturnsEveryElement() async throws {
        let iterator = makeIterator(["<p>one</p><p>two</p>", "<p>three</p>", "<p>four</p><p>five</p>"])
        var forward: [String] = []
        while let element = try await iterator.next() {
            try forward.append(text(of: element))
        }
        #expect(forward == ["one", "two", "three", "four", "five"])

        var backward: [String] = []
        while let element = try await iterator.previous() {
            try backward.append(text(of: element))
        }

        #expect(backward == ["four", "three", "two", "one"])
    }

    /// Turning back at a resource boundary returns the element on its other side, both ways.
    @Test func turningBackAtAResourceBoundaryReturnsTheAdjacentElement() async throws {
        let iterator = makeIterator(["<p>one</p><p>two</p>", "<p>three</p>"])
        for _ in 0 ..< 3 {
            _ = try await iterator.next()
        }

        #expect(try await text(of: iterator.previous()) == "two")
        #expect(try await text(of: iterator.next()) == "three")
    }

    /// A resource without elements is passed over.
    @Test func iteratingBackwardPassesOverAnEmptyResource() async throws {
        let iterator = makeIterator(["<p>one</p>", "", "<p>two</p>"])
        for _ in 0 ..< 2 {
            _ = try await iterator.next()
        }

        #expect(try await text(of: iterator.previous()) == "one")
        #expect(try await iterator.previous() == nil)
    }

    /// A load that threw while entering a resource backward passes over nothing when it is retried.
    @Test func retryingAnInterruptedEntryIntoAResourceReturnsItsLastElement() async throws {
        let factory = InterruptedOnceFactory()
        let iterator = makeIterator(["<p>one</p><p>two</p>", "<p>three</p>"], factory: factory)
        for _ in 0 ..< 3 {
            _ = try await iterator.next()
        }

        factory.interruptsNextLoad = true
        await #expect(throws: CancellationError.self) {
            _ = try await iterator.previous()
        }

        #expect(try await text(of: iterator.previous()) == "two")
    }

    /// Running off the start past a resource without elements leaves the iterator on its element.
    @Test func runningOffTheStartPastAnEmptyResourceKeepsThePosition() async throws {
        let iterator = makeIterator(["", "", "<p>one</p><p>two</p>"])
        #expect(try await text(of: iterator.next()) == "one")

        #expect(try await iterator.previous() == nil)

        #expect(try await text(of: iterator.next()) == "two")
    }

    /// The same at the end.
    @Test func runningOffTheEndPastAnEmptyResourceKeepsThePosition() async throws {
        let iterator = makeIterator(["<p>one</p><p>two</p>", "", ""])
        for _ in 0 ..< 2 {
            _ = try await iterator.next()
        }

        #expect(try await iterator.next() == nil)

        #expect(try await text(of: iterator.previous()) == "one")
    }

    /// A read that throws on the next resource does not cut off the elements already reached.
    @Test func failingToEnterAResourceKeepsThePosition() async throws {
        let iterator = makeIterator(["<p>one</p><p>two</p>", nil])
        for _ in 0 ..< 2 {
            _ = try await iterator.next()
        }

        await #expect(throws: (any Error).self) {
            _ = try await iterator.next()
        }

        #expect(try await text(of: iterator.previous()) == "one")
    }

    /// A caller that did not ask to pass over an unreadable resource hears of it at each attempt.
    @Test func retryingAnUnreadableResourceThrowsAgain() async throws {
        let iterator = makeIterator(["<p>one</p>", nil, "<p>two</p>"])
        _ = try await iterator.next()

        for _ in 0 ..< 2 {
            await #expect(throws: (any Error).self) {
                _ = try await iterator.next()
            }
        }
    }

    /// An iterator opened at the end of a resource whose end has no content, such as a blank last
    /// PDF page, finds nothing ahead of it: the content is before it.
    @Test func iteratingBackwardIntoAResourceWithABlankEndReturnsItsLastElement() async throws {
        let iterator = makeIterator(["<p>one</p><p>two</p>", "<p>three</p>"], factory: BlankEndFactory())
        for _ in 0 ..< 3 {
            _ = try await iterator.next()
        }

        #expect(try await text(of: iterator.previous()) == "two")
        #expect(try await text(of: iterator.previous()) == "one")
    }
}

/// Makes iterators over the paragraphs of a resource and a blank page after them, which they stand
/// before when they are opened at the end.
private final class BlankEndFactory: ResourceContentIteratorFactory {
    func make(
        publication: Publication,
        readingOrderIndex: Int,
        resource: Resource,
        locator: Locator
    ) -> ContentIterator? {
        HTMLResourceContentIterator.Factory()
            .make(
                publication: publication,
                readingOrderIndex: readingOrderIndex,
                resource: resource,
                locator: locator.copy(locations: { $0.progression = 0 })
            )
            .map { Iterator(base: $0, startsAtEnd: locator.locations.progression == 1) }
    }

    private final class Iterator: ContentIterator {
        private let base: ContentIterator
        private var startsAtEnd: Bool

        init(base: ContentIterator, startsAtEnd: Bool) {
            self.base = base
            self.startsAtEnd = startsAtEnd
        }

        func next() async throws -> ContentElement? {
            startsAtEnd ? nil : try await base.next()
        }

        func previous() async throws -> ContentElement? {
            guard startsAtEnd else {
                return try await base.previous()
            }
            startsAtEnd = false
            var last: ContentElement?
            while let element = try await base.next() {
                last = element
            }
            return last
        }
    }
}

/// Makes HTML iterators, one load of which throws when `interruptsNextLoad` is set.
private final class InterruptedOnceFactory: ResourceContentIteratorFactory {
    var interruptsNextLoad = false

    func make(
        publication: Publication,
        readingOrderIndex: Int,
        resource: Resource,
        locator: Locator
    ) -> ContentIterator? {
        HTMLResourceContentIterator.Factory()
            .make(publication: publication, readingOrderIndex: readingOrderIndex, resource: resource, locator: locator)
            .map { Iterator(base: $0, factory: self) }
    }

    private final class Iterator: ContentIterator {
        private let base: ContentIterator
        private let factory: InterruptedOnceFactory

        init(base: ContentIterator, factory: InterruptedOnceFactory) {
            self.base = base
            self.factory = factory
        }

        func next() async throws -> ContentElement? {
            try interruptIfNeeded()
            return try await base.next()
        }

        func previous() async throws -> ContentElement? {
            // Turning back inside the resource being left finds nothing and loads nothing.
            try await base.previous()
        }

        private func interruptIfNeeded() throws {
            if factory.interruptsNextLoad {
                factory.interruptsNextLoad = false
                throw CancellationError()
            }
        }
    }
}

private func text(of element: ContentElement?) throws -> String {
    try #require((element as? TextContentElement)?.text)
}

/// A `nil` body is a resource that cannot be read.
private func makeIterator(
    _ bodies: [String?],
    factory: ResourceContentIteratorFactory = HTMLResourceContentIterator.Factory()
) -> PublicationContentIterator {
    let hrefs = bodies.indices.map { "chapter\($0).xhtml" }
    return PublicationContentIterator(
        publication: Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Iteration"),
                readingOrder: hrefs.map { Link(href: $0, mediaType: .xhtml) }
            ),
            container: CompositeContainer(zip(hrefs, bodies).map { href, body in
                let resource: Resource = if let body {
                    DataResource(string: "<html><body>\(body)</body></html>")
                } else {
                    FailureResource(error: .decoding("Unreadable"))
                }
                return SingleResourceContainer(
                    resource: resource,
                    at: AnyURL(string: href)!
                )
            })
        ),
        start: nil,
        resourceContentIteratorFactories: [factory]
    )
}
