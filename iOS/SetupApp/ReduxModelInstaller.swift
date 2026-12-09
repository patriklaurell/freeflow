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
    private let store: ReduxModelStore
    private let injectedDownload: Download?
    private var installing = false

    init(store: ReduxModelStore, download: Download? = nil) {
        self.store = store
        self.injectedDownload = download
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
        // A published revision is immutable. Never replace files an extension might have open.
        if FileManager.default.fileExists(atPath: store.revisionDirectory.path) {
            return try await store.verifyLocalModel()
        }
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
                (temporary, response) = try await session.download(from: url, delegate: delegate)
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
        // Both paths are in the same container: publish the complete tree with one rename.
        // Existing revisions are never removed or overwritten, including after cancellation.
        try FileManager.default.moveItem(at: staging, to: store.revisionDirectory)
        return try store.installedDirectory()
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

private final class DownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedBytes: Int64
    private let update: @Sendable (Int64) -> Void

    init(expectedBytes: Int64, update: @escaping @Sendable (Int64) -> Void) {
        self.expectedBytes = expectedBytes
        self.update = update
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > expectedBytes {
            downloadTask.cancel()
            return
        }
        update(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}
