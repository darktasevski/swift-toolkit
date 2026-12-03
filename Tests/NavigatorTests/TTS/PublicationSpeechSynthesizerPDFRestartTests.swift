//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumNavigator
import ReadiumShared
import Testing
import UIKit

@MainActor
struct PublicationSpeechSynthesizerPDFRestartTests {
    @Test
    func restartUsesTheSentenceWithinThePDFPage() async throws {
        let first = "The gate opens."
        let second = "A heron crosses the river."
        let third = "The bridge is empty."
        let (publication, start) = try makePDF(pages: ["On the first page.", [first, second, third].joined(separator: " ")])
        let engine = PDFRestartEngine()
        let synthesizer = try #require(PublicationSpeechSynthesizer(
            publication: publication,
            audioSession: PDFRestartAudioSession(),
            engineFactory: { engine }
        ))
        defer { synthesizer.stop() }

        synthesizer.start(from: start)
        try await waitForEngine(engine, count: 1)
        #expect(engine.requests == [first])
        synthesizer.next()
        try await waitForEngine(engine, count: 2)
        #expect(engine.requests == [first, second])
        engine.reportFirstRange()
        guard case let .playing(utterance, range: .some) = synthesizer.state else {
            Issue.record("The engine did not report a speech range for the second sentence.")
            return
        }
        #expect(utterance.locator.locations.page == 2)
        let savedJSON = try utterance.locator.jsonString()
        let decoded = try Locator(jsonString: savedJSON)
        let saved = try #require(decoded)

        synthesizer.stop()
        synthesizer.start(from: saved)
        try await waitForEngine(engine, count: 3)

        #expect(engine.requests[2] == second)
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

    private func waitForEngine(_ engine: PDFRestartEngine, count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.requests.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(engine.requests.count == count)
    }
}

@MainActor
private final class PDFRestartEngine: TTSEngine {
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

private final class PDFRestartAudioSession: AudioSessionManaging {
    func start(with _: AudioSessionUser, isPlaying _: Bool) {}
    func end(for _: AudioSessionUser) {}
    func user(_: AudioSessionUser, didChangePlaying _: Bool) {}
}
