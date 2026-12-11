import AVFAudio
import Combine
import Foundation

/// Keeps an explicit setup failure visible until the user retries or changes models.
/// Dependencies make download failures testable without a network or App Group.
@MainActor
final class SetupModel: ObservableObject {
    struct Dependencies {
        var selectedModel: @MainActor () throws -> KeyboardSpeechModel
        var verify: @MainActor (KeyboardSpeechModel) async throws -> Void
        var install: @MainActor (KeyboardSpeechModel, @escaping @Sendable (ReduxModelInstallProgress) -> Void) async throws -> Void
        var activate: @MainActor (KeyboardSpeechModel) async throws -> Void
        var microphoneGranted: @MainActor () -> Bool

        static var live: Self {
            .init(
                selectedModel: { try ReduxModelStore.selectedModel() },
                verify: { model in _ = try await ReduxModelStore.current(model: model).verifyLocalModel() },
                install: { model, progress in
                    let installer = ReduxModelInstaller(store: try ReduxModelStore.current(model: model))
                    _ = try await installer.install(progress: progress)
                },
                activate: { model in try await ReduxModelStore.current(model: model).activate() },
                microphoneGranted: { AVAudioApplication.shared.recordPermission == .granted }
            )
        }
    }

    enum CancellationReason { case user, background }
    enum OperationKind: String { case verification = "Verification", download = "Download", activation = "Activation" }

    @Published var candidateModel: KeyboardSpeechModel = .v3
    @Published private(set) var activeModel: KeyboardSpeechModel?
    @Published private(set) var modelReady = false
    @Published private(set) var busy = false
    @Published private(set) var progress: ReduxModelInstallProgress?
    @Published private(set) var message = "Checking local model…"
    @Published private(set) var failure: SetupFailure?
    @Published private(set) var microphoneGranted: Bool
    private let dependencies: Dependencies
    private var operation: Task<Void, Never>?
    private var operationID = UUID()
    private var operationKind: OperationKind = .verification
    private var cancellationReason: CancellationReason?

    init(dependencies: Dependencies = .live) {
        self.dependencies = dependencies
        microphoneGranted = dependencies.microphoneGranted()
    }

    @discardableResult
    func checkModel(userInitiated: Bool = false) -> Task<Void, Never>? {
        guard !busy, userInitiated || failure == nil else { return nil }
        let candidate = candidateModel
        modelReady = false
        message = "Checking \(candidate.displayName)…"
        return run(kind: .verification) { [weak self, dependencies] in
            // A failed selection read must not erase a previously known selection.
            let selected = try dependencies.selectedModel()
            self?.activeModel = selected
            try await dependencies.verify(candidate)
            try Task.checkCancellation()
            self?.modelReady = true
            self?.message = "\(candidate.displayName) is verified and ready to use offline."
        }
    }

    @discardableResult
    func downloadAndActivate() -> Task<Void, Never>? {
        guard !busy else { return nil }
        let candidate = candidateModel
        modelReady = false
        message = "Preparing \(candidate.displayName) download…"
        let id = UUID()
        return run(id: id, kind: .download) { [weak self, dependencies] in
            try await dependencies.install(candidate) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.operationID == id, self.busy,
                          self.cancellationReason == nil, self.failure == nil else { return }
                    self.progress = progress
                    switch progress.phase {
                    case .downloading: self.message = "Downloading \(candidate.displayName)…"
                    case .verifying: self.message = "Checking downloaded files…"
                    case .finishing: self.message = "Finishing model installation…"
                    }
                }
            }
            try Task.checkCancellation()
            self?.operationKind = .activation
            self?.message = "Verifying \(candidate.displayName) before activation…"
            try await dependencies.activate(candidate)
            // Activation is the commit point. A later cancellation must not claim
            // that a selection which was successfully committed stayed unchanged.
            self?.didActivate(candidate)
        }
    }

    @discardableResult
    func activate() -> Task<Void, Never>? {
        guard !busy, modelReady else { return nil }
        let candidate = candidateModel
        message = "Verifying \(candidate.displayName) before activation…"
        return run(kind: .activation) { [weak self, dependencies] in
            try Task.checkCancellation()
            try await dependencies.activate(candidate)
            self?.didActivate(candidate)
        }
    }

    private func didActivate(_ candidate: KeyboardSpeechModel) {
        modelReady = true
        activeModel = candidate
        message = "\(candidate.displayName) selected. Switch away from the FreeFlow keyboard and back to load it."
    }

    func cancel(reason: CancellationReason = .user) {
        guard busy else { return }
        cancellationReason = reason
        progress = nil
        message = "Stopping model setup…"
        operation?.cancel()
    }

    func requestMicrophone() {
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor [weak self] in self?.microphoneGranted = granted }
        }
    }

    func refreshMicrophone() {
        microphoneGranted = dependencies.microphoneGranted()
    }

    private func run(
        id: UUID = UUID(), kind: OperationKind,
        action: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Never> {
        operationID = id
        operationKind = kind
        cancellationReason = nil
        failure = nil
        busy = true
        progress = nil
        let task = Task { [weak self] in
            do {
                try await action()
            } catch {
                guard let self, self.operationID == id else { return }
                self.modelReady = false
                if Task.isCancelled || error is CancellationError {
                    self.message = self.cancellationReason == .background
                        ? "Setup stopped because FreeFlow went into the background. Keep it open while downloading. The previous keyboard model is unchanged."
                        : "Setup stopped. The previous keyboard model is unchanged."
                } else if case ReduxModelError.notInstalled = error, self.operationKind == .verification {
                    // A model which has not been downloaded is a normal setup state.
                    self.message = "\(self.candidateModel.displayName) is not downloaded on this iPhone yet."
                } else {
                    if self.operationKind == .activation,
                       let selected = try? self.dependencies.selectedModel() {
                        // Selection is written atomically before final file attributes
                        // are applied. A later error must not display the old choice.
                        self.activeModel = selected
                    }
                    self.failure = SetupFailure(error: error, operation: self.operationKind)
                    self.message = self.operationKind == .activation
                        ? "Model activation did not finish. Check the selected model shown above before dictating."
                        : "Model setup did not finish. The previous keyboard model is unchanged."
                }
            }
            guard let self, self.operationID == id else { return }
            self.busy = false
            self.progress = nil
            self.operation = nil
            self.cancellationReason = nil
        }
        operation = task
        return task
    }
}

