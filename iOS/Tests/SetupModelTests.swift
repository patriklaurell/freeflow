import Foundation
import XCTest

@MainActor
final class SetupModelTests: XCTestCase {
    func testDownloadFailureSurvivesAutomaticCheckAndLateProgress() async {
        let fixture = SetupFixture()
        let model = SetupModel(dependencies: fixture.dependencies)
        await model.checkModel()?.value
        fixture.installError = URLError(.notConnectedToInternet)
        await model.downloadAndActivate()?.value
        let failure = model.failure
        XCTAssertNotNil(failure)
        XCTAssertEqual(model.activeModel, .redux)
        XCTAssertEqual(fixture.activations, 0)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.progress)
        XCTAssertNil(model.checkModel(), "Appearance must not overwrite an explicit download error")
        XCTAssertEqual(fixture.verifications, 1)
        fixture.progressCallbacks.last?(.init(completedBytes: 9, totalBytes: 10, phase: .downloading))
        await Task.yield()
        XCTAssertEqual(model.failure, failure)
        XCTAssertNil(model.progress)
        XCTAssertTrue(failure?.diagnostic.contains("NSURLErrorDomain (-1009)") == true)
    }

    func testExplicitRetryClearsFailureAndActivatesOnlyAfterSuccess() async {
        let fixture = SetupFixture()
        let model = SetupModel(dependencies: fixture.dependencies)
        await model.checkModel()?.value
        fixture.installError = URLError(.timedOut)
        await model.downloadAndActivate()?.value
        XCTAssertNotNil(model.failure)
        fixture.installError = nil
        let retry = model.downloadAndActivate()
        XCTAssertNil(model.failure)
        await retry?.value
        XCTAssertTrue(model.modelReady)
        XCTAssertEqual(model.activeModel, .v3)
        XCTAssertEqual(fixture.activations, 1)
    }

    func testChangingCandidateClearsFailureAndMissingModelIsNormal() async {
        let fixture = SetupFixture()
        let model = SetupModel(dependencies: fixture.dependencies)
        fixture.installError = ReduxModelError.downloadFailed
        await model.downloadAndActivate()?.value
        XCTAssertNotNil(model.failure)
        model.candidateModel = .redux
        await model.checkModel(userInitiated: true)?.value
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.modelReady)
        XCTAssertTrue(model.message.contains("not downloaded"))
        XCTAssertEqual(model.activeModel, .redux)
    }

    func testUnexpectedURLCancellationIsNotReportedAsUserStopped() async {
        let fixture = SetupFixture()
        let model = SetupModel(dependencies: fixture.dependencies)
        fixture.installError = URLError(.cancelled)
        await model.downloadAndActivate()?.value
        XCTAssertNotNil(model.failure)
        XCTAssertTrue(model.failure?.detail.contains("unexpectedly") == true)
        XCTAssertTrue(model.failure?.diagnostic.contains("NSURLErrorDomain (-999)") == true)
        XCTAssertFalse(model.message.hasPrefix("Setup stopped"))
    }

    func testExplicitAndBackgroundCancellationPreserveSelectionWithoutFailure() async {
        for reason in [SetupModel.CancellationReason.user, .background] {
            let fixture = SetupFixture()
            let model = SetupModel(dependencies: fixture.dependencies)
            await model.checkModel()?.value
            let started = expectation(description: "Injected installer started")
            fixture.beforeInstall = {
                started.fulfill()
                try await Task.sleep(for: .seconds(30))
            }
            let task = model.downloadAndActivate()
            await fulfillment(of: [started], timeout: 1)
            model.cancel(reason: reason)
            await task?.value
            XCTAssertNil(model.failure)
            XCTAssertFalse(model.busy)
            XCTAssertEqual(model.activeModel, .redux)
            XCTAssertEqual(fixture.activations, 0)
            XCTAssertTrue(model.message.hasPrefix("Setup stopped"))
            if reason == .background { XCTAssertTrue(model.message.contains("background")) }
        }
    }

    func testMissingFilesDuringDownloadAreAVisibleFailure() async {
        let fixture = SetupFixture()
        let model = SetupModel(dependencies: fixture.dependencies)
        await model.checkModel()?.value
        XCTAssertNil(model.failure)
        fixture.installError = ReduxModelError.notInstalled
        await model.downloadAndActivate()?.value
        XCTAssertNotNil(model.failure)
        XCTAssertEqual(model.failure?.diagnostic, "Download · model.notInstalled")
    }

    func testPreNetworkStorageFailureShowsSafeCodesAndPreservesSelection() async {
        let fixture = SetupFixture()
        let model = SetupModel(dependencies: fixture.dependencies)
        await model.checkModel()?.value
        fixture.installError = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteNoPermission.rawValue,
                                       userInfo: [NSLocalizedDescriptionKey: "Synthetic private path /private/example",
                                                  NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))])
        await model.downloadAndActivate()?.value
        XCTAssertEqual(model.activeModel, .redux)
        XCTAssertEqual(fixture.activations, 0)
        XCTAssertTrue(model.failure?.diagnostic.contains("NSCocoaErrorDomain (513)") == true)
        XCTAssertTrue(model.failure?.diagnostic.contains("NSPOSIXErrorDomain (13)") == true)
        XCTAssertFalse(model.failure?.detail.contains("/private/") == true)
        XCTAssertFalse(model.failure?.diagnostic.contains("/private/") == true)
    }

    func testActivationErrorRefreshesSelectionIfCommitAlreadyHappened() async {
        let fixture = SetupFixture()
        let model = SetupModel(dependencies: fixture.dependencies)
        await model.checkModel()?.value
        fixture.activationError = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteNoPermission.rawValue)
        fixture.commitBeforeActivationError = true
        await model.downloadAndActivate()?.value
        XCTAssertEqual(model.activeModel, .v3)
        XCTAssertNotNil(model.failure)
        XCTAssertFalse(model.message.contains("unchanged"))
        XCTAssertTrue(model.failure?.diagnostic.hasPrefix("Activation") == true)
    }

    func testDiagnosticWhitelistDoesNotExposeArbitraryErrorStringsOrDomains() {
        let unknown = NSError(domain: "synthetic-private-domain", code: 44,
                              userInfo: [NSLocalizedDescriptionKey: "https://example.invalid/private-resource"])
        let unknownFailure = SetupFailure(error: unknown, operation: .download)
        XCTAssertEqual(unknownFailure.diagnostic, "Download · unclassified error")
        XCTAssertFalse(unknownFailure.detail.contains("example.invalid"))
        let hugeCode = SetupFailure(error: NSError(domain: NSPOSIXErrorDomain, code: Int.max), operation: .download)
        XCTAssertTrue(hugeCode.diagnostic.contains(String(Int.max)), "Diagnostic conversion must not narrow or trap")
        let integrity = SetupFailure(error: ReduxModelError.integrityFailure, operation: .download)
        XCTAssertFalse(integrity.detail.lowercased().contains("reinstall"))
        let space = SetupFailure(error: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)), operation: .download)
        XCTAssertTrue(space.detail.contains("free storage"))
    }
}

@MainActor
private final class SetupFixture {
    typealias Progress = @Sendable (ReduxModelInstallProgress) -> Void
    var selected: KeyboardSpeechModel = .redux
    var verifyError: Error? = ReduxModelError.notInstalled
    var installError: Error?
    var activationError: Error?
    var commitBeforeActivationError = false
    var beforeInstall: (@MainActor () async throws -> Void)?
    var progressCallbacks: [Progress] = []
    var verifications = 0
    var activations = 0

    var dependencies: SetupModel.Dependencies {
        .init(
            selectedModel: { self.selected },
            verify: { _ in
                self.verifications += 1
                if let error = self.verifyError { throw error }
            },
            install: { _, progress in
                self.progressCallbacks.append(progress)
                try await self.beforeInstall?()
                if let error = self.installError { throw error }
            },
            activate: { model in
                self.activations += 1
                if self.commitBeforeActivationError { self.selected = model }
                if let error = self.activationError { throw error }
                self.selected = model
            },
            microphoneGranted: { false }
        )
    }
}
