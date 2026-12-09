import CryptoKit
import Foundation
import XCTest

final class ModelStoreInstallerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFlowInstallerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testInstallPublishesOnlyVerifiedSnapshotAtPinnedRevision() async throws {
        let bytes = Data("synthetic-model-data".utf8)
        let store = try makeStore(bytes: bytes)
        let root = root!
        let installer = ReduxModelInstaller(store: store) { url, progress in
            XCTAssertEqual(url.absoluteString, "https://huggingface.co/FluidInference/parakeet-redux-coreml/resolve/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/Encoder.mlmodelc/weight.bin")
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.revisionDirectory.path))
            let temporary = root.appendingPathComponent("test-download")
            try bytes.write(to: temporary)
            progress(Int64(bytes.count))
            return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let installed = try await installer.install { _ in }
        XCTAssertEqual(installed, store.revisionDirectory)
        let verified = try await store.verifyLocalModel()
        XCTAssertEqual(verified, installed)
        try assertNoStagingFolders(store)
    }

    func testCorruptDownloadCannotPublishReadyModel() async throws {
        let bytes = Data("synthetic-model-data".utf8)
        let store = try makeStore(bytes: bytes)
        let root = root!
        let installer = ReduxModelInstaller(store: store) { url, _ in
            let temporary = root.appendingPathComponent("test-download")
            try Data(repeating: 0, count: bytes.count).write(to: temporary)
            return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do {
            _ = try await installer.install { _ in }
            XCTFail("Corrupted download must fail")
        } catch ReduxModelError.integrityFailure {
            // Expected.
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.revisionDirectory.path))
        try assertNoStagingFolders(store)
    }

    func testCancellationRemovesStagingAndNeverPublishes() async throws {
        let store = try makeStore(bytes: Data("synthetic-model-data".utf8))
        let started = expectation(description: "Download started")
        let installer = ReduxModelInstaller(store: store) { _, _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(60))
            throw ReduxModelError.downloadFailed
        }
        let operation = Task { try await installer.install { _ in } }
        await fulfillment(of: [started], timeout: 2)
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Cancelled installation must fail")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.revisionDirectory.path))
        try assertNoStagingFolders(store)
    }

    func testCompletedModelIsReusedWithoutNetwork() async throws {
        let bytes = Data("synthetic-model-data".utf8)
        let store = try makeStore(bytes: bytes)
        let destination = store.revisionDirectory.appendingPathComponent(store.manifest.files[0].path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: destination)
        try store.readyMarkerData().write(to: store.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName))
        let installer = ReduxModelInstaller(store: store) { _, _ in
            XCTFail("A completed model must never be downloaded again")
            throw ReduxModelError.downloadFailed
        }
        let installed = try await installer.install { _ in }
        XCTAssertEqual(installed, store.revisionDirectory)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    func testPublishedCorruptRevisionIsNeverOverwritten() async throws {
        let bytes = Data("synthetic-model-data".utf8)
        let store = try makeStore(bytes: bytes)
        let destination = store.revisionDirectory.appendingPathComponent(store.manifest.files[0].path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let corrupted = Data(repeating: 0, count: bytes.count)
        try corrupted.write(to: destination)
        try store.readyMarkerData().write(to: store.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName))
        let installer = ReduxModelInstaller(store: store) { _, _ in
            XCTFail("A published revision must not be overwritten")
            throw ReduxModelError.downloadFailed
        }
        do {
            _ = try await installer.install { _ in }
            XCTFail("Corrupted installed model must fail")
        } catch ReduxModelError.integrityFailure {
            // Expected.
        }
        XCTAssertEqual(try Data(contentsOf: destination), corrupted)
    }

    func testSymlinkedStorageIsRejectedBeforeDownload() async throws {
        let store = try makeStore(bytes: Data("synthetic-model-data".utf8))
        let outside = root.appendingPathComponent("redirected-storage")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Models"), withDestinationURL: outside)
        let installer = ReduxModelInstaller(store: store) { _, _ in
            XCTFail("Unsafe storage must be rejected before downloading")
            throw ReduxModelError.downloadFailed
        }
        do {
            _ = try await installer.install { _ in }
            XCTFail("Symlinked storage must fail")
        } catch ReduxModelError.integrityFailure {
            // Expected.
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    func testExplicitInstallRemovesOnlyAbandonedStagingDirectories() async throws {
        let bytes = Data("synthetic-model-data".utf8)
        let store = try makeStore(bytes: bytes)
        try FileManager.default.createDirectory(at: store.modelsRoot, withIntermediateDirectories: true)
        let abandoned = store.modelsRoot.appendingPathComponent(".staging-\(UUID().uuidString)")
        let unrelated = store.modelsRoot.appendingPathComponent(".staging-not-a-uuid")
        let published = store.modelsRoot.appendingPathComponent(String(repeating: "b", count: 40))
        let outside = root.appendingPathComponent("preserved-target")
        for directory in [abandoned, unrelated, published, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try bytes.write(to: directory.appendingPathComponent("preserve.bin"))
        }
        let stagingLink = store.modelsRoot.appendingPathComponent(".staging-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: stagingLink, withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: abandoned.appendingPathComponent("nested-link"), withDestinationURL: outside)
        let root = root!
        let installer = ReduxModelInstaller(store: store) { url, _ in
            XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
            let temporary = root.appendingPathComponent("test-download")
            try bytes.write(to: temporary)
            return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        _ = try await installer.install { _ in }
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        for directory in [unrelated, published, outside] {
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("preserve.bin")), bytes)
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: stagingLink.path), outside.path)
    }

    func testV3DownloadUsesOwnRepositoryAndPreservesReduxStaging() async throws {
        let bytes = Data("synthetic-model-data".utf8)
        let redux = try makeStore(bytes: bytes)
        let v3 = try makeStore(bytes: bytes, model: .v3)
        let reduxStage = redux.modelsRoot.appendingPathComponent(".staging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: reduxStage, withIntermediateDirectories: true)
        try bytes.write(to: reduxStage.appendingPathComponent("preserve.bin"))
        let root = root!
        let installer = ReduxModelInstaller(store: v3) { url, _ in
            XCTAssertEqual(url.host, "huggingface.co")
            XCTAssertTrue(url.path.hasPrefix("/FluidInference/parakeet-tdt-0.6b-v3-coreml/resolve/"))
            let temporary = root.appendingPathComponent("test-v3-download")
            try bytes.write(to: temporary)
            return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let installed = try await installer.install { _ in }
        XCTAssertEqual(installed, v3.revisionDirectory)
        XCTAssertEqual(try Data(contentsOf: reduxStage.appendingPathComponent("preserve.bin")), bytes)
        XCTAssertEqual(try ReduxModelStore.selectedModel(root: root), .redux, "Downloading alone must not activate a model")
    }

    func testMarkerlessEmptyAndPartialRevisionsRecoverOnlyAfterDownloadVerification() async throws {
        let bytes = Data("synthetic-model-data".utf8)
        for partial in [false, true] {
            let caseRoot = root.appendingPathComponent(partial ? "partial" : "empty")
            let store = try makeStore(bytes: bytes, model: .v3, rootURL: caseRoot)
            try FileManager.default.createDirectory(at: store.revisionDirectory, withIntermediateDirectories: true)
            let oldFile = store.revisionDirectory.appendingPathComponent("unfinished.bin")
            let oldBytes = Data("unfinished synthetic copy".utf8)
            if partial { try oldBytes.write(to: oldFile) }
            let quarantine = quarantineDirectory(store)
            let installer = ReduxModelInstaller(store: store) { url, _ in
                XCTAssertTrue(FileManager.default.fileExists(atPath: store.revisionDirectory.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: quarantine.path))
                if partial { XCTAssertEqual(try Data(contentsOf: oldFile), oldBytes) }
                let temporary = caseRoot.appendingPathComponent("download")
                try bytes.write(to: temporary)
                return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let installed = try await installer.install { _ in }
            XCTAssertEqual(installed, store.revisionDirectory)
            let verified = try await store.verifyLocalModel()
            XCTAssertEqual(verified, installed)
            XCTAssertTrue(FileManager.default.fileExists(atPath: quarantine.path))
            if partial {
                XCTAssertEqual(try Data(contentsOf: quarantine.appendingPathComponent("unfinished.bin")), oldBytes)
            }
            XCTAssertEqual(try ReduxModelStore.selectedModel(root: caseRoot), .redux,
                           "Recovery must not activate a model")
            try assertNoStagingFolders(store)
        }
    }

    func testMalformedReadyMarkerIsPreservedWithoutDownload() async throws {
        let store = try makeStore(bytes: Data("synthetic-model-data".utf8))
        try FileManager.default.createDirectory(at: store.revisionDirectory, withIntermediateDirectories: true)
        let marker = store.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName)
        let original = Data("malformed synthetic marker".utf8)
        try original.write(to: marker)
        let installer = ReduxModelInstaller(store: store) { _, _ in
            XCTFail("An existing marker is not proof that a revision was never published")
            throw ReduxModelError.downloadFailed
        }
        do {
            _ = try await installer.install { _ in }
            XCTFail("A malformed ready marker must fail closed")
        } catch ReduxModelError.notInstalled {}
        XCTAssertEqual(try Data(contentsOf: marker), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantineDirectory(store).path))
    }

    func testRecoveryRejectsRevisionAndMarkerSymlinksIncludingDanglingLinks() async throws {
        for markerLink in [false, true] {
            for dangling in [false, true] {
                let caseRoot = root.appendingPathComponent("case-\(markerLink)-\(dangling)")
                let bytes = Data("preserved synthetic target".utf8)
                let store = try makeStore(bytes: bytes, rootURL: caseRoot)
                try FileManager.default.createDirectory(at: store.revisionDirectory, withIntermediateDirectories: true)
                let outside = caseRoot.appendingPathComponent("outside-target")
                if !dangling { try bytes.write(to: outside) }
                let link = markerLink
                    ? store.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName)
                    : store.revisionDirectory
                if !markerLink { try FileManager.default.removeItem(at: link) }
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
                let installer = ReduxModelInstaller(store: store) { _, _ in
                    XCTFail("A revision or marker symlink must fail before download")
                    throw ReduxModelError.downloadFailed
                }
                do {
                    _ = try await installer.install { _ in }
                    XCTFail("Symlinks must not authorize recovery")
                } catch ReduxModelError.integrityFailure {}
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), outside.path)
                if !dangling { XCTAssertEqual(try Data(contentsOf: outside), bytes) }
                XCTAssertFalse(FileManager.default.fileExists(atPath: quarantineDirectory(store).path))
            }
        }
    }

    func testCancelledRecoveryPreservesOriginalTreeAndSelection() async throws {
        let store = try makeStore(bytes: Data("synthetic-model-data".utf8), model: .v3)
        try FileManager.default.createDirectory(at: store.revisionDirectory, withIntermediateDirectories: true)
        let oldFile = store.revisionDirectory.appendingPathComponent("unfinished.bin")
        let bytes = Data("unfinished synthetic copy".utf8)
        try bytes.write(to: oldFile)
        let started = expectation(description: "Recovery download started")
        let installer = ReduxModelInstaller(store: store) { _, _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(60))
            throw ReduxModelError.downloadFailed
        }
        let operation = Task { try await installer.install { _ in } }
        await fulfillment(of: [started], timeout: 2)
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Cancelled recovery must not publish")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: oldFile), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantineDirectory(store).path))
        XCTAssertEqual(try ReduxModelStore.selectedModel(root: root), .redux)
        try assertNoStagingFolders(store)
    }

    func testRecoveryRechecksDirectoryIdentityAndMarkerBeforeCommit() async throws {
        for publishMarker in [false, true] {
            let caseRoot = root.appendingPathComponent(publishMarker ? "marker-changed" : "identity-changed")
            let bytes = Data("synthetic-model-data".utf8)
            let store = try makeStore(bytes: bytes, rootURL: caseRoot)
            try FileManager.default.createDirectory(at: store.revisionDirectory, withIntermediateDirectories: true)
            let protected = Data("concurrent synthetic state".utf8)
            let protectedFile = store.revisionDirectory.appendingPathComponent("preserve.bin")
            let installer = ReduxModelInstaller(store: store) { url, _ in
                if publishMarker {
                    try store.readyMarkerData().write(to: store.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName))
                } else {
                    try FileManager.default.moveItem(at: store.revisionDirectory,
                                                     to: caseRoot.appendingPathComponent("previous-directory"))
                    try FileManager.default.createDirectory(at: store.revisionDirectory, withIntermediateDirectories: false)
                }
                try protected.write(to: protectedFile)
                let temporary = caseRoot.appendingPathComponent("download")
                try bytes.write(to: temporary)
                return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            do {
                _ = try await installer.install { _ in }
                XCTFail("A changed destination must not be quarantined or overwritten")
            } catch ReduxModelError.integrityFailure {}
            XCTAssertEqual(try Data(contentsOf: protectedFile), protected)
            XCTAssertFalse(FileManager.default.fileExists(atPath: quarantineDirectory(store).path))
            try assertNoStagingFolders(store)
        }
    }

    func testPublicationFailureRestoresMarkerlessDirectory() async throws {
        let bytes = Data("synthetic-model-data".utf8)
        let store = try makeStore(bytes: bytes)
        try FileManager.default.createDirectory(at: store.revisionDirectory, withIntermediateDirectories: true)
        let original = Data("unfinished synthetic copy".utf8)
        let oldFile = store.revisionDirectory.appendingPathComponent("unfinished.bin")
        try original.write(to: oldFile)
        let root = root!
        let installer = ReduxModelInstaller(store: store, publishSnapshot: { _, _ in
            throw ReduxModelError.downloadFailed
        }) { url, _ in
            let temporary = root.appendingPathComponent("download")
            try bytes.write(to: temporary)
            return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do {
            _ = try await installer.install { _ in }
            XCTFail("Publication failure must be reported")
        } catch ReduxModelError.downloadFailed {}
        XCTAssertEqual(try Data(contentsOf: oldFile), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantineDirectory(store).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName).path))
        try assertNoStagingFolders(store)
    }

    func testRecoveryDoesNotReplaceAnExistingQuarantine() async throws {
        let store = try makeStore(bytes: Data("synthetic-model-data".utf8))
        try FileManager.default.createDirectory(at: store.revisionDirectory, withIntermediateDirectories: true)
        let quarantine = quarantineDirectory(store)
        try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: false)
        let preserved = Data("previous incomplete copy".utf8)
        let oldFile = quarantine.appendingPathComponent("preserve.bin")
        try preserved.write(to: oldFile)
        let installer = ReduxModelInstaller(store: store) { _, _ in
            XCTFail("Recovery must be bounded before downloading another copy")
            throw ReduxModelError.downloadFailed
        }
        do {
            _ = try await installer.install { _ in }
            XCTFail("An existing quarantine must be preserved")
        } catch ReduxModelError.integrityFailure {}
        XCTAssertEqual(try Data(contentsOf: oldFile), preserved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.revisionDirectory.path))
    }

    func testOversizeDownloadDelegateReportsIntegrityFailure() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        // This task is never resumed; delegate events are synthetic.
        let task = session.downloadTask(with: URL(string: "https://example.invalid/synthetic")!)
        let progress = DownloadProgress(expectedBytes: 8) { _ in }
        progress.urlSession(session, downloadTask: task, didWriteData: 8,
                            totalBytesWritten: 8, totalBytesExpectedToWrite: 8)
        XCTAssertNoThrow(try progress.checkSizeLimit())
        progress.urlSession(session, downloadTask: task, didWriteData: 1,
                            totalBytesWritten: 9, totalBytesExpectedToWrite: 9)
        do {
            try progress.checkSizeLimit()
            XCTFail("Size rejection must not be presented as user cancellation")
        } catch ReduxModelError.integrityFailure {}
    }

    private func quarantineDirectory(_ store: ReduxModelStore) -> URL {
        store.modelsRoot.appendingPathComponent(".incomplete-\(store.manifest.revision)")
    }

    private func makeStore(bytes: Data, model: KeyboardSpeechModel = .redux, rootURL: URL? = nil) throws -> ReduxModelStore {
        let file = ReduxModelManifest.File(path: "Encoder.mlmodelc/weight.bin", size: Int64(bytes.count),
                                          sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        return try ReduxModelStore(root: rootURL ?? root, manifest: .init(schemaVersion: 1, id: model.modelID,
            repository: model.repository, revision: String(repeating: "a", count: 40),
            license: "CC-BY-4.0", attribution: "Synthetic test fixture", files: [file]))
    }

    private func assertNoStagingFolders(_ store: ReduxModelStore) throws {
        let remaining = try FileManager.default.contentsOfDirectory(atPath: store.modelsRoot.path)
        XCTAssertFalse(remaining.contains { $0.hasPrefix(".staging-") })
    }
}
