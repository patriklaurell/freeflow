import Foundation
import XCTest
@testable import LocalASR

final class ReduxKeyboardTranscriberTests: XCTestCase {
    private let directory = URL(fileURLWithPath: "/synthetic/redux")

    func testRejectsInvalidInputBeforeLoading() async throws {
        let factory = ReduxTestFactory()
        let transcriber = makeTranscriber(factory)
        await assertFailure(.emptyAudio) { try await transcriber.transcribe(samples: []) }
        await assertFailure(.invalidAudio) { try await transcriber.transcribe(samples: [.nan]) }
        await assertFailure(.invalidAudio) { try await transcriber.transcribe(samples: [.infinity]) }
        await assertFailure(.recordingTooLong) {
            try await transcriber.transcribe(
                samples: [Float](repeating: 0, count: ReduxKeyboardTranscriber.maximumSampleCount + 1)
            )
        }
        await assertFailure(.unsupportedLanguage) {
            try await transcriber.transcribe(samples: [0], language: "unsupported")
        }
        let count = await factory.loadCount
        XCTAssertEqual(count, 0)
    }

    func testReusesPreparedSessionAndForwardsSwedishHint() async throws {
        let factory = ReduxTestFactory()
        let transcriber = makeTranscriber(factory)
        try await transcriber.prepare()
        try await transcriber.prepare()
        let result = try await transcriber.transcribe(samples: [0.25, -0.25], language: "sv")
        XCTAssertEqual(result, "Synthetic transcript")
        let count = await factory.loadCount
        let worker = await factory.sessions[0]
        let languages = await worker.languages
        let audio = await worker.recordings
        XCTAssertEqual(count, 1)
        XCTAssertEqual(languages, ["sv"])
        XCTAssertEqual(audio, [[0.25, -0.25]])
        await transcriber.unload()
        let unloadCount = await worker.unloadCount
        XCTAssertGreaterThanOrEqual(unloadCount, 1)
    }

    func testConcurrentOperationsAreRejected() async throws {
        let started = ReduxTestGate()
        let release = ReduxTestGate()
        let worker = ReduxTestSession(started: started, release: release)
        let transcriber = ReduxKeyboardTranscriber(modelDirectory: directory) { _ in worker }
        let recording = Task { try await transcriber.transcribe(samples: [0], language: "en") }
        await started.wait()
        await assertFailure(.busy) {
            try await transcriber.prepare()
            return ""
        }
        await assertFailure(.busy) { try await transcriber.transcribe(samples: [0]) }
        await release.open()
        let result = try await recording.value
        XCTAssertEqual(result, "Synthetic transcript")
        await transcriber.unload()
    }

    func testUnloadCancelsLoadWaitsForItsCompletionAndRejectsStaleSession() async throws {
        let started = ReduxTestGate()
        let release = ReduxTestGate()
        let cancelled = ReduxTestGate()
        let factory = ReduxTestFactory(started: started, release: release, cancelled: cancelled)
        let transcriber = makeTranscriber(factory)
        let preparation = Task { try await transcriber.prepare() }
        await started.wait()
        let unloading = Task { await transcriber.unload() }
        // The factory deliberately ignores cancellation until released, like a
        // synchronous Core ML load. This signal proves unload reached it.
        await cancelled.wait()
        await assertFailure(.busy) { try await transcriber.transcribe(samples: [0]) }
        await release.open()
        await unloading.value
        do {
            try await preparation.value
            XCTFail("A load invalidated by unload must not become ready")
        } catch is CancellationError {
            // Expected.
        }
        let first = await factory.sessions[0]
        let unloadCount = await first.unloadCount
        XCTAssertGreaterThanOrEqual(unloadCount, 1)
        try await transcriber.prepare()
        let loadCount = await factory.loadCount
        XCTAssertEqual(loadCount, 2)
        await transcriber.unload()
    }

    func testCallerCancellationDiscardsLateTranscriptAndReleasesSession() async throws {
        let started = ReduxTestGate()
        let release = ReduxTestGate()
        let cancelled = ReduxTestGate()
        let worker = ReduxTestSession(started: started, release: release, cancelled: cancelled)
        let transcriber = ReduxKeyboardTranscriber(modelDirectory: directory) { _ in worker }
        let recording = Task { try await transcriber.transcribe(samples: [0]) }
        await started.wait()
        recording.cancel()
        await cancelled.wait()
        await release.open()
        do {
            _ = try await recording.value
            XCTFail("A cancelled recording must not return a transcript")
        } catch is CancellationError {
            // Expected.
        }
        let unloadCount = await worker.unloadCount
        XCTAssertGreaterThanOrEqual(unloadCount, 1)
        await transcriber.unload()
    }

    func testLoadErrorsAreRedactedAndRetryable() async throws {
        let factory = ReduxTestFactory(failFirstLoad: true)
        let transcriber = makeTranscriber(factory)
        await assertFailure(.modelUnavailable) {
            try await transcriber.prepare()
            return ""
        }
        try await transcriber.prepare()
        let loadCount = await factory.loadCount
        XCTAssertEqual(loadCount, 2)
        await transcriber.unload()
    }

    private func makeTranscriber(_ factory: ReduxTestFactory) -> ReduxKeyboardTranscriber {
        ReduxKeyboardTranscriber(modelDirectory: directory) { _ in try await factory.make() }
    }

    private func assertFailure(
        _ expected: ReduxKeyboardTranscriber.Failure,
        operation: () async throws -> String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected a local inference error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ReduxKeyboardTranscriber.Failure, expected, file: file, line: line)
        }
    }
}

private actor ReduxTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor ReduxTestFactory {
    private let started: ReduxTestGate?
    private let release: ReduxTestGate?
    private let cancelled: ReduxTestGate?
    private let failFirstLoad: Bool
    private(set) var loadCount = 0
    private(set) var sessions: [ReduxTestSession] = []

    init(
        started: ReduxTestGate? = nil,
        release: ReduxTestGate? = nil,
        cancelled: ReduxTestGate? = nil,
        failFirstLoad: Bool = false
    ) {
        self.started = started
        self.release = release
        self.cancelled = cancelled
        self.failFirstLoad = failFirstLoad
    }

    func make() async throws -> any ReduxKeyboardSession {
        loadCount += 1
        if failFirstLoad && loadCount == 1 {
            throw NSError(domain: "Synthetic sensitive dependency error", code: 1)
        }
        let worker = ReduxTestSession()
        sessions.append(worker)
        await started?.open()
        let cancelled = cancelled
        await withTaskCancellationHandler {
            await release?.wait()
        } onCancel: {
            Task { await cancelled?.open() }
        }
        return worker
    }
}

private actor ReduxTestSession: ReduxKeyboardSession {
    private let started: ReduxTestGate?
    private let release: ReduxTestGate?
    private let cancelled: ReduxTestGate?
    private(set) var languages: [String?] = []
    private(set) var recordings: [[Float]] = []
    private(set) var unloadCount = 0

    init(
        started: ReduxTestGate? = nil,
        release: ReduxTestGate? = nil,
        cancelled: ReduxTestGate? = nil
    ) {
        self.started = started
        self.release = release
        self.cancelled = cancelled
    }

    func transcribe(samples: [Float], language: String?) async throws -> String {
        recordings.append(samples)
        languages.append(language)
        await started?.open()
        let cancelled = cancelled
        await withTaskCancellationHandler {
            await release?.wait()
        } onCancel: {
            Task { await cancelled?.open() }
        }
        return "  Synthetic transcript\n"
    }

    func unload() { unloadCount += 1 }
}
