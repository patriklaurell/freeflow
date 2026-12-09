import Foundation

struct ReduxModelInstallProgress: Sendable {
    enum Phase: Sendable { case downloading, verifying, finishing }
    let completedBytes: Int64
    let totalBytes: Int64
    let phase: Phase

    var fraction: Double { min(1, Double(completedBytes) / Double(max(1, totalBytes))) }
}

/// Linked into the containing app only. The keyboard never downloads a model.
actor ReduxModelInstaller {
    typealias Download = @Sendable (URL, @escaping @Sendable (Int64) -> Void) async throws -> (URL, URLResponse)
    typealias PublishSnapshot = @Sendable (URL, URL) throws -> Void
    private let store: ReduxModelStore
    private let injectedDownload: Download?
    private let injectedPublish: PublishSnapshot?
    private var installing = false

    init(store: ReduxModelStore, publishSnapshot: PublishSnapshot? = nil, download: Download? = nil) {
        self.store = store
        self.injectedDownload = download
        self.injectedPublish = publishSnapshot
    }

    func install(progress: @escaping @Sendable (ReduxModelInstallProgress) -> Void) async throws -> URL {
        guard !installing else { throw ReduxModelError.installationInProgress }
        installing = true
        defer { installing = false }

        try Task.checkCancellation()
        try store.validateStorageLocation()
        try FileManager.default.createDirectory(at: store.modelsRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try removeAbandonedStaging()
        let existing = try inspectRevision()
        // Even an invalid marker might belong to a previously published model.
        // Only a directory with no marker at all is eligible for recovery.
        if case .marked = existing {
            return try await store.verifyLocalModel()
        }
        if case .markerless = existing { try requireEmptyQuarantineSlot() }
        var excluded = store.modelsRoot
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        let staging = store.modelsRoot.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 3_600
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var completed: Int64 = 0

        for file in store.manifest.files {
            try Task.checkCancellation()
            let base = completed
            let total = store.manifest.totalBytes
            progress(.init(completedBytes: base, totalBytes: total, phase: .downloading))
            let url = URL(string: "https://huggingface.co/\(store.manifest.repository)/resolve/\(store.manifest.revision)/\(file.path)")!
            let update: @Sendable (Int64) -> Void = { bytes in
                progress(.init(completedBytes: base + bytes, totalBytes: total, phase: .downloading))
            }
            let temporary: URL
            let response: URLResponse
            if let download = injectedDownload {
                (temporary, response) = try await download(url, update)
            } else {
                let delegate = DownloadProgress(expectedBytes: file.size, update: update)
                do {
                    (temporary, response) = try await session.download(from: url, delegate: delegate)
                } catch {
                    try Task.checkCancellation()
                    // URLSession reports delegate-initiated size rejection as
                    // cancellation. It is an integrity failure, not user cancel.
                    try delegate.checkSizeLimit()
                    throw error
                }
            }
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  response.url?.scheme == "https" else { throw ReduxModelError.downloadFailed }

            let destination = staging.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.moveItem(at: temporary, to: destination)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                 ofItemAtPath: destination.path)
            #endif
            progress(.init(completedBytes: base + file.size, totalBytes: total, phase: .verifying))
            try store.verify(file, at: destination)
            completed += file.size
        }

        try Task.checkCancellation()
        progress(.init(completedBytes: completed, totalBytes: store.manifest.totalBytes, phase: .finishing))
        try store.readyMarkerData().write(to: staging.appendingPathComponent(ReduxModelStore.readyFileName), options: .atomic)
        try Task.checkCancellation()
        try publish(staging, replacing: existing)
        return try store.installedDirectory()
    }

    private struct DirectoryIdentity: Equatable {
        let volume: UInt64
        let inode: UInt64

        init(attributes: [FileAttributeKey: Any]) throws {
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  let volume = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber else {
                throw ReduxModelError.integrityFailure
            }
            self.volume = volume.uint64Value
            self.inode = inode.uint64Value
        }
    }

    private enum ExistingRevision: Equatable {
        case missing
        case markerless(DirectoryIdentity)
        case marked
    }

    /// Retain at most one incomplete tree for this revision. This name is not
    /// a staging name: ordinary staging cleanup must never delete it.
    private var quarantine: URL {
        store.modelsRoot.appendingPathComponent(".incomplete-\(store.manifest.revision)", isDirectory: true)
    }

    private func attributesIfPresent(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do {
            // Unlike fileExists, attributes identifies a dangling symlink.
            return try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func inspectRevision() throws -> ExistingRevision {
        try store.validateStorageLocation()
        guard let attributes = try attributesIfPresent(store.revisionDirectory) else { return .missing }
        let identity = try DirectoryIdentity(attributes: attributes)
        let marker = store.revisionDirectory.appendingPathComponent(ReduxModelStore.readyFileName)
        if let markerAttributes = try attributesIfPresent(marker) {
            guard markerAttributes[.type] as? FileAttributeType != .typeSymbolicLink else {
                throw ReduxModelError.integrityFailure
            }
            return .marked
        }
        return .markerless(identity)
    }

    private func requireEmptyQuarantineSlot() throws {
        guard try attributesIfPresent(quarantine) == nil else { throw ReduxModelError.integrityFailure }
    }

    private func publish(_ staging: URL, replacing original: ExistingRevision) throws {
        // Verify the same directory identity and marker absence again after the
        // network work. A newly published or replaced tree must not be moved.
        guard try inspectRevision() == original else { throw ReduxModelError.integrityFailure }
        switch original {
        case .marked:
            throw ReduxModelError.integrityFailure
        case .missing:
            try moveSnapshot(staging)
        case .markerless(let identity):
            try requireEmptyQuarantineSlot()
            try FileManager.default.moveItem(at: store.revisionDirectory, to: quarantine)
            do {
                // There is no suspension or cancellation point between these
                // moves. On failure, restore the exact original tree if safe.
                try moveSnapshot(staging)
            } catch {
                if try attributesIfPresent(store.revisionDirectory) == nil,
                   let attributes = try attributesIfPresent(quarantine),
                   try DirectoryIdentity(attributes: attributes) == identity {
                    try FileManager.default.moveItem(at: quarantine, to: store.revisionDirectory)
                }
                throw error
            }
        }
    }

    private func moveSnapshot(_ staging: URL) throws {
        if let publish = injectedPublish {
            try publish(staging, store.revisionDirectory)
        } else {
            // FileManager refuses to overwrite a destination that appeared
            // after the final check.
            try FileManager.default.moveItem(at: staging, to: store.revisionDirectory)
        }
    }

    /// Runs only on an explicit installation request. The containing app has one
    /// setup scene and one active operation; the keyboard never writes this tree.
    private func removeAbandonedStaging() throws {
        let children = try FileManager.default.contentsOfDirectory(at: store.modelsRoot,
                                                                   includingPropertiesForKeys: nil)
        for child in children {
            try Task.checkCancellation()
            let name = child.lastPathComponent
            guard name.hasPrefix(".staging-"), UUID(uuidString: String(name.dropFirst(".staging-".count))) != nil else {
                continue
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: child.path)
            // Never follow a staging-shaped symlink or remove a published revision.
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { continue }
            try FileManager.default.removeItem(at: child)
        }
    }
}

final class DownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedBytes: Int64
    private let update: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var exceededSizeLimit = false

    init(expectedBytes: Int64, update: @escaping @Sendable (Int64) -> Void) {
        self.expectedBytes = expectedBytes
        self.update = update
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > expectedBytes {
            lock.lock()
            exceededSizeLimit = true
            lock.unlock()
            downloadTask.cancel()
            return
        }
        update(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}

    func checkSizeLimit() throws {
        lock.lock()
        let exceeded = exceededSizeLimit
        lock.unlock()
        if exceeded { throw ReduxModelError.integrityFailure }
    }
}
