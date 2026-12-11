import Foundation

enum LocalModelInstallerTests {
    static func run() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("test-model")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("weight.bin")
        try! Data("abc".utf8).write(to: file)
        let model = LocalModelDescriptor(name: "Synthetic", folder: "test-model", repository: "test/test",
            revision: String(repeating: "a", count: 40), files: [
                .init(path: "weight.bin", size: 3, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")])
        let installer = LocalModelInstaller(root: root)
        let valid = try? await installer.verify(model)
        TestSupport.expect(valid != nil, "Accept exact synthetic model checksum")
        try! Data("abd".utf8).write(to: file)
        let corrupt = try? await installer.verify(model)
        TestSupport.expect(corrupt == nil, "Reject same-size corruption")
        let corruptCode = await errorCode { try await installer.verify(model) }
        TestSupport.expect(corruptCode == .integrityMismatch, "Same-size corruption has a safe integrity reason")
        try! Data("ab".utf8).write(to: file)
        let truncatedCode = await errorCode { try await installer.verify(model) }
        TestSupport.expect(truncatedCode == .fileMissingOrIncomplete, "Truncated model files have a safe incomplete reason")
        try! FileManager.default.removeItem(at: file)
        let missingCode = await errorCode { try await installer.verify(model) }
        TestSupport.expect(missingCode == .fileMissingOrIncomplete, "Missing model files map Foundation errors to a safe reason")
        try! Data("abd".utf8).write(to: file)
        let failedInstaller = LocalModelInstaller(root: root, download: { url in
            let temporary = root.appendingPathComponent(UUID().uuidString)
            try Data("bad".utf8).write(to: temporary)
            return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let failedInstall = try? await failedInstaller.install(model) { _, _ in }
        TestSupport.expect(failedInstall == nil && (try? String(contentsOf: file, encoding: .utf8)) == "abd", "Failed verification preserves existing model")
        let cancelledInstaller = LocalModelInstaller(root: root, download: { _ in throw CancellationError() })
        var cancelledInstall = false
        do { _ = try await cancelledInstaller.install(model) { _, _ in } }
        catch is CancellationError { cancelledInstall = true }
        catch { }
        TestSupport.expect(cancelledInstall && (try? String(contentsOf: file, encoding: .utf8)) == "abd", "Cancelled downloads retain cancellation and preserve existing model")
        let successfulInstaller = LocalModelInstaller(root: root, download: { url in
            let temporary = root.appendingPathComponent(UUID().uuidString)
            try Data("abc".utf8).write(to: temporary)
            return (temporary, HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: nil)!)
        })
        let installed = try? await successfulInstaller.install(model) { _, _ in }
        TestSupport.expect(installed != nil && (try? String(contentsOf: file, encoding: .utf8)) == "abc", "A resumed download replaces the model only after full size and checksum verification")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        TestSupport.expect(!leftovers.contains(where: { $0.hasPrefix(".download-") }), "Download staging folders are cleaned up")
        let unsafe = LocalModelDescriptor(name: "Invalid", folder: "../escape", repository: "test/test",
            revision: model.revision, files: model.files)
        let escaped = try? await installer.verify(unsafe)
        TestSupport.expect(escaped == nil, "Reject path traversal in manifests")
        let unsafeCode = await errorCode { try await installer.verify(unsafe) }
        TestSupport.expect(unsafeCode == .invalidManifest, "Invalid manifests have a safe reason")
        try! FileManager.default.removeItem(at: file)
        let outside = root.appendingPathComponent("outside.bin")
        try! Data("abc".utf8).write(to: outside)
        try! FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        let linked = try? await installer.verify(model)
        TestSupport.expect(linked == nil, "Reject model files linked outside their folder")
        let linkedCode = await errorCode { try await installer.verify(model) }
        TestSupport.expect(linkedCode == .modelPathInvalid, "Escaping model links have a safe path reason")

        let largeFolder = root.appendingPathComponent("multi-buffer-model")
        try! FileManager.default.createDirectory(at: largeFolder, withIntermediateDirectories: true)
        let largeFile = largeFolder.appendingPathComponent("weight.bin")
        // Cross two complete read buffers and a partial final buffer. This is
        // invented data, not model weights or any recorded user content.
        try! Data(repeating: 0x61, count: 2 * 1_048_576 + 17).write(to: largeFile)
        let large = LocalModelDescriptor(name: "Synthetic multi-buffer", folder: "multi-buffer-model", repository: "test/test",
            revision: String(repeating: "b", count: 40), files: [
                .init(path: "weight.bin", size: 2 * 1_048_576 + 17,
                      sha256: "c2273a45bd6d19d2714b8279b1fd1123bb746e7f7f6331085fb6ecaa30164546")])
        let multiBuffer = try? await installer.verify(large)
        TestSupport.expect(multiBuffer != nil, "Per-buffer autorelease preserves the full multi-buffer checksum")
        let cancelledVerification = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await installer.verify(large)
        }
        var retainedCancellation = false
        do { _ = try await cancelledVerification.value }
        catch is CancellationError { retainedCancellation = true }
        catch { }
        TestSupport.expect(retainedCancellation, "Verification does not convert cancellation into a file error")
    }

    private static func errorCode(_ operation: () async throws -> URL) async -> LocalModelInstaller.ModelError.Code? {
        do { _ = try await operation(); return nil }
        catch let error as LocalModelInstaller.ModelError { return error.code }
        catch { return nil }
    }
}
