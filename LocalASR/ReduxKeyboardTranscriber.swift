@preconcurrency import CoreML
import FluidAudio
import Foundation

/// A local-only Parakeet session for keyboard recordings up to five minutes.
/// Audio must be mono Float32 at 16 kHz. The language hint filters the writing
/// script; it does not force recognition of a particular spoken language.
public actor ReduxKeyboardTranscriber {
    public static let sampleRate = 16_000
    public static let maximumAudioSeconds = 300
    public static let maximumSampleCount = sampleRate * maximumAudioSeconds

    // Keep long recordings on one inference worker. The optional seam-repair
    // pass eagerly copies many probe windows even with a single worker, so it
    // is disabled for the keyboard's memory-constrained profile.
    static let inferenceConfiguration = ASRConfig(
        sampleRate: sampleRate,
        parallelChunkConcurrency: 1,
        melChunkContext: false,
        dualDecodeArbitration: false,
        seamGapRepair: false
    )

    public enum ModelVersion: Sendable, Equatable {
        case redux
        case v3

        fileprivate var fluidAudioVersion: AsrModelVersion {
            switch self {
            case .redux: return .redux
            case .v3: return .v3
            }
        }
    }

    public enum Failure: LocalizedError, Equatable {
        case busy
        case emptyAudio
        case invalidAudio
        case recordingTooLong
        case unsupportedLanguage
        case modelUnavailable
        case transcriptionFailed

        public var errorDescription: String? {
            switch self {
            case .busy: return "The speech model is still finishing another operation. Try again."
            case .emptyAudio: return "No audio was recorded."
            case .invalidAudio: return "The recording contains invalid audio samples."
            case .recordingTooLong: return "This keyboard supports recordings up to 5 minutes."
            case .unsupportedLanguage: return "Choose automatic, English, or Swedish transcription."
            case .modelUnavailable: return "The local speech model could not load. Check its download in FreeFlow."
            case .transcriptionFailed: return "The speech model could not transcribe this recording. Try again."
            }
        }
    }

    private struct Outcome: Sendable {
        let session: any ReduxKeyboardSession
        let text: String?
    }

    private struct Operation {
        let generation: UInt64
        let task: Task<Outcome, Error>
    }

    private let modelDirectory: URL
    private let modelVersion: ModelVersion
    private let makeSession: @Sendable (URL, AsrModelVersion) async throws -> any ReduxKeyboardSession
    private var session: (any ReduxKeyboardSession)?
    private var activeOperation: Operation?
    private var unloading: Task<Void, Never>?
    private var generation: UInt64 = 0

    public init(modelDirectory: URL, version: ModelVersion = .redux) {
        self.modelDirectory = modelDirectory
        modelVersion = version
        makeSession = { directory, version in
            try FluidReduxKeyboardSession(directory: directory, version: version)
        }
        // FluidAudio's debug traces may contain decoded text.
        AppLogger.minimumLevel = .fault
        AppLogger.mirrorsToConsole = false
    }

    /// Injectable only inside the module's tests; no model assets are needed.
    init(
        modelDirectory: URL,
        version: ModelVersion = .redux,
        makeSession: @escaping @Sendable (URL, AsrModelVersion) async throws -> any ReduxKeyboardSession
    ) {
        self.modelDirectory = modelDirectory
        modelVersion = version
        self.makeSession = makeSession
    }

    public func prepare() async throws {
        try Task.checkCancellation()
        guard unloading == nil, activeOperation == nil else { throw Failure.busy }
        guard session == nil else { return }
        _ = try await perform(samples: nil, language: nil)
    }

    public func transcribe(samples: [Float], language: String? = nil) async throws -> String {
        try Task.checkCancellation()
        guard !samples.isEmpty else { throw Failure.emptyAudio }
        guard samples.count <= Self.maximumSampleCount else { throw Failure.recordingTooLong }
        guard samples.allSatisfy(\.isFinite) else { throw Failure.invalidAudio }
        guard language == nil || language == "en" || language == "sv" else {
            throw Failure.unsupportedLanguage
        }
        return try await perform(samples: samples, language: language) ?? ""
    }

    /// Cancels work and waits for the current Core ML operation to release its
    /// references. Cancellation cannot interrupt a synchronous Core ML load.
    public func unload() async {
        if let unloading {
            await unloading.value
            return
        }
        generation &+= 1
        let operation = activeOperation
        let idleSession = session
        activeOperation = nil
        session = nil
        operation?.task.cancel()
        let task = Task {
            if let operation, let outcome = try? await operation.task.value {
                await outcome.session.unload()
            }
            await idleSession?.unload()
        }
        unloading = task
        await task.value
        unloading = nil
    }

    private func perform(samples: [Float]?, language: String?) async throws -> String? {
        guard unloading == nil, activeOperation == nil else { throw Failure.busy }
        generation &+= 1
        let operationGeneration = generation
        let cachedSession = session
        session = nil
        let directory = modelDirectory
        let version = modelVersion.fluidAudioVersion
        let factory = makeSession
        // Core ML loading is synchronous. Keep it off the keyboard's main actor.
        let task = Task.detached(priority: .userInitiated) {
            var worker = cachedSession
            do {
                try Task.checkCancellation()
                if worker == nil { worker = try await factory(directory, version) }
                try Task.checkCancellation()
                guard let worker else { throw Failure.modelUnavailable }
                let text: String?
                if let samples {
                    do {
                        text = try await worker.transcribe(samples: samples, language: language)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Never expose dependency errors that can contain audio,
                        // transcript text, or identifying model-directory paths.
                        throw Failure.transcriptionFailed
                    }
                } else {
                    text = nil
                }
                try Task.checkCancellation()
                return Outcome(session: worker, text: text)
            } catch {
                await worker?.unload()
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                throw (error as? Failure) ?? Failure.modelUnavailable
            }
        }
        activeOperation = Operation(generation: operationGeneration, task: task)
        do {
            let outcome = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard generation == operationGeneration, !Task.isCancelled else {
                await outcome.session.unload()
                throw CancellationError()
            }
            session = outcome.session
            activeOperation = nil
            return outcome.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            if activeOperation?.generation == operationGeneration { activeOperation = nil }
            throw error
        }
    }
}

