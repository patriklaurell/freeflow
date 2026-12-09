import CryptoKit
import Foundation
import XCTest

final class ModelStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFlowModelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testValidCompletedModelIsVerified() async throws {
        let store = try fixture()
        let directory = try await store.verifyLocalModel()
        XCTAssertEqual(directory, store.revisionDirectory)
    }

    func testPartialInstallationIsNeverReady() throws {
        let store = try fixture(publish: false)
        XCTAssertThrowsError(try store.installedDirectory())
    }

    func testReadyMarkerDoesNotBypassHashValidation() async throws {
        let store = try fixture()
        // Same byte count: a size-only or ready-marker-only check would miss this corruption.
        try Data("altered-fixture".utf8).write(to: store.revisionDirectory.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        do {
            _ = try await store.verifyLocalModel()
            XCTFail("Corrupted data must not be loaded")
        } catch ReduxModelError.integrityFailure {
            // Expected.
        }
    }

    func testMultiChunkHashVerifiesEntireFileAndRejectsLaterSameLengthCorruption() async throws {
        var bytes = Data(repeating: 0x51, count: 3 * 1_048_576 + 37)
        let store = try fixture(bytes: bytes)
        let verified = try await store.verifyLocalModel()
        XCTAssertEqual(verified, store.revisionDirectory)
        // Change a byte after two complete read chunks without changing size
        // or the ready marker. Every load must still hash all model bytes.
        bytes[2 * 1_048_576 + 17] ^= 0xff
        try bytes.write(to: store.revisionDirectory.appendingPathComponent(store.manifest.files[0].path))
        do {
            _ = try await store.verifyLocalModel()
            XCTFail("Corruption beyond the first chunk must be rejected")
        } catch ReduxModelError.integrityFailure {}
    }

    func testHashChunkHonorsTaskCancellation() async throws {
        let store = try fixture(bytes: Data(repeating: 0x37, count: 2 * 1_048_576 + 19))
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let file = store.manifest.files[0]
            try store.verify(file, at: store.revisionDirectory.appendingPathComponent(file.path))
        }
        do {
            try await operation.value
            XCTFail("Chunk verification must preserve cancellation")
        } catch is CancellationError {}
    }

    func testMissingFileIsRejected() throws {
        let store = try fixture()
        try FileManager.default.removeItem(at: store.revisionDirectory.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        XCTAssertThrowsError(try store.verifyFiles(in: store.revisionDirectory))
    }

    func testFileSymlinkIsRejectedEvenWhenContentsMatch() throws {
        let store = try fixture()
        let file = store.revisionDirectory.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin")
        let target = root.appendingPathComponent("same-content.bin")
        try FileManager.default.moveItem(at: file, to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertThrowsError(try store.verifyFiles(in: store.revisionDirectory))
    }

    func testParentDirectorySymlinkIsRejected() throws {
        let store = try fixture()
        let weights = store.revisionDirectory.appendingPathComponent("Encoder.mlmodelc/weights")
        let target = root.appendingPathComponent("moved-weights")
        try FileManager.default.moveItem(at: weights, to: target)
        try FileManager.default.createSymbolicLink(at: weights, withDestinationURL: target)
        XCTAssertThrowsError(try store.verifyFiles(in: store.revisionDirectory))
    }

    func testChangedManifestCannotReuseReadyMarker() throws {
        let original = try fixture()
        let changed = manifest(files: original.manifest.files, attribution: "Updated test attribution")
        let store = try ReduxModelStore(root: root, manifest: changed)
        XCTAssertThrowsError(try store.installedDirectory())
    }

    func testManifestRejectsTraversalDuplicatesAndInvalidDigests() throws {
        let digest = String(repeating: "a", count: 64)
        for path in ["../weight.bin", "/weight.bin", "Encoder//weight.bin", "Encoder/./weight.bin", "Encoder\\weight.bin", "a:b", ".freeflow-ready.json"] {
            let bad = manifest(files: [.init(path: path, size: 1, sha256: digest)])
            XCTAssertThrowsError(try bad.validate(), path)
        }
        let duplicate = ReduxModelManifest.File(path: "weight.bin", size: 1, sha256: digest)
        XCTAssertThrowsError(try manifest(files: [duplicate, duplicate]).validate())
        XCTAssertThrowsError(try manifest(files: [.init(path: "weight.bin", size: 1, sha256: "incorrect")]).validate())
        XCTAssertThrowsError(try manifest(files: [.init(path: "weight.bin", size: 0, sha256: digest)]).validate())
    }

    func testMalformedOrMissingManifestIsRejected() throws {
        XCTAssertThrowsError(try ReduxModelManifest.decode(Data("{}".utf8)))
        XCTAssertThrowsError(try ReduxModelManifest.decode(Data(repeating: 32, count: 1_000_001)))
        let bundleURL = root.appendingPathComponent("Empty.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>test.empty</string></dict></plist>".utf8)
            .write(to: bundleURL.appendingPathComponent("Info.plist"))
        let emptyBundle = try XCTUnwrap(Bundle(url: bundleURL))
        XCTAssertThrowsError(try ReduxModelManifest.load(bundle: emptyBundle))
    }

    func testBundledManifestPinsAllReduxFiles() throws {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: Self.self)
        #endif
        let bundled = try ReduxModelManifest.load(bundle: bundle)
        XCTAssertEqual(bundled.revision, "8c5ef97a29cd120dc76b354b3f22b7fec3b486f9")
        XCTAssertEqual(bundled.files.count, 22)
        XCTAssertEqual(bundled.totalBytes, 220_462_264)
        for path in ["Encoder.mlmodelc/weights/weight.bin", "Decoder.mlmodelc/weights/weight.bin",
                     "JointDecisionv3.mlmodelc/weights/weight.bin", "Preprocessor.mlmodelc/weights/weight.bin",
                     "parakeet_vocab.json", "parakeet_v3_vocab.json", "README.md"] {
            XCTAssertTrue(bundled.files.contains { $0.path == path }, path)
        }
    }

    func testBundledV3ManifestUsesPinnedAssetsAndSeparateIdentity() throws {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: Self.self)
        #endif
        let bundled = try ReduxModelManifest.load(model: .v3, bundle: bundle)
        XCTAssertEqual(bundled.id, KeyboardSpeechModel.v3.modelID)
        XCTAssertEqual(bundled.repository, KeyboardSpeechModel.v3.repository)
        XCTAssertEqual(bundled.revision, "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe")
        XCTAssertEqual(bundled.files.count, 21)
        XCTAssertEqual(bundled.totalBytes, 483_105_645)
    }

    func testMissingSelectionDefaultsToRedux() throws {
        XCTAssertEqual(try ReduxModelStore.selectedModel(root: root), .redux)
    }

    func testVerifiedModelSelectionAndStorageAreIsolated() async throws {
        let redux = try fixture()
        let v3 = try fixture(model: .v3)
        XCTAssertEqual(redux.modelsRoot.lastPathComponent, "ParakeetRedux")
        XCTAssertEqual(v3.modelsRoot.lastPathComponent, "ParakeetV3")
        XCTAssertNotEqual(redux.revisionDirectory, v3.revisionDirectory)
        let reduxMarker = try Data(contentsOf: redux.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName))
        try await v3.activate()
        XCTAssertEqual(try ReduxModelStore.selectedModel(root: root), .v3)
        let verifiedRedux = try await redux.verifyLocalModel()
        XCTAssertEqual(verifiedRedux, redux.revisionDirectory)
        XCTAssertEqual(try Data(contentsOf: redux.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName)), reduxMarker)
        try await redux.activate()
        XCTAssertEqual(try ReduxModelStore.selectedModel(root: root), .redux)
    }

    func testIncompleteAndCorruptModelCannotReplaceSelection() async throws {
        let redux = try fixture()
        try await redux.activate()
        let selection = root.appendingPathComponent(ReduxModelStore.selectionFileName)
        let original = try Data(contentsOf: selection)
        let partial = try fixture(publish: false, model: .v3)
        do {
            try await partial.activate()
            XCTFail("Incomplete model must not activate")
        } catch ReduxModelError.notInstalled {}
        XCTAssertEqual(try Data(contentsOf: selection), original)
        let corrupt = try fixture(model: .v3)
        try Data("altered-fixture".utf8).write(to: corrupt.revisionDirectory.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
        do {
            try await corrupt.activate()
            XCTFail("Corrupt model must not activate")
        } catch ReduxModelError.integrityFailure {}
        XCTAssertEqual(try Data(contentsOf: selection), original)
    }

    func testInvalidSelectionFailsClosed() throws {
        let file = root.appendingPathComponent(ReduxModelStore.selectionFileName)
        let invalid = [
            Data("{\"schemaVersion\":1,\"model\":\"other\"}".utf8),
            Data("{\"schemaVersion\":2,\"model\":\"v3\"}".utf8),
            Data("{}".utf8), Data(repeating: 32, count: 1_025)
        ]
        for data in invalid {
            try data.write(to: file, options: .atomic)
            XCTAssertThrowsError(try ReduxModelStore.selectedModel(root: root))
        }
    }

    func testSelectionSymlinkIsNeverReadOrOverwritten() async throws {
        let v3 = try fixture(model: .v3)
        let target = root.appendingPathComponent("preserved-selection.json")
        let original = Data("{\"schemaVersion\":1,\"model\":\"redux\"}".utf8)
        try original.write(to: target)
        let selection = root.appendingPathComponent(ReduxModelStore.selectionFileName)
        try FileManager.default.createSymbolicLink(at: selection, withDestinationURL: target)
        XCTAssertThrowsError(try ReduxModelStore.selectedModel(root: root))
        do {
            try await v3.activate()
            XCTFail("A symlinked selection must not be overwritten")
        } catch ReduxModelError.invalidSelection {}
        XCTAssertEqual(try Data(contentsOf: target), original)
        try FileManager.default.removeItem(at: target)
        XCTAssertThrowsError(try ReduxModelStore.selectedModel(root: root), "A dangling symlink is not an absent preference")
    }

    func testCancelledActivationPreservesDefault() async throws {
        let v3 = try fixture(model: .v3)
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await v3.activate()
        }
        do {
            try await operation.value
            XCTFail("Cancelled verification must not activate")
        } catch is CancellationError {}
        XCTAssertEqual(try ReduxModelStore.selectedModel(root: root), .redux)
    }

    func testManifestCannotMixModelIdentityAndRepository() throws {
        let good = try fixture().manifest
        for (id, repository) in [(KeyboardSpeechModel.v3.modelID, KeyboardSpeechModel.redux.repository),
                                 ("unknown-model", KeyboardSpeechModel.redux.repository),
                                 (KeyboardSpeechModel.redux.modelID, "untrusted/model")] {
            let invalid = ReduxModelManifest(schemaVersion: good.schemaVersion, id: id, repository: repository,
                revision: good.revision, license: good.license, attribution: good.attribution, files: good.files)
            XCTAssertThrowsError(try invalid.validate())
        }
    }

    private func fixture(publish: Bool = true, model: KeyboardSpeechModel = .redux,
                         bytes: Data = Data("initial-fixture".utf8)) throws -> ReduxModelStore {
        let file = ReduxModelManifest.File(path: "Encoder.mlmodelc/weights/weight.bin", size: Int64(bytes.count),
                                          sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        let store = try ReduxModelStore(root: root, manifest: manifest(files: [file], model: model))
        let destination = store.revisionDirectory.appendingPathComponent(file.path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: destination)
        if publish {
            try store.readyMarkerData().write(to: store.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName))
        }
        return store
    }

    private func manifest(files: [ReduxModelManifest.File], attribution: String = "Synthetic test fixture",
                          model: KeyboardSpeechModel = .redux) -> ReduxModelManifest {
        .init(schemaVersion: 1, id: model.modelID, repository: model.repository,
              revision: String(repeating: "a", count: 40), license: "CC-BY-4.0", attribution: attribution, files: files)
    }
}
