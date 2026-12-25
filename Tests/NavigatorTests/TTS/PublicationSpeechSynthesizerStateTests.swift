//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import ReadiumShared
import XCTest

/// The synthesizer's state has one owner, the main actor, and its delegate hears each state as it
/// is set. A notification deferred to a task read `state` when that task ran, on another thread,
/// while `play()` could be writing it. A playback task that a later command superseded changes no
/// state and reaches no engine, and the next one starts only once it has returned.
@MainActor
final class PublicationSpeechSynthesizerStateTests: XCTestCase {
    func testTheDelegateHearsEachStateBeforeTheChangeReturns() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, delegate) = try makeSynthesizer(engine)

        synthesizer.start()
        try await waitUntil("the first utterance is being spoken") { engine.started >= 1 }
        let utterance = try XCTUnwrap(engine.utterances.first)
        guard case let .playing(playing, range: nil) = synthesizer.state else {
            return XCTFail("the synthesizer is not playing its first utterance: \(synthesizer.state)")
        }
        XCTAssertEqual(playing.text, utterance)

        synthesizer.pause()

        XCTAssertEqual(delegate.states, [.playing(playing, range: nil), .paused(playing)])
    }

    /// A word boundary the engine reported before the pause reached it refines nothing: the
    /// synthesizer stays paused.
    func testAWordRangeReportedAfterAPauseLeavesItPaused() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, delegate) = try makeSynthesizer(engine)
        synthesizer.start()
        try await waitUntil("the first utterance is being spoken") { engine.started >= 1 }
        let first = try XCTUnwrap(engine.utterances.first)
        let reportRange = try XCTUnwrap(engine.reportRange)
        guard case let .playing(playing, range: nil) = synthesizer.state else {
            return XCTFail("the synthesizer is not playing its first utterance: \(synthesizer.state)")
        }

        synthesizer.pause()
        reportRange(first.startIndex ..< first.index(after: first.startIndex))

        XCTAssertEqual(synthesizer.state, .paused(playing))
        XCTAssertEqual(delegate.states, [.playing(playing, range: nil), .paused(playing)])
    }

    /// Two skips in a row move two utterances on, and the one the second skip superseded never
    /// reaches the engine.
    func testASupersededSkipNeverReachesTheEngine() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, _) = try makeSynthesizer(engine)
        synthesizer.start()
        try await waitUntil("the first utterance is being spoken") { engine.started >= 1 }

        synthesizer.next()
        synthesizer.next()
        try await waitUntil("the third utterance is being spoken") { engine.started >= 2 }
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(engine.utterances, [Self.sentences[0], Self.sentences[2]])
    }

    /// Two skips across a paragraph end load the next paragraph once and move two utterances, though
    /// the second one superseded the first before its load.
    func testTwoSkipsAtAParagraphEndMoveTwoUtterances() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, _) = try makeSynthesizer(engine, html: "<p>\(Self.sentences[0])</p><p>\(Self.sentences[1]) \(Self.sentences[2])</p>")
        synthesizer.start()
        try await waitUntil("the first paragraph is being spoken") { engine.started >= 1 }

        synthesizer.next()
        synthesizer.next()
        try await waitUntil("the second paragraph is being spoken") { engine.started >= 2 }

        XCTAssertEqual(engine.utterances, [Self.sentences[0], Self.sentences[2]])
    }

    /// A new command's utterance starts only once the engine has returned the one it interrupts,
    /// so two playback tasks never run at once.
    func testANewUtteranceWaitsForTheInterruptedOneToReturn() async throws {
        let engine = StubbornTTSEngine()
        let (synthesizer, _) = try makeSynthesizer(engine)
        synthesizer.start()
        try await waitUntil("the first utterance is being spoken") { engine.started >= 1 }

        synthesizer.next()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(engine.started, 1, "the next utterance started before the interrupted one returned")

        engine.release()
        try await waitUntil("the next utterance is being spoken") { engine.started >= 2 }
        XCTAssertEqual(engine.utterances, [Self.sentences[0], Self.sentences[1]])
        engine.release()
    }

    /// The saved voice is looked up before the utterance is spoken, and speaks it.
    func testTheSavedVoiceSpeaksOnceItsLookupAnswers() async throws {
        let engine = SlowVoiceTTSEngine()
        let (synthesizer, _) = try makeSynthesizer(engine)
        synthesizer.config.voiceIdentifier = SlowVoiceTTSEngine.voice.identifier
        synthesizer.start()
        try await waitUntil("the saved voice is being looked up") { engine.isLookingUp }
        XCTAssertEqual(engine.spokenVoices, [])

        engine.answer()
        try await waitUntil("the first utterance is being spoken") { !engine.spokenVoices.isEmpty }

        XCTAssertEqual(engine.spokenVoices, [SlowVoiceTTSEngine.voice])
    }

    /// An utterance stopped while its voice is looked up never reaches the engine.
    func testAnUtteranceStoppedDuringTheVoiceLookupNeverReachesTheEngine() async throws {
        let engine = SlowVoiceTTSEngine()
        let (synthesizer, _) = try makeSynthesizer(engine)
        synthesizer.config.voiceIdentifier = SlowVoiceTTSEngine.voice.identifier
        synthesizer.start()
        try await waitUntil("the saved voice is being looked up") { engine.isLookingUp }

        synthesizer.stop()
        engine.answer()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(engine.spokenVoices, [])
        XCTAssertEqual(synthesizer.state, .stopped)
    }

    /// The voice lookup of the utterance a skip leaves holds the skip's own up. A pause meanwhile keeps
    /// the utterance skipped to, so a resume loses none.
    func testAPauseAfterASkipDuringTheVoiceLookupKeepsTheUtteranceSkippedTo() async throws {
        let engine = SlowVoiceTTSEngine()
        let (synthesizer, _) = try makeSynthesizer(engine)
        synthesizer.config.voiceIdentifier = SlowVoiceTTSEngine.voice.identifier
        synthesizer.start()
        try await waitUntil("the saved voice is being looked up") { engine.isLookingUp }

        synthesizer.next()
        synthesizer.pause()
        synthesizer.resume()
        engine.answer()
        try await waitUntil("an utterance is being spoken") { !engine.spokenTexts.isEmpty }

        XCTAssertEqual(engine.spokenTexts, [Self.sentences[1]])
    }

    /// A resume that finds nothing paused, as after a skip that already plays, interrupts nothing.
    func testAResumeAfterASkipStillSpeaksTheUtteranceSkippedTo() async throws {
        let engine = SlowVoiceTTSEngine()
        let (synthesizer, _) = try makeSynthesizer(engine)
        synthesizer.config.voiceIdentifier = SlowVoiceTTSEngine.voice.identifier
        synthesizer.start()
        try await waitUntil("the saved voice is being looked up") { engine.isLookingUp }

        synthesizer.pause()
        synthesizer.next()
        synthesizer.resume()
        engine.answer()
        try await waitUntil("an utterance is being spoken") { !engine.spokenTexts.isEmpty }

        XCTAssertEqual(engine.spokenTexts, [Self.sentences[1]])
    }

    /// A skip off the end of a paragraph waits for the voice lookup of the sentence it leaves. A
    /// pause meanwhile keeps the skip, so a resume does not speak that sentence.
    func testAPauseAfterASkipToTheNextParagraphDuringTheVoiceLookupKeepsTheSkip() async throws {
        let engine = SlowVoiceTTSEngine()
        let (synthesizer, _) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs)
        synthesizer.config.voiceIdentifier = SlowVoiceTTSEngine.voice.identifier
        synthesizer.start()
        try await waitUntil("the saved voice is being looked up") { engine.isLookingUp }

        synthesizer.next()
        synthesizer.pause()
        synthesizer.resume()
        engine.answer()
        try await waitUntil("an utterance is being spoken") { !engine.spokenTexts.isEmpty }

        XCTAssertEqual(engine.spokenTexts, [Self.sentences[1]])
    }

    /// A pause while the paragraph a skip leads to is loading keeps both the skip and the paragraph.
    func testAPauseWhileASkipLoadsTheNextParagraphKeepsTheSkip() async throws {
        let engine = StubbornTTSEngine()
        let gate = ContentGate()
        let (synthesizer, delegate) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs, gate: gate)
        synthesizer.start()
        try await waitUntil("the first paragraph is being spoken") { engine.started >= 1 }
        guard case let .playing(first, range: nil) = synthesizer.state else {
            return XCTFail("the synthesizer is not playing its first utterance: \(synthesizer.state)")
        }

        gate.close()
        synthesizer.next()
        engine.release()
        try await waitUntil("the next paragraph is loading") { gate.isHolding }
        synthesizer.pause()
        XCTAssertEqual(delegate.states.last, .paused(first))
        synthesizer.resume()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 2 }

        XCTAssertEqual(engine.utterances, [Self.sentences[0], Self.sentences[1]])
        synthesizer.stop()
        engine.release()
    }

    /// The first paragraph was spoken to its end, so the resume goes on with the next one.
    func testAPauseWhileTheNextParagraphLoadsByItselfResumesWithIt() async throws {
        let engine = StubbornTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs, gate: gate)
        synthesizer.start()
        try await waitUntil("the first paragraph is being spoken") { engine.started >= 1 }

        gate.close()
        engine.release()
        try await waitUntil("the next paragraph is loading") { gate.isHolding }
        synthesizer.pause()
        gate.open()
        synthesizer.resume()
        try await waitUntil("an utterance is being spoken") { engine.started >= 2 }

        XCTAssertEqual(engine.utterances, [Self.sentences[0], Self.sentences[1]])
        synthesizer.stop()
        engine.release()
    }

    /// A skip counts from the utterance reported last, so the advance it overtakes is not a second move.
    func testASkipWhileTheNextParagraphLoadsByItselfSpeaksThatParagraph() async throws {
        let engine = StubbornTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs, gate: gate)
        synthesizer.start()
        try await waitUntil("the first utterance is being spoken") { engine.started >= 1 }

        gate.close()
        engine.release()
        try await waitUntil("the synthesizer is looking for the next paragraph") { gate.isHolding }
        synthesizer.next()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 2 }

        XCTAssertEqual(engine.utterances, [0, 1].map { Self.sentences[$0] })
        synthesizer.stop()
        engine.release()
    }

    /// Only the first skip takes the place of the advance.
    func testTwoSkipsWhileTheNextParagraphLoadsByItselfMoveTwoUtterances() async throws {
        let engine = StubbornTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs, gate: gate)
        synthesizer.start()
        try await waitUntil("the first utterance is being spoken") { engine.started >= 1 }

        gate.close()
        engine.release()
        try await waitUntil("the synthesizer is looking for the next paragraph") { gate.isHolding }
        synthesizer.next()
        synthesizer.next()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 2 }

        XCTAssertEqual(engine.utterances, [0, 2].map { Self.sentences[$0] })
        synthesizer.stop()
        engine.release()
    }

    /// The utterance that just ended is not repeated.
    func testASkipBackWhileTheNextParagraphLoadsByItselfSpeaksTheUtteranceBeforeTheOneThatEnded() async throws {
        let engine = StubbornTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs, gate: gate)
        synthesizer.start()
        try await waitUntil("the first utterance is being spoken") { engine.started >= 1 }
        engine.release()
        try await waitUntil("the second utterance is being spoken") { engine.started >= 2 }

        gate.close()
        engine.release()
        try await waitUntil("the synthesizer is looking for the next paragraph") { gate.isHolding }
        synthesizer.previous()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 3 }

        XCTAssertEqual(engine.utterances, [0, 1, 0].map { Self.sentences[$0] })
        synthesizer.stop()
        engine.release()
    }

    /// A skip back and its take-back return to the utterance that just ended.
    func testASkipBackTakenBackWhileTheNextParagraphLoadsByItselfReturnsToTheUtteranceThatEnded() async throws {
        let engine = StubbornTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs, gate: gate)
        synthesizer.start()
        try await waitUntil("the first utterance is being spoken") { engine.started >= 1 }
        engine.release()
        try await waitUntil("the second utterance is being spoken") { engine.started >= 2 }

        gate.close()
        engine.release()
        try await waitUntil("the synthesizer is looking for the next paragraph") { gate.isHolding }
        synthesizer.previous()
        synthesizer.next()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 3 }

        XCTAssertEqual(engine.utterances, [0, 1, 1].map { Self.sentences[$0] })
        synthesizer.stop()
        engine.release()
    }

    /// The advance finds nothing at the end, so there is nothing to take back.
    func testASkipBackWhileTheAdvanceLooksPastTheEndMovesOneUtterance() async throws {
        let engine = StubbornTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(engine, html: "<p>\(Self.sentences.joined(separator: " "))</p>", gate: gate)
        synthesizer.start()
        try await waitUntil("the first utterance is being spoken") { engine.started >= 1 }
        engine.release()
        try await waitUntil("the second utterance is being spoken") { engine.started >= 2 }
        engine.release()
        try await waitUntil("the last utterance is being spoken") { engine.started >= 3 }

        gate.close()
        engine.release()
        try await waitUntil("the synthesizer is looking for the next paragraph") { gate.isHolding }
        synthesizer.previous()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 4 }

        XCTAssertEqual(engine.utterances, [0, 1, 2, 1].map { Self.sentences[$0] })
        synthesizer.stop()
        engine.release()
    }

    /// Taking the advance back into the previous resource returns to its last paragraph.
    func testASkipBackWhileTheNextResourceLoadsByItselfMovesOneUtterance() async throws {
        let engine = StubbornTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(
            engine,
            html: "<p>\(Self.sentences[0])</p><p>\(Self.sentences[1])</p>",
            nextResourceHTML: "<p>\(Self.sentences[2])</p>",
            gate: gate
        )
        synthesizer.start()
        try await waitUntil("the first utterance is being spoken") { engine.started >= 1 }
        engine.release()
        try await waitUntil("the last utterance of the resource is being spoken") { engine.started >= 2 }

        gate.close()
        engine.release()
        try await waitUntil("the synthesizer is looking for the next paragraph") { gate.isHolding }
        synthesizer.previous()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 3 }

        XCTAssertEqual(engine.utterances, [0, 1, 0].map { Self.sentences[$0] })
        synthesizer.stop()
        engine.release()
    }

    /// The load the second skip interrupts counts for the first one.
    func testASecondSkipWhileAParagraphLoadsMovesTwoUtterances() async throws {
        let engine = HeldTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(
            engine,
            html: "<p>\(Self.sentences[0])</p><p>\(Self.sentences[1]) \(Self.sentences[2])</p>",
            gate: gate
        )
        synthesizer.start()
        try await waitUntil("the first paragraph is being spoken") { engine.started >= 1 }

        gate.close()
        synthesizer.next()
        try await waitUntil("the next paragraph is loading") { gate.isHolding }
        synthesizer.next()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 2 }

        XCTAssertEqual(engine.utterances, [Self.sentences[0], Self.sentences[2]])
    }

    func testASkipTakenBackWhileTheNextParagraphLoadsReturnsToTheUtteranceItLeft() async throws {
        let engine = HeldTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(
            engine,
            html: "<p>\(Self.sentences[0]) \(Self.sentences[1])</p><p>\(Self.sentences[2])</p>",
            gate: gate
        )
        synthesizer.start()
        try await waitUntil("the first sentence is being spoken") { engine.started >= 1 }
        synthesizer.next()
        try await waitUntil("the second sentence is being spoken") { engine.started >= 2 }

        gate.close()
        synthesizer.next()
        try await waitUntil("the next paragraph is loading") { gate.isHolding }
        synthesizer.previous()
        gate.open()
        try await waitUntil("the second sentence is being spoken again") { engine.started >= 3 }
        synthesizer.pause()
        synthesizer.resume()
        try await waitUntil("the second sentence is resumed") { engine.started >= 4 }
        synthesizer.next()
        try await waitUntil("the next paragraph is being spoken") { engine.started >= 5 }

        XCTAssertEqual(engine.utterances, [0, 1, 1, 1, 2].map { Self.sentences[$0] })
    }

    /// The previous paragraph's load moves the content iterator back: playback must not go through
    /// the current paragraph a second time once it ends.
    func testASkipBackTakenBackWhileItLoadsDoesNotRepeatTheParagraph() async throws {
        let engine = HeldTTSEngine()
        let gate = ContentGate()
        let (synthesizer, delegate) = try makeSynthesizer(
            engine,
            html: "<p>\(Self.sentences[0])</p><p>\(Self.sentences[1]) \(Self.sentences[2])</p>",
            gate: gate
        )
        synthesizer.start()
        try await waitUntil("the first paragraph is being spoken") { engine.started >= 1 }
        synthesizer.next()
        try await waitUntil("the second paragraph is being spoken") { engine.started >= 2 }

        gate.close()
        synthesizer.previous()
        try await waitUntil("the previous paragraph is loading") { gate.isHolding }
        synthesizer.next()
        gate.open()
        try await waitUntil("the second paragraph is being spoken again") { engine.started >= 3 }
        synthesizer.next()
        try await waitUntil("its last sentence is being spoken") { engine.started >= 4 }
        synthesizer.next()
        try await waitUntil("the publication has ended") { delegate.states.last == .stopped }

        XCTAssertEqual(engine.utterances, [0, 1, 1, 2].map { Self.sentences[$0] })
    }

    /// A skip that supersedes a start keeps the place the start asked for.
    func testASkipWhileAStartLoadsCountsFromItsLocator() async throws {
        let engine = HeldTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(engine, gate: gate)
        synthesizer.start()
        try await waitUntil("the first sentence is being spoken") { engine.started >= 1 }
        synthesizer.next()
        guard case let .playing(second, range: nil) = synthesizer.state else {
            return XCTFail("the synthesizer is not playing its second utterance: \(synthesizer.state)")
        }
        try await waitUntil("the second sentence is being spoken") { engine.started >= 2 }
        synthesizer.stop()

        gate.close()
        synthesizer.start(from: second.locator)
        try await waitUntil("the paragraph is loading") { gate.isHolding }
        synthesizer.next()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 3 }

        XCTAssertEqual(engine.utterances, [0, 1, 2].map { Self.sentences[$0] })
    }

    /// Coming back to the paragraph a start began inside reads it from its first sentence.
    func testAStartLocatorAppliesOnlyToTheFirstParagraphLoaded() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, _) = try makeSynthesizer(
            engine,
            html: "<p>\(Self.sentences[0])</p><p>\(Self.sentences[1]) \(Self.sentences[2])</p>"
        )
        synthesizer.start()
        try await waitUntil("the first paragraph is being spoken") { engine.started >= 1 }
        synthesizer.next()
        try await waitUntil("the second paragraph is being spoken") { engine.started >= 2 }
        synthesizer.next()
        try await waitUntil("its last sentence is being spoken") { engine.started >= 3 }
        guard case let .playing(last, range: nil) = synthesizer.state else {
            return XCTFail("the synthesizer is not playing its last utterance: \(synthesizer.state)")
        }

        synthesizer.start(from: last.locator)
        try await waitUntil("the start locator's sentence is being spoken") { engine.started >= 4 }
        synthesizer.previous()
        try await waitUntil("the sentence before it is being spoken") { engine.started >= 5 }
        synthesizer.previous()
        try await waitUntil("the first paragraph is being spoken again") { engine.started >= 6 }
        synthesizer.next()
        try await waitUntil("the second paragraph is being spoken again") { engine.started >= 7 }

        XCTAssertEqual(engine.utterances, [0, 1, 2, 2, 1, 0, 1].map { Self.sentences[$0] })
    }

    /// The move past the end is over once it has stopped playback, so a skip back starts from the
    /// last utterance.
    func testASkipBackAfterTheEndSpeaksThePreviousUtterance() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, delegate) = try makeSynthesizer(engine, html: "<p>\(Self.sentences[0]) \(Self.sentences[1])</p>")
        synthesizer.start()
        try await waitUntil("the first sentence is being spoken") { engine.started >= 1 }
        synthesizer.next()
        try await waitUntil("the last sentence is being spoken") { engine.started >= 2 }
        synthesizer.next()
        try await waitUntil("the publication has ended") { delegate.states.last == .stopped }

        synthesizer.previous()
        try await waitUntil("an utterance is being spoken") { engine.started >= 3 }

        XCTAssertEqual(engine.utterances, [0, 1, 0].map { Self.sentences[$0] })
    }

    /// A skip off the end finds nothing, and the one after it still counts.
    func testASkipBackRightAfterASkipOffTheEndSpeaksThePreviousUtterance() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, delegate) = try makeSynthesizer(engine, html: "<p>\(Self.sentences[0]) \(Self.sentences[1])</p>")
        synthesizer.start()
        try await waitUntil("the first sentence is being spoken") { engine.started >= 1 }
        synthesizer.next()
        try await waitUntil("the last sentence is being spoken") { engine.started >= 2 }

        synthesizer.next()
        synthesizer.previous()
        try await waitUntil("an utterance is being spoken") { engine.started >= 3 }

        XCTAssertEqual(engine.utterances, [0, 1, 0].map { Self.sentences[$0] })
        XCTAssertFalse(delegate.states.contains(.stopped))
    }

    /// The same at the beginning of the publication.
    func testASkipRightAfterASkipBackOffTheBeginningSpeaksTheNextUtterance() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, delegate) = try makeSynthesizer(engine)
        synthesizer.start()
        try await waitUntil("the first sentence is being spoken") { engine.started >= 1 }

        synthesizer.previous()
        synthesizer.next()
        try await waitUntil("an utterance is being spoken") { engine.started >= 2 }

        XCTAssertEqual(engine.utterances, [Self.sentences[0], Self.sentences[1]])
        XCTAssertFalse(delegate.states.contains(.stopped))
    }

    /// The interrupted load ends after the restart and must not reach the new playback.
    func testARestartWhileASkipLoadsAParagraphStartsOver() async throws {
        let engine = HeldTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs, gate: gate)
        synthesizer.start()
        try await waitUntil("the first paragraph is being spoken") { engine.started >= 1 }

        gate.close()
        synthesizer.next()
        try await waitUntil("the next paragraph is loading") { gate.isHolding }
        synthesizer.start()
        gate.open()
        try await waitUntil("the first paragraph is being spoken again") { engine.started >= 2 }
        synthesizer.pause()
        synthesizer.resume()
        try await waitUntil("the first paragraph is resumed") { engine.started >= 3 }

        XCTAssertEqual(engine.utterances, [0, 0, 0].map { Self.sentences[$0] })
    }

    /// A paragraph kept for a paused skip belongs to the playback the restart ends.
    func testARestartAfterAPausedSkipLoadedItsParagraphStartsOver() async throws {
        let engine = HeldTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs, gate: gate)
        synthesizer.start()
        try await waitUntil("the first paragraph is being spoken") { engine.started >= 1 }

        gate.close()
        synthesizer.next()
        try await waitUntil("the next paragraph is loading") { gate.isHolding }
        synthesizer.pause()
        gate.open()
        try await Task.sleep(nanoseconds: 100_000_000)
        synthesizer.start()
        try await waitUntil("an utterance is being spoken") { engine.started >= 2 }

        XCTAssertEqual(engine.utterances, [Self.sentences[0], Self.sentences[0]])
    }

    /// A skip back that a restart interrupted is not resumed: from the new start it would lead
    /// before the publication, and stop.
    func testAResumeAfterARestartDoesNotFinishTheSkipBeforeIt() async throws {
        let engine = HeldTTSEngine()
        let gate = ContentGate()
        let (synthesizer, delegate) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs, gate: gate)
        synthesizer.start()
        try await waitUntil("the first paragraph is being spoken") { engine.started >= 1 }
        synthesizer.next()
        try await waitUntil("the second paragraph is being spoken") { engine.started >= 2 }

        gate.close()
        synthesizer.previous()
        try await waitUntil("the previous paragraph is loading") { gate.isHolding }
        synthesizer.start()
        synthesizer.pause()
        synthesizer.resume()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 3 }

        XCTAssertFalse(delegate.states.contains(.stopped))
        XCTAssertEqual(engine.utterances, [0, 1, 0].map { Self.sentences[$0] })
    }

    /// A cover image before the first paragraph has nothing to speak.
    func testASkipBackOverALeadingImageLeavesTheTextAfterIt() async throws {
        try await assertSkipsBackOffTheBeginningChangeNothing(
            resources: ["\(Self.image)<p>\(Self.sentences[0]) \(Self.sentences[1])</p><p>\(Self.sentences[2])</p>"]
        )
    }

    func testASkipBackOverACoverPageLeavesTheTextAfterIt() async throws {
        try await assertSkipsBackOffTheBeginningChangeNothing(
            resources: [Self.image, "<p>\(Self.sentences[0]) \(Self.sentences[1])</p><p>\(Self.sentences[2])</p>"]
        )
    }

    func testASkipBackOverAnEmptyResourceLeavesTheTextAfterIt() async throws {
        try await assertSkipsBackOffTheBeginningChangeNothing(
            resources: ["", "<p>\(Self.sentences[0]) \(Self.sentences[1])</p><p>\(Self.sentences[2])</p>"]
        )
    }

    /// A skip off the beginning leaves the images between paragraphs to be passed over, both ways.
    func testASkipBackOverALeadingImageStillPassesOverTheImagesBetweenParagraphs() async throws {
        try await assertSkipsBackOffTheBeginningChangeNothing(
            resources: [Self.sentences.map { "\(Self.image)\(Self.image)<p>\($0)</p>" }.joined()]
        )
    }

    func testASkipOverATrailingImageLeavesTheTextBeforeIt() async throws {
        try await assertSkipsOffTheEndChangeNothing(
            resources: ["<p>\(Self.sentences[0])</p><p>\(Self.sentences[1]) \(Self.sentences[2])</p>\(Self.image)"]
        )
    }

    func testASkipOverATrailingImageLeavesAOneSentenceParagraphBeforeIt() async throws {
        try await assertSkipsOffTheEndChangeNothing(resources: [Self.oneSentenceParagraphs + Self.image])
    }

    func testASkipOverABackCoverPageLeavesTheTextBeforeIt() async throws {
        try await assertSkipsOffTheEndChangeNothing(
            resources: ["<p>\(Self.sentences[0])</p><p>\(Self.sentences[1]) \(Self.sentences[2])</p>", Self.image]
        )
    }

    func testASkipOverABackCoverPageLeavesAOneSentenceParagraphBeforeIt() async throws {
        try await assertSkipsOffTheEndChangeNothing(resources: [Self.oneSentenceParagraphs, Self.image])
    }

    func testASkipOverATrailingEmptyResourceLeavesTheTextBeforeIt() async throws {
        try await assertSkipsOffTheEndChangeNothing(
            resources: ["<p>\(Self.sentences[0])</p><p>\(Self.sentences[1]) \(Self.sentences[2])</p>", ""]
        )
    }

    func testASkipOverATrailingEmptyResourceLeavesAOneSentenceParagraphBeforeIt() async throws {
        try await assertSkipsOffTheEndChangeNothing(resources: [Self.oneSentenceParagraphs, ""])
    }

    /// A skip off one end passes over the only paragraph on its way from the other end.
    func testSkipsOffBothEndsLeaveTheOnlyParagraph() async throws {
        try await assertSkips(
            [(.next, nil), (.previous, 0), (.previous, nil), (.next, 1), (.next, nil), (.previous, 0)],
            from: 1,
            resources: ["\(Self.image)<p>\(Self.sentences[0]) \(Self.sentences[1])</p>\(Self.image)"]
        )
    }

    func testSkipsOffBothEndsOfTheOnlySentenceSpeakNothing() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, delegate) = try makeSynthesizer(
            engine,
            resources: ["\(Self.image)<p>\(Self.sentences[0])</p>\(Self.image)"]
        )
        synthesizer.start()
        try await waitUntil("the only sentence is being spoken") { engine.started >= 1 }

        synthesizer.next()
        synthesizer.previous()
        try await waitUntil("the skips have ended") { delegate.states.last == .stopped || engine.started > 1 }

        XCTAssertEqual(engine.utterances, [Self.sentences[0]])
    }

    /// The second of two skips off the same end finds nothing either.
    func testTwoSkipsOffTheSameEndLeaveTheTextNextToIt() async throws {
        try await assertSkips(
            [
                (.next, nil), (.next, nil), (.previous, 1), (.previous, 0),
                (.previous, nil), (.previous, nil), (.next, 1), (.next, 2),
            ],
            from: 2,
            resources: [Self.image + Self.oneSentenceParagraphs + Self.image]
        )
    }

    /// Reading on to the end by itself passes over the trailing image too.
    func testASkipBackAfterTheAdvanceRanOverATrailingImageSpeaksThePreviousUtterance() async throws {
        let engine = StubbornTTSEngine()
        let (synthesizer, delegate) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs + Self.image)
        synthesizer.start()
        for index in Self.sentences.indices {
            try await waitUntil("sentence \(index) is being spoken") { engine.started > index }
            engine.release()
        }
        try await waitUntil("the publication has ended") { delegate.states.last == .stopped }

        synthesizer.previous()
        try await waitUntil("an utterance is being spoken") { engine.started >= 4 }

        XCTAssertEqual(engine.utterances, [0, 1, 2, 1].map { Self.sentences[$0] })
        synthesizer.stop()
        engine.release()
    }

    /// The advance finds only the image, so there is nothing to take back.
    func testASkipBackWhileTheAdvanceLoadsATrailingImageMovesOneUtterance() async throws {
        let engine = StubbornTTSEngine()
        let gate = ContentGate()
        let (synthesizer, _) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs + Self.image, gate: gate)
        synthesizer.start()
        for index in 0 ..< 2 {
            try await waitUntil("sentence \(index) is being spoken") { engine.started > index }
            engine.release()
        }
        try await waitUntil("the last sentence is being spoken") { engine.started >= 3 }

        gate.close()
        engine.release()
        try await waitUntil("the image is loading") { gate.isHolding }
        synthesizer.previous()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 4 }

        XCTAssertEqual(engine.utterances, [0, 1, 2, 1].map { Self.sentences[$0] })
        synthesizer.stop()
        engine.release()
    }

    /// The second skip interrupts the first one as it comes back over the last paragraph.
    func testASecondSkipBackDuringTheReturnFromATrailingImageMovesTwoUtterances() async throws {
        let engine = HeldTTSEngine()
        let gate = ContentGate()
        let (synthesizer, delegate) = try makeSynthesizer(engine, html: Self.oneSentenceParagraphs + Self.image, gate: gate)
        synthesizer.start()
        try await waitUntil("the first sentence is being spoken") { engine.started >= 1 }
        for started in 2 ... 3 {
            synthesizer.next()
            try await waitUntil("the next sentence is being spoken") { engine.started >= started }
        }
        synthesizer.next()
        try await waitUntil("the skip has found nothing") { delegate.states.last == .stopped }

        gate.close()
        synthesizer.previous()
        try await waitUntil("the last paragraph is loading again") { gate.isHolding }
        synthesizer.previous()
        gate.open()
        try await waitUntil("an utterance is being spoken") { engine.started >= 4 }

        XCTAssertEqual(engine.utterances, [0, 1, 2, 0].map { Self.sentences[$0] })
    }

    /// The skip off the beginning is made in two parts, on either side of the pause.
    func testAPauseWhileASkipBackPassesOverALeadingImageLeavesTheTextAfterIt() async throws {
        let engine = HeldTTSEngine()
        let gate = ContentGate()
        let (synthesizer, delegate) = try makeSynthesizer(
            engine,
            resources: ["\(Self.image)<p>\(Self.sentences[0]) \(Self.sentences[1])</p><p>\(Self.sentences[2])</p>"],
            gate: gate
        )
        synthesizer.start()
        try await waitUntil("the first sentence is being spoken") { engine.started >= 1 }

        gate.close()
        synthesizer.previous()
        try await waitUntil("the image is loading") { gate.isHolding }
        synthesizer.pause()
        gate.open()
        synthesizer.resume()
        try await waitUntil("the skip has found nothing") { delegate.states.last == .stopped }
        synthesizer.next()
        try await waitUntil("the second sentence is being spoken") { engine.started >= 2 }
        synthesizer.next()
        try await waitUntil("the next paragraph is being spoken") { engine.started >= 3 }

        XCTAssertEqual(engine.utterances, Self.sentences)
    }

    /// A start on an image with no text after it loads no paragraph, so the one before it is still to
    /// be spoken.
    func testASkipBackAfterAStartThatFoundNothingSpeaksTheLastUtterance() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, delegate) = try makeSynthesizer(engine, resources: [Self.oneSentenceParagraphs, Self.image])
        synthesizer.start(from: Locator(href: AnyURL(string: "chapter1.xhtml")!, mediaType: .xhtml))
        try await waitUntil("the start has found nothing") { delegate.states.last == .stopped }

        synthesizer.previous()
        try await waitUntil("the last paragraph is being spoken") { engine.started >= 1 }
        synthesizer.previous()
        try await waitUntil("the paragraph before it is being spoken") { engine.started >= 2 }

        XCTAssertEqual(engine.utterances, [2, 1].map { Self.sentences[$0] })
    }

    /// A restart reads the paragraph that the skip before it left.
    func testARestartAfterASkipBackOverALeadingImageSpeaksTheFirstParagraph() async throws {
        let engine = HeldTTSEngine()
        let (synthesizer, delegate) = try makeSynthesizer(engine, html: Self.image + Self.oneSentenceParagraphs)
        synthesizer.start()
        try await waitUntil("the first paragraph is being spoken") { engine.started >= 1 }
        synthesizer.previous()
        try await waitUntil("the skip has found nothing") { delegate.states.last == .stopped }

        synthesizer.start()
        try await waitUntil("an utterance is being spoken") { engine.started >= 2 }

        XCTAssertEqual(engine.utterances, [Self.sentences[0], Self.sentences[0]])
    }

    private enum Skip {
        case previous, next
    }

    private func assertSkipsBackOffTheBeginningChangeNothing(
        resources: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await assertSkips(
            [(.previous, nil), (.next, 1), (.next, 2), (.previous, 1), (.previous, 0)],
            from: 0,
            resources: resources,
            file: file,
            line: line
        )
    }

    private func assertSkipsOffTheEndChangeNothing(
        resources: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await assertSkips(
            [(.next, nil), (.previous, 1), (.previous, 0), (.next, 1), (.next, 2)],
            from: 2,
            resources: resources,
            file: file,
            line: line
        )
    }

    /// Checks the sentence each skip speaks from the one at `start`, `nil` for a skip that finds
    /// nothing. Runs twice: once each such skip has stopped playback, and with the next skip right
    /// behind it.
    private func assertSkips(
        _ skips: [(Skip, speaks: Int?)],
        from start: Int,
        resources: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for waitsForTheStop in [true, false] {
            let engine = HeldTTSEngine()
            let (synthesizer, delegate) = try makeSynthesizer(engine, resources: resources)
            synthesizer.start()
            try await waitUntil("the first sentence is being spoken") { engine.started >= 1 }
            for _ in 0 ..< start {
                let started = engine.started
                synthesizer.next()
                try await waitUntil("the next sentence is being spoken") { engine.started > started }
            }

            var expected = Array(0 ... start)
            for (skip, sentence) in skips {
                let started = engine.started
                let stops = delegate.stops
                switch skip {
                case .previous: synthesizer.previous()
                case .next: synthesizer.next()
                }
                if let sentence {
                    expected.append(sentence)
                    try await waitUntil("the skip leads to a sentence") { engine.started > started }
                } else if waitsForTheStop {
                    try await waitUntil("the skip has found nothing") { delegate.stops > stops }
                }
            }

            XCTAssertEqual(
                engine.utterances,
                expected.map { Self.sentences[$0] },
                waitsForTheStop ? "after the stop" : "right after the skip that finds nothing",
                file: file,
                line: line
            )
        }
    }

    private func makeSynthesizer(
        _ engine: TTSEngine,
        html: String = "<p>\(PublicationSpeechSynthesizerStateTests.sentences.joined(separator: " "))</p>",
        nextResourceHTML: String? = nil,
        gate: ContentGate? = nil
    ) throws -> (PublicationSpeechSynthesizer, RecordingSynthesizerDelegate) {
        try makeSynthesizer(engine, resources: [html, nextResourceHTML].compactMap(\.self), gate: gate)
    }

    private func makeSynthesizer(
        _ engine: TTSEngine,
        resources: [String],
        gate: ContentGate? = nil
    ) throws -> (PublicationSpeechSynthesizer, RecordingSynthesizerDelegate) {
        let synthesizer = try XCTUnwrap(PublicationSpeechSynthesizer(
            publication: Self.publication(resources: resources, gate: gate),
            audioSession: SilentAudioSessionManager(),
            engineFactory: { engine }
        ))
        let delegate = RecordingSynthesizerDelegate()
        synthesizer.delegate = delegate
        return (synthesizer, delegate)
    }

    private func waitUntil(_ description: String, _ condition: () -> Bool) async throws {
        var polls = 0
        while !condition(), polls < 500 {
            try await Task.sleep(nanoseconds: 10_000_000)
            polls += 1
        }
        XCTAssertTrue(condition(), description)
    }

    private static let sentences = [
        "The first sentence is read aloud.",
        "The second follows it.",
        "The third ends the paragraph.",
    ]

    private static let oneSentenceParagraphs = sentences.map { "<p>\($0)</p>" }.joined()

    /// An element without text.
    private static let image = "<img src=\"cover.png\"/>"

    private static func publication(resources: [String], gate: ContentGate?) -> Publication {
        let hrefs = resources.indices.map { "chapter\($0).xhtml" }
        return Publication(
            manifest: Manifest(
                metadata: Metadata(conformsTo: [.epub], title: "Synthesizer state", languages: ["en"]),
                readingOrder: hrefs.map { Link(href: $0, mediaType: .xhtml) }
            ),
            container: CompositeContainer(zip(hrefs, resources).map { href, html in
                SingleResourceContainer(
                    resource: DataResource(string: "<html><body>\(html)</body></html>"),
                    at: AnyURL(string: href)!
                )
            }),
            servicesBuilder: PublicationServicesBuilder(content: DefaultContentService.makeFactory(
                resourceContentIteratorFactories: [GatedHTMLContentIterator.Factory(gate: gate)]
            ))
        )
    }
}

