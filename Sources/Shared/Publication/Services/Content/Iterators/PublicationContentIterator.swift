//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation

public protocol ResourceContentIteratorFactory {
    /// Creates a `ContentIterator` instance for the `resource`, starting from
    /// the given `locator`.
    ///
    /// - Returns: nil if the resource format is not supported.
    func make(
        publication: Publication,
        readingOrderIndex: Int,
        resource: Resource,
        locator: Locator
    ) -> ContentIterator?
}

/// A composite [Content.Iterator] which iterates through a whole [publication] and delegates the
/// iteration inside a given resource to media type-specific iterators.
public class PublicationContentIterator: ContentIterator, Loggable {
    /// `ContentIterator` for a resource, associated with its index in the reading order.
    private typealias IndexedIterator = (index: Int, iterator: ContentIterator)

    fileprivate enum Direction: Int {
        case forward = 1
        case backward = -1
    }

    private let publication: Publication
    private var startLocator: Locator?
    private var _currentIterator: IndexedIterator?

    /// Index of the resource in which the last read threw.
    private var failedIndex: Int?

    /// List of `ResourceContentIteratorFactory` which will be used to create the iterator for each resource. The
    /// factories are tried in order until there's a match.
    private let resourceContentIteratorFactories: [ResourceContentIteratorFactory]

    public init(publication: Publication, start: Locator?, resourceContentIteratorFactories: [ResourceContentIteratorFactory]) {
        self.publication = publication
        startLocator = start
        self.resourceContentIteratorFactories = resourceContentIteratorFactories
    }

    public func previous() async throws -> ContentElement? {
        try await next(.backward)
    }

    public func next() async throws -> ContentElement? {
        try await next(.forward)
    }

    /// Returns the next element in the given `direction`, in the current resource or beyond it.
    ///
    /// A resource becomes the current one only once it has returned an element, so running off the
    /// publication, or a read that throws, leaves the iterator on the element it was on.
    private func next(_ direction: Direction) async throws -> ContentElement? {
        guard let current = await currentIterator() else {
            return nil
        }
        if let content = try await read(current, { try await $0.next(direction) }) {
            return content
        }

        var index = current.index
        while let entered = await nextIterator(direction, fromIndex: index) {
            // An iterator opened at the end of its resource stands before the last element, so
            // `previous()` alone would pass over it.
            var content = try await read(entered) { try await $0.next() }
            if content == nil, direction == .backward {
                content = try await read(entered) { try await $0.previous() }
            }
            if let content {
                _currentIterator = entered
                return content
            }
            index = entered.index
        }
        return nil
    }

    /// Reads from a resource's iterator, noting the resource when that throws.
    private func read(
        _ iterator: IndexedIterator,
        _ body: (ContentIterator) async throws -> ContentElement?
    ) async throws -> ContentElement? {
        failedIndex = nil
        do {
            return try await body(iterator.iterator)
        } catch {
            failedIndex = iterator.index
            throw error
        }
    }

    /// Moves onto the resource in which the last read threw, as if it had no elements, so that the
    /// next read goes on beyond it.
    ///
    /// - Returns: Whether the last read threw.
    func passOverFailedResource() -> Bool {
        guard let index = failedIndex else {
            return false
        }
        failedIndex = nil
        _currentIterator = (index: index, iterator: EmptyContentIterator())
        return true
    }

    /// Returns the `ContentIterator` for the current `Resource` in the reading order.
    private func currentIterator() async -> IndexedIterator? {
        if _currentIterator == nil {
            _currentIterator = await initialIterator()
        }
        return _currentIterator
    }

    /// Returns the first iterator starting at `startLocator` or the beginning of the publication.
    private func initialIterator() async -> IndexedIterator? {
        let index = startLocator.flatMap { publication.readingOrder.firstIndexWithHREF($0.href) } ?? 0
        let location = startLocator.orProgression(0.0)

        if let iterator = await loadIterator(at: index, location: location) {
            return iterator
        } else {
            return await nextIterator(.forward, fromIndex: index)
        }
    }

    /// Returns the next resource iterator in the given `direction`, starting from `fromIndex`.
    private func nextIterator(_ direction: Direction, fromIndex: Int) async -> IndexedIterator? {
        let index = fromIndex + direction.rawValue
        guard publication.readingOrder.indices.contains(index) else {
            return nil
        }

        let progression: Double = {
            switch direction {
            case .forward:
                return 0.0
            case .backward:
                return 1.0
            }
        }()

        if let iterator = await loadIterator(at: index, location: .progression(progression)) {
            return iterator
        } else {
            return await nextIterator(direction, fromIndex: index)
        }
    }

    /// Loads the iterator at the given `index` in the reading order.
    ///
    /// The `location` will be used to compute the starting `Locator` for the iterator.
    private func loadIterator(at index: Int, location: LocatorOrProgression) async -> IndexedIterator? {
        let link = publication.readingOrder[index]
        guard
            let resource = publication.get(link),
            let locator = await location.toLocator(to: link, in: publication)
        else {
            return nil
        }

        return resourceContentIteratorFactories
            .first { factory in
                factory.make(
                    publication: publication,
                    readingOrderIndex: index,
                    resource: resource,
                    locator: locator
                )
            }
            .map { IndexedIterator(index: index, iterator: $0) }
    }
}

extension ContentIterator {
    /// Returns the next element, passing over the resources that cannot be read, or `nil` at the end or
    /// after an error in a cancelled task.
    ///
    /// An iterator that cannot pass over a resource ends at its first error: it may throw the same one
    /// forever.
    func nextReadable(onError: (Error) -> Void) async -> ContentElement? {
        while true {
            do {
                return try await next()
            } catch {
                onError(error)
                guard
                    !Task.isCancelled,
                    let iterator = self as? PublicationContentIterator,
                    iterator.passOverFailedResource()
                else {
                    return nil
                }
            }
        }
    }
}

/// Stands for a resource that was passed over.
private final class EmptyContentIterator: ContentIterator {
    func next() async throws -> ContentElement? {
        nil
    }

    func previous() async throws -> ContentElement? {
        nil
    }
}

private extension ContentIterator {
    func next(_ direction: PublicationContentIterator.Direction) async throws -> ContentElement? {
        switch direction {
        case .forward:
            return try await next()
        case .backward:
            return try await previous()
        }
    }
}

/// Represents either a full `Locator`, or a progression percentage in a resource.
private enum LocatorOrProgression {
    case locator(Locator)
    case progression(Double)

    func toLocator(to link: Link, in publication: Publication) async -> Locator? {
        switch self {
        case let .locator(locator):
            return locator
        case let .progression(progression):
            return await publication.locate(link)?.copy(locations: { $0.progression = progression })
        }
    }
}

private extension Optional where Wrapped == Locator {
    /// Returns this locator if not null, or the given `progression` as a fallback.
    func orProgression(_ progression: Double) -> LocatorOrProgression {
        if case let .some(locator) = self {
            return .locator(locator)
        } else {
            return .progression(progression)
        }
    }
}
