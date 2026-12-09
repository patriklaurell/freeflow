import CryptoKit
import Foundation

/// The manifest is a bundled trust anchor, shared by the setup app and keyboard.
/// This file deliberately contains no networking or inference dependency.
struct ReduxModelManifest: Codable, Equatable, Sendable {
    struct File: Codable, Equatable, Sendable {
        let path: String
        let size: Int64
        let sha256: String
    }

    let schemaVersion: Int
    let id: String
    let repository: String
    let revision: String
    let license: String
    let attribution: String
    let files: [File]

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    static func load(bundle: Bundle = .main) throws -> Self {
        guard let url = bundle.url(forResource: "ReduxModelManifest", withExtension: "json") else {
            throw ReduxModelError.manifestMissing
        }
        guard let data = try? Data(contentsOf: url) else { throw ReduxModelError.invalidManifest }
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 1_000_000,
              let manifest = try? JSONDecoder().decode(Self.self, from: data) else {
            throw ReduxModelError.invalidManifest
        }
        try manifest.validate()
        return manifest
    }

    func validate() throws {
        func hexadecimal(_ value: String, count: Int) -> Bool {
            value.count == count && value.allSatisfy { "0123456789abcdef".contains($0) }
        }
        guard schemaVersion == 1, id == "parakeet-redux-coreml",
              repository == "FluidInference/parakeet-redux-coreml",
              hexadecimal(revision, count: 40), !files.isEmpty, files.count <= 100,
              Set(files.map(\.path)).count == files.count else {
            throw ReduxModelError.invalidManifest
        }
        for file in files {
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  file.path.allSatisfy({ "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._/".contains($0) }),
                  file.path != ReduxModelStore.readyFileName,
                  file.size > 0, file.size <= 1_000_000_000,
                  hexadecimal(file.sha256, count: 64) else {
                throw ReduxModelError.invalidManifest
            }
        }
        guard totalBytes <= 2_000_000_000 else { throw ReduxModelError.invalidManifest }
    }

    var fingerprint: String {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
        }
    }
}

enum ReduxModelError: LocalizedError {
    case appGroupUnavailable
    case manifestMissing
    case invalidManifest
    case notInstalled
    case integrityFailure
    case installationInProgress
    case downloadFailed

    var errorDescription: String? {
        switch self {
        case .appGroupUnavailable:
            return "Shared model storage is unavailable. Check the App Group signing configuration and keyboard Full Access."
        case .manifestMissing:
            return "The bundled model manifest is missing. Reinstall a complete build of FreeFlow."
        case .invalidManifest:
            return "The bundled model manifest is invalid. Install a complete build of FreeFlow."
        case .notInstalled:
            return "Open FreeFlow and download the Parakeet Redux model first."
        case .integrityFailure:
            return "The local model failed its integrity check. FreeFlow will not load it. Reinstall the app and download the model again."
        case .installationInProgress:
            return "A model download is already in progress."
        case .downloadFailed:
            return "The model download could not be completed. Check the connection and available storage, then retry."
        }
    }
}

struct ReduxModelStore: Sendable {
    static let readyFileName = ".freeflow-ready.json"
    let root: URL
    let manifest: ReduxModelManifest

    init(root: URL, manifest: ReduxModelManifest) throws {
        try manifest.validate()
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.manifest = manifest
    }

