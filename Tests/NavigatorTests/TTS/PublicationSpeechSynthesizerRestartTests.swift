//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumNavigator
import ReadiumShared
import Testing
import UIKit

/// A start from a saved utterance locator resumes at that sentence, not at the start of the
/// content element (a PDF page, an EPUB paragraph) the iterator returns for it.
@MainActor
struct PublicationSpeechSynthesizerRestartTests {
    private static let sentences = ["The gate opens.", "A heron crosses the river.", "The bridge is empty."]

    /// Stops and restarts the same synthesizer, as a host does after an interruption.
    @Test
    func restartUsesTheSentenceWithinThePDFPage() async throws {
        let (publication, page) = try makePDF(pages: ["On the first page.", Self.sentences.joined(separator: " ")])
        let (synthesizer, engine) = try makeSynthesizer(publication)
        defer { synthesizer.stop() }
        let saved = try await savedSecondSentence(synthesizer, engine, from: page)
        #expect(saved.locations.page == 2)

        synthesizer.stop()
        synthesizer.start(from: saved)
        try await waitForEngine(engine, count: 3)

        #expect(engine.requests[2] == Self.sentences[1])
    }

    @Test
    func restartUsesTheSentenceWithinTheEPUBParagraph() async throws {
        let publication = makeEPUB(html: "<p>\(Self.sentences.joined(separator: " "))</p>")
        let saved = try await savedSecondSentence(of: publication, from: nil)

        #expect(try await firstRequest(of: publication, from: saved) == Self.sentences[1])
    }

    @Test
    func aSavedSentenceThePageNoLongerHasStartsAtThePage() async throws {
        let (publication, page) = try makePDF(pages: ["On the first page.", Self.sentences.joined(separator: " ")])
        let saved = try await savedSecondSentence(of: publication, from: page)
        let stale = saved.copy(text: { $0.highlight = "A crane crosses the river." })

        #expect(try await firstRequest(of: publication, from: stale) == Self.sentences[0])
    }

    private func savedSecondSentence(of publication: Publication, from start: Locator?) async throws -> Locator {
        let (synthesizer, engine) = try makeSynthesizer(publication)
        defer { synthesizer.stop() }
        return try await savedSecondSentence(synthesizer, engine, from: start)
    }

    /// Speaks the first two sentences from `start` and returns the second one's locator as a host
    /// persists it: serialized once the engine reported a word range.
    private func savedSecondSentence(
        _ synthesizer: PublicationSpeechSynthesizer,
        _ engine: RestartEngine,
        from start: Locator?
    ) async throws -> Locator {
        synthesizer.start(from: start)
        try await waitForEngine(engine, count: 1)
        try #require(engine.requests == [Self.sentences[0]])
        synthesizer.next()
        try await waitForEngine(engine, count: 2)
        engine.reportFirstRange()
        guard case let .playing(utterance, range: .some) = synthesizer.state else {
            throw NoSpeechRange()
        }
        let decoded = try Locator(jsonString: utterance.locator.jsonString())
        return try #require(decoded)
    }

    /// Starts a new synthesizer from `start`, as a host does after a relaunch.
    private func firstRequest(of publication: Publication, from start: Locator) async throws -> String? {
        let (synthesizer, engine) = try makeSynthesizer(publication)
        defer { synthesizer.stop() }

        synthesizer.start(from: start)
        try await waitForEngine(engine, count: 1)
        return engine.requests.first
    }

    private func makeSynthesizer(_ publication: Publication) throws -> (PublicationSpeechSynthesizer, RestartEngine) {
        let engine = RestartEngine()
        let synthesizer = try #require(PublicationSpeechSynthesizer(
            publication: publication,
            audioSession: RestartAudioSession(),
            engineFactory: { engine }
        ))
        return (synthesizer, engine)
    }

    private func makePDF(pages: [String]) throws -> (Publication, Locator) {
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { renderer in
            for page in pages {
                renderer.beginPage()
                (page as NSString).draw(at: CGPoint(x: 36, y: 36), withAttributes: [.font: UIFont.systemFont(ofSize: 14)])
            }
        }
        let href = try #require(AnyURL(string: "fixture.pdf"))
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(conformsTo: [.pdf], title: "PDF restart", languages: ["en"]),
                readingOrder: [Link(href: href.string, mediaType: .pdf)]
            ),
            container: SingleResourceContainer(resource: DataResource(data: data), at: href),
            servicesBuilder: PublicationServicesBuilder(
                content: DefaultContentService.makeFactory(resourceContentIteratorFactories: [PDFResourceContentIterator.Factory()]),
                setup: { $0.setPDFDocumentServiceFactory(DefaultPDFDocumentService.makeFactory(factory: DefaultPDFDocumentFactory())) }
            )
        )
        return (publication, Locator(href: href, mediaType: .pdf, locations: .init(fragments: ["page=2"])))
    }

    private func makeEPUB(html: String) -> Publication {
        Publication(
            manifest: Manifest(
                metadata: Metadata(conformsTo: [.epub], title: "EPUB restart", languages: ["en"]),
                readingOrder: [Link(href: "chapter.xhtml", mediaType: .xhtml)]
            ),
            container: SingleResourceContainer(
                resource: DataResource(string: "<html><body>\(html)</body></html>"),
                at: AnyURL(string: "chapter.xhtml")!
            ),
            servicesBuilder: PublicationServicesBuilder(content: DefaultContentService.makeFactory(
                resourceContentIteratorFactories: [HTMLResourceContentIterator.Factory()]
            ))
        )
    }

    private func waitForEngine(_ engine: RestartEngine, count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.requests.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(engine.requests.count == count)
    }
}

/// The engine reported no word range for the utterance it was speaking.
private struct NoSpeechRange: Error {}

@MainActor
private final class RestartEngine: TTSEngine {
    private(set) var requests: [String] = []
    private var reportRange: ((Range<String.Index>) -> Void)?
    var availableVoices: [TTSVoice] {
        []
    }

    func speak(
        _ utterance: TTSUtterance,
        onSpeakRange: @escaping (Range<String.Index>) -> Void
    ) async -> Result<Void, TTSError> {
        requests.append(utterance.text)
        reportRange = onSpeakRange
        let (held, _) = AsyncStream<Never>.makeStream()
        for await _ in held {}
        reportRange = nil
        return .success(())
    }

    func reportFirstRange() {
        guard let text = requests.last else { return }
        reportRange?(text.startIndex ..< text.index(after: text.startIndex))
    }
}

private final class RestartAudioSession: AudioSessionManaging {
    func start(with _: AudioSessionUser, isPlaying _: Bool) {}
    func end(for _: AudioSessionUser) {}
    func user(_: AudioSessionUser, didChangePlaying _: Bool) {}
}