/// Public-safe diagnostics only. Never display localized OS error descriptions,
/// arbitrary userInfo, filesystem paths, or request URLs.
struct SetupFailure: Equatable {
    let title: String
    let detail: String
    let diagnostic: String

    init(error: Error, operation: SetupModel.OperationKind) {
        title = "\(operation.rawValue) failed"
        if let modelError = error as? ReduxModelError {
            let code: String
            switch modelError {
            case .integrityFailure:
                code = "integrityFailure"
                detail = "Downloaded or installed model files could not be verified. They were not activated. Retry setup; your previous keyboard model is unchanged."
            case .notInstalled:
                code = "notInstalled"
                detail = "Setup did not produce a complete model installation. Retry the download."
            case .downloadFailed:
                code = "downloadFailed"
                detail = "The model server did not return the expected download. Check your connection and try again."
            case .appGroupUnavailable:
                code = "appGroupUnavailable"
                detail = "Shared model storage is unavailable. This build’s App Group configuration needs checking."
            case .manifestMissing, .invalidManifest:
                code = "modelManifest"
                detail = "This build is missing valid model information. A corrected build is needed before setup can continue."
            case .invalidSelection:
                code = "invalidSelection"
                detail = "The keyboard model selection could not be read. Choose a verified model and try again."
            case .installationInProgress:
                code = "installationInProgress"
                detail = "Another model installation is still finishing. Wait for it to stop, then retry."
            }
            diagnostic = "\(operation.rawValue) · model.\(code)"
            return
        }

        let errors = Self.errorChain(error)
        let safeDiagnostics = errors.compactMap { error -> String? in
            guard [NSURLErrorDomain, NSCocoaErrorDomain, NSPOSIXErrorDomain].contains(error.domain) else { return nil }
            return "\(error.domain) (\(error.code))"
        }
        diagnostic = "\(operation.rawValue) · " + (safeDiagnostics.isEmpty ? "unclassified error" : safeDiagnostics.joined(separator: " → "))
        if errors.contains(where: {
            ($0.domain == NSCocoaErrorDomain && $0.code == CocoaError.fileWriteOutOfSpace.rawValue)
                || ($0.domain == NSPOSIXErrorDomain && [Int(ENOSPC), Int(EDQUOT)].contains($0.code))
        }) {
            detail = "There is not enough free storage to finish the model download. Free some space on this iPhone, then retry."
        } else if errors.contains(where: {
            ($0.domain == NSCocoaErrorDomain && [CocoaError.fileWriteNoPermission.rawValue, CocoaError.fileReadNoPermission.rawValue].contains($0.code))
                || ($0.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains($0.code))
        }) {
            detail = "FreeFlow could not access its model storage. Close and reopen the app, then retry. If it repeats, share the error code below."
        } else if let network = errors.first(where: { $0.domain == NSURLErrorDomain }) {
            switch URLError.Code(rawValue: network.code) {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
                detail = "An internet connection is needed to download the model. Enable Wi-Fi or allow cellular data for FreeFlow, then retry."
            case .networkConnectionLost:
                detail = "The internet connection was lost during setup. Reconnect and retry while keeping FreeFlow open."
            case .timedOut:
                detail = "The model download timed out. Check your connection and retry."
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                detail = "FreeFlow could not reach the model server. Check your connection and retry."
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                detail = "A secure connection to the model server could not be established. Check the connection and this iPhone’s date and time, then retry."
            case .cancelled:
                detail = "The download ended unexpectedly before setup finished. Retry while keeping FreeFlow open."
            case .cannotCreateFile, .cannotOpenFile, .cannotWriteToFile, .cannotMoveFile:
                detail = "iOS could not save the downloaded model. Check available storage, then retry."
            case .badServerResponse, .resourceUnavailable:
                detail = "The model server could not provide the download. Try again in a moment."
            default:
                detail = "The model download could not finish. Check your connection and retry. If it repeats, share the error code below."
            }
        } else if errors.contains(where: { [NSCocoaErrorDomain, NSPOSIXErrorDomain].contains($0.domain) }) {
            detail = "iOS could not prepare or save the model files. Check available storage and retry. If it repeats, share the error code below."
        } else {
            detail = "Model setup could not finish. Check your connection and available storage, then retry."
        }
    }

    private static func errorChain(_ error: Error) -> [NSError] {
        var chain: [NSError] = []
        var current: NSError? = error as NSError
        while let value = current, chain.count < 4 {
            chain.append(value)
            current = value.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return chain
    }
}