/// Holds up each content element an iterator has moved to while it is closed: a resource that takes
/// time to read.
@MainActor
private final class ContentGate {
    private var isClosed = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var isHolding: Bool {
        !waiting.isEmpty
    }

    func close() {
        isClosed = true
    }

    func open() {
        isClosed = false
        let held = waiting
        waiting = []
        held.forEach { $0.resume() }
    }

    func pass() async {
        guard isClosed else {
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }
}

private final class GatedHTMLContentIterator: ContentIterator {
    final class Factory: ResourceContentIteratorFactory {
        private let base = HTMLResourceContentIterator.Factory()
        private let gate: ContentGate?

        init(gate: ContentGate?) {
            self.gate = gate
        }

        func make(
            publication: Publication,
            readingOrderIndex: Int,
            resource: Resource,
            locator: Locator
        ) -> ContentIterator? {
            base.make(publication: publication, readingOrderIndex: readingOrderIndex, resource: resource, locator: locator)
                .map { GatedHTMLContentIterator(base: $0, gate: gate) }
        }
    }

    private let base: ContentIterator
    private let gate: ContentGate?

    init(base: ContentIterator, gate: ContentGate?) {
        self.base = base
        self.gate = gate
    }

    func next() async throws -> ContentElement? {
        let element = try await base.next()
        await gate?.pass()
        return element
    }

