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

    private func fixture(publish: Bool = true) throws -> ReduxModelStore {
        let bytes = Data("initial-fixture".utf8)
        let file = ReduxModelManifest.File(path: "Encoder.mlmodelc/weights/weight.bin", size: Int64(bytes.count),
                                          sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        let store = try ReduxModelStore(root: root, manifest: manifest(files: [file]))
        let destination = store.revisionDirectory.appendingPathComponent(file.path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: destination)
        if publish {
            try store.readyMarkerData().write(to: store.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName))
        }
        return store
    }

    private func manifest(files: [ReduxModelManifest.File], attribution: String = "Synthetic test fixture") -> ReduxModelManifest {
        .init(schemaVersion: 1, id: "parakeet-redux-coreml", repository: "FluidInference/parakeet-redux-coreml",
              revision: String(repeating: "a", count: 40), license: "CC-BY-4.0", attribution: attribution, files: files)
    }
}
