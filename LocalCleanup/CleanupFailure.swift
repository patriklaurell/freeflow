import Foundation

/// Only fixed diagnostic codes cross the cleanup boundary. Never attach model output,
/// transcript text, prompts, paths, or an underlying error's description to this type.
public struct CleanupFailure: LocalizedError, Equatable, Sendable {
    public enum Stage: String, Sendable {
        case inputValidation = "input_validation"
        case modelVerification = "model_verification"
        case modelLoading = "model_loading"
        case generation
        case outputValidation = "output_validation"
    }

    public enum Reason: String, Sendable {
        case emptyInput = "empty_input"
        case inputTooLong = "input_too_long"
        case responseTooLarge = "response_too_large"
        case invalidJSON = "invalid_json"
        case invalidSchema = "invalid_schema"
        case emptyOutput = "empty_output"
        case outputTooLong = "output_too_long"
        case negationChanged = "negation_changed"
        case numbersChanged = "numbers_changed"
        case excessiveEdits = "excessive_edits"
        case unexpectedQuotation = "unexpected_quotation"
        case engineBusy = "engine_busy"
        case gpuUnavailable = "gpu_unavailable"
        case modelManifestInvalid = "model_manifest_invalid"
        case modelPathInvalid = "model_path_invalid"
        case modelFilesMissingOrIncomplete = "model_files_missing_or_incomplete"
        case modelIntegrityMismatch = "model_integrity_mismatch"
        case modelVerificationFailed = "model_verification_failed"
        case modelLoadFailed = "model_load_failed"
        case generationFailed = "generation_failed"
        case cancelled
    }

    public let stage: Stage
    public let reason: Reason

    public init(stage: Stage, reason: Reason) {
        self.stage = stage
        self.reason = reason
    }

    public var userFacingReason: String {
        switch reason {
        case .emptyInput: return "The transcript was empty"
        case .inputTooLong: return "The transcript exceeds the cleanup length limit"
        case .responseTooLarge: return "The cleanup response was too large"
        case .invalidJSON: return "The model returned invalid JSON"
        case .invalidSchema: return "The model returned the wrong response format"
        case .emptyOutput: return "The model returned no text"
        case .outputTooLong: return "The model expanded the transcript too much"
        case .negationChanged: return "The model changed a negation"
        case .numbersChanged: return "The model changed a number or its formatting"
        case .excessiveEdits: return "The model changed too much of the wording"
        case .unexpectedQuotation: return "The model added quotation marks around the transcript"
        case .engineBusy: return "The cleanup model was already processing a request"
        case .gpuUnavailable: return "The Metal GPU was unavailable"
        case .modelManifestInvalid: return "The model manifest was invalid"
        case .modelPathInvalid: return "The model files were outside the expected folder"
        case .modelFilesMissingOrIncomplete: return "Model files were missing, unreadable, or incomplete"
        case .modelIntegrityMismatch: return "Model files failed the integrity check"
        case .modelVerificationFailed: return "Model verification failed"
        case .modelLoadFailed: return "The cleanup model could not be loaded"
        case .generationFailed: return "The cleanup model could not generate a response"
        case .cancelled: return "Cleanup was cancelled"
        }
    }

    public var errorDescription: String? { userFacingReason }
}

/// Content-free unified-log payload. Its API deliberately accepts no free-text fields.
public struct CleanupDiagnosticEvent: Sendable {
    public enum Outcome: String, Sendable {
        case started, succeeded, failed, cancelled
    }

    public let attempt: UUID
    public let outcome: Outcome
    public let elapsedMilliseconds: Int
    public let failure: CleanupFailure?

    public init(attempt: UUID, outcome: Outcome, elapsedMilliseconds: Int,
                failure: CleanupFailure? = nil) {
        self.attempt = attempt
        self.outcome = outcome
        self.elapsedMilliseconds = max(0, elapsedMilliseconds)
        self.failure = failure
    }

    public var message: String {
        "cleanup outcome=\(outcome.rawValue) attempt=\(attempt.uuidString) model=qwen3.5-4b-4bit elapsed_ms=\(elapsedMilliseconds) stage=\(failure?.stage.rawValue ?? "none") reason=\(failure?.reason.rawValue ?? "none")"
    }
}