    func previous() async throws -> ContentElement? {
        let element = try await base.previous()
        await gate?.pass()
        return element
    }
}

/// Speaks nothing: each utterance lasts until the synthesizer cancels it. It keeps the last
/// utterance's word-range callback, so a test can report a word boundary late.
@MainActor
private final class HeldTTSEngine: TTSEngine {
    private(set) var started = 0
    private(set) var utterances: [String] = []
    private(set) var reportRange: ((Range<String.Index>) -> Void)?

    var availableVoices: [TTSVoice] {
        []
    }

    func speak(
        _ utterance: TTSUtterance,
        onSpeakRange: @escaping (Range<String.Index>) -> Void
    ) async -> Result<Void, TTSError> {
        started += 1
        utterances.append(utterance.text)
        reportRange = onSpeakRange
        let (held, _) = AsyncStream<Never>.makeStream()
        await withTaskCancellationHandler {
            for await _ in held {}
        } onCancel: {}
        return .success(())
    }
}

/// Speaks nothing, and returns an utterance only when the test releases it, cancelled or not: an
/// engine whose stop takes time.
@MainActor
private final class StubbornTTSEngine: TTSEngine {
    private(set) var started = 0
    private(set) var utterances: [String] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var availableVoices: [TTSVoice] {
        []
    }

