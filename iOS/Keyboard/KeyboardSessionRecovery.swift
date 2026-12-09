/// Pure recovery transitions shared by the keyboard and its regression tests.
/// Model release remains asynchronous in the controller; a completed transcript
/// belongs to the insertion session, not to the model's lifetime.
enum KeyboardSessionRecovery {
    enum Phase: Equatable {
        case idle, preparing, ready, starting, recording, stopping, transcribing, result, releasing
    }

    enum MemoryAction: Equatable {
        case unchanged
        case unloadKeepingStatus
        case unloadIdleModel
        case preserveResult
        case interruptPreparation
        case interruptDictation

        var preservesResult: Bool { self == .preserveResult }

        var message: String? {
            switch self {
            case .unchanged, .unloadKeepingStatus: return nil
            case .unloadIdleModel:
                return "Speech model paused to free memory. Tap Prepare for another dictation."
            case .preserveResult:
                return "Result ready · tap Insert. Speech model paused to free memory."
            case .interruptPreparation:
                return "Model preparation stopped because memory is low. Tap Prepare to retry."
            case .interruptDictation:
                return "Dictation interrupted because memory is low. Audio discarded. Tap Prepare to retry."
            }
        }
    }

    static func memoryAction(phase: Phase, hasModel: Bool, releasePending: Bool) -> MemoryAction {
        // A repeated warning must not replace a useful error or discard a result
        // while the existing release is already doing all the available work.
        guard !releasePending else { return .unchanged }
        switch phase {
        case .preparing: return .interruptPreparation
        case .starting, .recording, .stopping, .transcribing: return .interruptDictation
        case .ready: return hasModel ? .unloadIdleModel : .unchanged
        case .result: return hasModel ? .preserveResult : .unchanged
        case .idle: return hasModel ? .unloadKeepingStatus : .unchanged
        case .releasing: return .unchanged
        }
    }

    static func endSession(
        insertion: inout TranscriptInsertionGuard,
        preservingResult: Bool,
        prepared: Bool,
        releasePending: Bool
    ) -> Phase {
        if preservingResult { return .result }
        insertion.cancel()
        return phaseAfterInsertion(prepared: prepared, releasePending: releasePending)
    }

    static func phaseAfterInsertion(prepared: Bool, releasePending: Bool) -> Phase {
        if releasePending { return .releasing }
        return prepared ? .ready : .idle
    }

    static func phaseAfterModelRelease(_ phase: Phase) -> Phase {
        // Insert can be tapped while release is pending. Inspect current state
        // instead of restoring the result phase captured when release began.
        phase == .result ? .result : .idle
    }

    static func canPrepare(phase: Phase, releasePending: Bool) -> Bool {
        !releasePending && (phase == .idle || phase == .ready)
    }
}
