import Foundation

protocol TranscriptCleanupService: Sendable {
    func clean(_ transcript: String, vocabulary: [String]) async throws -> String
}

#if FREEFLOW_LOCAL
import LocalCleanup
import os

struct LocalQwenCleanupService: TranscriptCleanupService {
    private static let engine = QwenCleanup(directory: LocalModelInstaller.root
        .appendingPathComponent(LocalModelCatalog.qwen.folder, isDirectory: true))
    private static let logger = Logger(subsystem: "com.zachlatta.freeflow.local", category: "LocalCleanup")

    func clean(_ transcript: String, vocabulary: [String]) async throws -> String {
        let attempt = UUID()
        let started = ContinuousClock.now
        func event(_ outcome: CleanupDiagnosticEvent.Outcome, failure: CleanupFailure? = nil) -> String {
            let elapsed = started.duration(to: .now).components
            let milliseconds = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
            return CleanupDiagnosticEvent(attempt: attempt, outcome: outcome,
                elapsedMilliseconds: milliseconds, failure: failure).message
        }
        Self.logger.notice("\(event(.started), privacy: .public)")
        do {
            try Task.checkCancellation()
            do {
                _ = try await LocalModelInstaller.shared.verifyForInference(LocalModelCatalog.qwen)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                let reason: CleanupFailure.Reason
                if let verification = error as? LocalModelInstaller.ModelError {
                    switch verification.code {
                    case .invalidManifest: reason = .modelManifestInvalid
                    case .modelPathInvalid: reason = .modelPathInvalid
                    case .fileMissingOrIncomplete: reason = .modelFilesMissingOrIncomplete
                    case .integrityMismatch: reason = .modelIntegrityMismatch
                    case .downloadFailed, .installBusy: reason = .modelVerificationFailed
                    }
                } else {
                    reason = .modelVerificationFailed
                }
                throw CleanupFailure(stage: .modelVerification, reason: reason)
            }
            let result = try await Self.engine.clean(transcript, vocabulary: vocabulary)
            try Task.checkCancellation()
            Self.logger.notice("\(event(.succeeded), privacy: .public)")
            return result
        } catch {
            if error is CancellationError || Task.isCancelled {
                Self.logger.notice("\(event(.cancelled), privacy: .public)")
                throw CancellationError()
            }
            let failure = error as? CleanupFailure
                ?? CleanupFailure(stage: .generation, reason: .generationFailed)
            Self.logger.error("\(event(.failed, failure: failure), privacy: .public)")
            throw failure
        }
    }
}
#endif