    func release() {
        let released = waiting
        waiting = []
        released.forEach { $0.resume() }
    }

    func speak(
        _ utterance: TTSUtterance,
        onSpeakRange _: @escaping (Range<String.Index>) -> Void
    ) async -> Result<Void, TTSError> {
        started += 1
        utterances.append(utterance.text)
        await withCheckedContinuation { waiting.append($0) }
        return .success(())
    }
}

/// Finds its one voice only when the test answers the lookup, and records the text and voice of each
/// utterance it is asked to speak.
@MainActor
private final class SlowVoiceTTSEngine: TTSEngine {
    static let voice = TTSVoice(
        identifier: "test.voice.en",
        language: Language(code: .bcp47("en")),
        name: "Test voice",
        gender: .unspecified,
        quality: nil
    )

    private(set) var spokenTexts: [String] = []
    private(set) var spokenVoices: [TTSVoice?] = []
    private var lookup: CheckedContinuation<Void, Never>?

    var isLookingUp: Bool {
        lookup != nil
    }

    var availableVoices: [TTSVoice] {
        []
    }

    func answer() {
        lookup?.resume()
        lookup = nil
    }

    func voiceWithIdentifier(_: String) async -> TTSVoice? {
        await withCheckedContinuation { lookup = $0 }
        return Self.voice
    }