protocol ReduxKeyboardSession: Sendable {
    func transcribe(samples: [Float], language: String?) async throws -> String
    func unload() async
}

private actor FluidReduxKeyboardSession: ReduxKeyboardSession {
    private var manager: AsrManager?

    init(directory: URL, version: AsrModelVersion) throws {
        let configuration = MLModelConfiguration()
        #if targetEnvironment(simulator)
        configuration.computeUnits = .cpuOnly
        #else
        configuration.computeUnits = .cpuAndNeuralEngine
        #endif
        // Keep both models on the same CPU-encoder profile used for Redux on
        // iPhone 16 Pro. This also avoids Redux's long first ANE compile.
        // loadLocal fails locally; it never calls FluidAudio's model downloader.
        let models = try AsrModels.loadLocal(
            from: directory,
            version: version,
            configuration: configuration,
            encoderComputeUnits: .cpuOnly
        )
        manager = AsrManager(config: ReduxKeyboardTranscriber.inferenceConfiguration, models: models)
    }

    func transcribe(samples: [Float], language: String?) async throws -> String {
        guard let manager else { throw ReduxKeyboardTranscriber.Failure.modelUnavailable }
        try Task.checkCancellation()
        // Very short taps are padded to one second. Longer recordings use
        // FluidAudio's overlapping windows and merger on a single worker.
        var audio = samples
        if audio.count < ReduxKeyboardTranscriber.sampleRate {
            audio += [Float](repeating: 0, count: ReduxKeyboardTranscriber.sampleRate - audio.count)
        }
        // Never carry state across recordings. The long-form path also creates
        // a fresh decoder for each overlapping window using these same models.
        var decoder = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(
            audio,
            decoderState: &decoder,
            language: language.flatMap(Language.init(rawValue:))
        )
        try Task.checkCancellation()
        return result.text
    }

    func unload() async {
        let previous = manager
        manager = nil
        await previous?.cleanup()
    }
}
