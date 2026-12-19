//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
@testable import ReadiumNavigator
import ReadiumShared
import Testing
import WebKit

/// A closed server reads nothing more of the publication, and its close
/// returns only once nothing is still being read: a host releases the
/// publication's file after it. A read held forever would hang the run, so
/// each test is bounded.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct WebViewServerCloseTests {
    @Test func aRequestAfterTheCloseFailsWithoutAskingForItsResource() async {
        let fixture = Fixture()

        await fixture.server.close()
        let task = fixture.start("late.xhtml")
        await settle()

        #expect(task.failed)
        #expect(fixture.asked == [])
    }

    /// The request that completes is the positive control: it was being served.
    @Test func theCloseWaitsForARequestBeingServed() async throws {
        let fixture = Fixture()
        let task = fixture.start("chapter.xhtml")
        try await waitUntil { fixture.asked == ["chapter.xhtml"] }

        let close = fixture.closing()
        await settle()
        #expect(!close.returned)

        fixture.gate.open()
        await close.task.value
        #expect(task.finished)
    }

    @Test func theCloseWaitsForARequestTheWebViewStopped() async throws {
        let fixture = Fixture()
        let task = fixture.start("chapter.xhtml")
        try await waitUntil { fixture.asked == ["chapter.xhtml"] }
        fixture.server.webView(fixture.webView, stop: task)

        let close = fixture.closing()
        await settle()
        #expect(!close.returned)

        fixture.gate.open()
        await close.task.value
    }

    @Test func aReadOutsideARequestIsRefusedAfterTheClose() async {
        let fixture = Fixture()
        await fixture.server.close()

        var ran = false
        let read = await fixture.server.whileOpen {
            ran = true
            return 1
        }

        #expect(read == nil)
        #expect(!ran)
    }

    @Test func theCloseWaitsForAReadOutsideARequest() async throws {
        let fixture = Fixture()
        let gate = fixture.gate
        let read = Task { await fixture.server.whileOpen { await gate.wait() } }
        try await waitUntil { gate.entered == 1 }

        let close = fixture.closing()
        await settle()
        #expect(!close.returned)

        gate.open()
        await close.task.value
        await read.value
    }
}

@MainActor
private final class Fixture {
    let server = WebViewServer(scheme: "readium", formatSniffer: DefaultFormatSniffer())
    let webView = WKWebView()
    let gate = Gate()
    private(set) var asked: [String] = []
    private var baseURL: AbsoluteURL!

    init() {
        baseURL = server.serve(at: UUID().uuidString) { [weak self] href in
            self?.asked.append(href.string)
            await self?.gate.wait()
            return (DataResource(string: "<html/>"), .html)
        }
    }

    func start(_ path: String) -> RecordingSchemeTask {
        let task = RecordingSchemeTask(baseURL.appendingPath(path, isDirectory: false).url)
        server.webView(webView, start: task)
        return task
    }

    func closing() -> Closing {
        let closing = Closing()
        closing.task = Task { [server] in
            await server.close()
            closing.returned = true
        }
        return closing
    }
}

@MainActor
private final class Closing {
    var returned = false
    var task = Task<Void, Never> {}
}

/// Holds its callers until opened.
@MainActor
private final class Gate {
    private(set) var entered = 0
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let resumed = waiters
        waiters = []
        resumed.forEach { $0.resume() }
    }
}

private final class RecordingSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private(set) var finished = false
    private(set) var failed = false

    init(_ url: URL) {
        request = URLRequest(url: url)
    }

    func didReceive(_: URLResponse) {}

    func didReceive(_: Data) {}

    func didFinish() {
        finished = true
    }

    func didFailWithError(_: any Error) {
        failed = true
    }
}

@MainActor
private func settle() async {
    for _ in 0 ..< 50 {
        await Task.yield()
    }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    var polls = 0
    while !condition(), polls < 200 {
        try await Task.sleep(nanoseconds: 10_000_000)
        polls += 1
    }
    #expect(condition())
}