    func speak(
        _ utterance: TTSUtterance,
        onSpeakRange _: @escaping (Range<String.Index>) -> Void
    ) async -> Result<Void, TTSError> {
        spokenTexts.append(utterance.text)
        if case let .left(voice) = utterance.voiceOrLanguage {
            spokenVoices.append(voice)
        } else {
            spokenVoices.append(nil)
        }
        let (held, _) = AsyncStream<Never>.makeStream()
        for await _ in held {}
        return .success(())
    }
}

@MainActor
private final class RecordingSynthesizerDelegate: PublicationSpeechSynthesizerDelegate {
    private(set) var states: [PublicationSpeechSynthesizer.State] = []

    var stops: Int {
        states.filter { $0 == .stopped }.count
    }

    func publicationSpeechSynthesizer(
        _: PublicationSpeechSynthesizer,
        stateDidChange state: PublicationSpeechSynthesizer.State
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        states.append(state)
    }

    func publicationSpeechSynthesizer(
        _: PublicationSpeechSynthesizer,
        utterance _: PublicationSpeechSynthesizer.Utterance,
        didFailWithError _: PublicationSpeechSynthesizer.Error
    ) {}
}

private final class SilentAudioSessionManager: AudioSessionManaging {
    func start(with _: AudioSessionUser, isPlaying _: Bool) {}
    func end(for _: AudioSessionUser) {}
    func user(_: AudioSessionUser, didChangePlaying _: Bool) {}
}
