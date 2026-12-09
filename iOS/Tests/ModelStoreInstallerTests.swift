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

    private func makeStore(bytes: Data, model: KeyboardSpeechModel = .redux) throws -> ReduxModelStore {
        let file = ReduxModelManifest.File(path: "Encoder.mlmodelc/weight.bin", size: Int64(bytes.count),
                                          sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        return try ReduxModelStore(root: root, manifest: .init(schemaVersion: 1, id: model.modelID,
            repository: model.repository, revision: String(repeating: "a", count: 40),
            license: "CC-BY-4.0", attribution: "Synthetic test fixture", files: [file]))
    }

    private func assertNoStagingFolders(_ store: ReduxModelStore) throws {
        let remaining = try FileManager.default.contentsOfDirectory(atPath: store.modelsRoot.path)
        XCTAssertFalse(remaining.contains { $0.hasPrefix(".staging-") })
    }
}