    static func current(bundle: Bundle = .main) throws -> Self {
        guard let group = bundle.object(forInfoDictionaryKey: "FreeFlowAppGroup") as? String,
              group.hasPrefix("group."), !group.contains("$("),
              let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw ReduxModelError.appGroupUnavailable
        }
        return try Self(root: root, manifest: ReduxModelManifest.load(bundle: bundle))
    }

    var modelsRoot: URL { root.appendingPathComponent("Models/ParakeetRedux", isDirectory: true) }
    var revisionDirectory: URL { modelsRoot.appendingPathComponent(manifest.revision, isDirectory: true) }

    /// The app checks the existing ancestors before it creates staging directories.
    func validateStorageLocation() throws {
        var cursor = root
        for component in ["Models", "ParakeetRedux"] {
            cursor.appendPathComponent(component, isDirectory: true)
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: cursor.path)
                guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                    throw ReduxModelError.integrityFailure
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return
            }
        }
    }

    /// Resolves only a completed installation. Inference callers must additionally
    /// call verifyLocalModel before loading a new engine; the ready marker is not a hash cache.
    static func modelDirectory(bundle: Bundle = .main) throws -> URL {
        try current(bundle: bundle).installedDirectory()
    }

    static func verifyLocalModel(bundle: Bundle = .main) async throws -> URL {
        try await current(bundle: bundle).verifyLocalModel()
    }

    func installedDirectory() throws -> URL {
        let directory = revisionDirectory
        guard FileManager.default.fileExists(atPath: directory.path) else { throw ReduxModelError.notInstalled }
        try rejectSymlinks(to: directory, relativeTo: root)
        let markerURL = directory.appendingPathComponent(Self.readyFileName)
        guard FileManager.default.fileExists(atPath: markerURL.path) else { throw ReduxModelError.notInstalled }
        try rejectSymlinks(to: markerURL, relativeTo: root)
        guard let size = try? markerURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              size.isRegularFile == true, let bytes = size.fileSize, bytes < 4_096,
              let data = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(ReadyMarker.self, from: data),
              marker.schemaVersion == 1, marker.revision == manifest.revision,
              marker.manifestFingerprint == (try manifest.fingerprint) else {
            throw ReduxModelError.notInstalled
        }
        return directory
    }

    /// Hashing runs away from the UI thread and cancellation propagates to the worker.
    func verifyLocalModel() async throws -> URL {
        let worker = Task.detached(priority: .utility) {
            do {
                try Task.checkCancellation()
                let directory = try installedDirectory()
                try verifyFiles(in: directory)
                return directory
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ReduxModelError {
                throw error
            } catch {
                throw ReduxModelError.integrityFailure
            }
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    func verifyFiles(in directory: URL) throws {
        try manifest.validate()
        try rejectSymlinks(to: directory, relativeTo: root)
        for file in manifest.files {
            try Task.checkCancellation()
            try verify(file, at: directory.appendingPathComponent(file.path))
        }
    }

    func verify(_ file: ReduxModelManifest.File, at url: URL) throws {
        try rejectSymlinks(to: url, relativeTo: root)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, values.fileSize.map(Int64.init) == file.size else {
            throw ReduxModelError.integrityFailure
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        var total: Int64 = 0
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            total += Int64(data.count)
            guard total <= file.size else { throw ReduxModelError.integrityFailure }
            digest.update(data: data)
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == file.size, actual == file.sha256 else { throw ReduxModelError.integrityFailure }
    }

    func readyMarkerData() throws -> Data {
        let marker = ReadyMarker(schemaVersion: 1, revision: manifest.revision,
                                 manifestFingerprint: try manifest.fingerprint)
        return try JSONEncoder().encode(marker)
    }

    /// Reject every symlink component, including parent directories inside the App Group.
    /// A valid model hash must never authorize following an arbitrary shared-container link.
    private func rejectSymlinks(to url: URL, relativeTo base: URL) throws {
        let path = url.standardizedFileURL.path
        let prefix = base.standardizedFileURL.path + "/"
        guard path.hasPrefix(prefix) else { throw ReduxModelError.integrityFailure }
        var cursor = base
        for component in path.dropFirst(prefix.count).split(separator: "/") {
            cursor.appendPathComponent(String(component))
            let attributes = try FileManager.default.attributesOfItem(atPath: cursor.path)
            guard attributes[.type] as? FileAttributeType != .typeSymbolicLink else {
                throw ReduxModelError.integrityFailure
            }
        }
    }

    private struct ReadyMarker: Codable {
        let schemaVersion: Int
        let revision: String
        let manifestFingerprint: String
    }
}
