//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import AVFoundation
@testable import ReadiumNavigator
import ReadiumShared
import Testing

/// `AVAudioSession` requires running audio to stop before its session is deactivated, and the
/// synthesizer's report of not playing deactivates it in the background.
@MainActor
struct AVTTSEngineCancellationTests {
    @Test(arguments: [Command.pause, .stop])
    func speechStopsBeforeTheSessionHearsNotPlaying(command: Command) async throws {
        let events = Events()
        let engine = AVTTSEngine(synthesizer: ScriptedSpeechSynthesizer(events: events), lookUpVoice: { _ in nil })
        let synthesizer = try #require(PublicationSpeechSynthesizer(
            publication: makePublication(),
            audioSession: RecordingAudioSession(events: events),
            engineFactory: { engine }
        ))
        synthesizer.start()
        for _ in 0 ..< 200 where events.log != [.playing, .speechStarted] {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(events.log == [.playing, .speechStarted])

        switch command {
        case .pause: synthesizer.pause()
        case .stop: synthesizer.stop()
        }

        #expect(events.log == [.playing, .speechStarted, .speechStopped, .notPlaying])
    }

    enum Command {
        case pause, stop
    }
}

// MARK: - Helpers

private final class Events {
    enum Event {
        case playing, notPlaying, speechStarted, speechStopped
    }

    var log: [Event] = []
}

private func makePublication() -> Publication {
    Publication(
        manifest: Manifest(
            metadata: Metadata(conformsTo: [.epub], title: "Engine cancellation", languages: ["en"]),
            readingOrder: [Link(href: "chapter.xhtml", mediaType: .xhtml)]
        ),
        container: SingleResourceContainer(
            resource: DataResource(string: "<html><body><p>One sentence.</p></body></html>"),
            at: AnyURL(string: "chapter.xhtml")!
        ),
        servicesBuilder: PublicationServicesBuilder(content: DefaultContentService.makeFactory(
            resourceContentIteratorFactories: [HTMLResourceContentIterator.Factory()]
        ))
    )
}

private final class RecordingAudioSession: AudioSessionManaging {
    private let events: Events

    init(events: Events) {
        self.events = events
    }

    func start(with _: AudioSessionUser, isPlaying _: Bool) {}

    func end(for _: AudioSessionUser) {}

    func user(_: AudioSessionUser, didChangePlaying isPlaying: Bool) {
        events.log.append(isPlaying ? .playing : .notPlaying)
    }
}

/// Speaks nothing, and reports each utterance as started and cancelled the way the system does.
private final class ScriptedSpeechSynthesizer: AVSpeechSynthesizer {
    private let events: Events
    private var current: AVSpeechUtterance?

    init(events: Events) {
        self.events = events
        super.init()
    }

    override func speak(_ utterance: AVSpeechUtterance) {
        current = utterance
        events.log.append(.speechStarted)
        delegate?.speechSynthesizer?(self, didStart: utterance)
    }

    override func stopSpeaking(at _: AVSpeechBoundary) -> Bool {
        guard let utterance = current else {
            return false
        }
        current = nil
        events.log.append(.speechStopped)
        delegate?.speechSynthesizer?(self, didCancel: utterance)
        return true
    }
}
