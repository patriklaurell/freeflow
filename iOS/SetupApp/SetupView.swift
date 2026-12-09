import AVFAudio
import SwiftUI
import UIKit

@MainActor
private final class SetupModel: ObservableObject {
    // Show the requested v3 trial first without changing the active keyboard model.
    @Published var candidateModel: KeyboardSpeechModel = .v3
    @Published var activeModel: KeyboardSpeechModel?
    @Published var modelReady = false
    @Published var busy = false
    @Published var progress: ReduxModelInstallProgress?
    @Published var message = "Checking local model…"
    @Published var microphoneGranted = AVAudioApplication.shared.recordPermission == .granted
    private var operation: Task<Void, Never>?
    private var operationID = UUID()

    func checkModel() {
        guard !busy else { return }
        let candidate = candidateModel
        activeModel = try? ReduxModelStore.selectedModel()
        modelReady = false
        message = "Checking \(candidate.displayName)…"
        run { [weak self] in
            let store = try ReduxModelStore.current(model: candidate)
            _ = try await store.verifyLocalModel()
            self?.modelReady = true
            self?.message = "\(candidate.displayName) is verified and ready to use offline."
        }
    }

    func downloadAndActivate() {
        guard !busy else { return }
        let candidate = candidateModel
        modelReady = false
        let id = UUID()
        operationID = id
        run(id: id) { [weak self] in
            let store = try ReduxModelStore.current(model: candidate)
            let installer = ReduxModelInstaller(store: store)
            _ = try await installer.install { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard self?.operationID == id, self?.busy == true else { return }
                    self?.progress = progress
                    switch progress.phase {
                    case .downloading: self?.message = "Downloading \(candidate.displayName)…"
                    case .verifying: self?.message = "Checking downloaded files…"
                    case .finishing: self?.message = "Finishing model installation…"
                    }
                }
            }
            self?.message = "Verifying \(candidate.displayName) before activation…"
            try await store.activate()
            self?.didActivate(candidate)
        }
    }

    func activate() {
        guard !busy, modelReady else { return }
        let candidate = candidateModel
        message = "Verifying \(candidate.displayName) before activation…"
        run { [weak self] in
            let store = try ReduxModelStore.current(model: candidate)
            try await store.activate()
            self?.didActivate(candidate)
        }
    }

    private func didActivate(_ candidate: KeyboardSpeechModel) {
        modelReady = true
        activeModel = candidate
        message = "\(candidate.displayName) selected. Switch away from the FreeFlow keyboard and back to load it."
    }

    func cancel() {
        operation?.cancel()
    }

    func requestMicrophone() {
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor [weak self] in self?.microphoneGranted = granted }
        }
    }

    func refreshMicrophone() {
        microphoneGranted = AVAudioApplication.shared.recordPermission == .granted
    }

    private func run(id: UUID = UUID(), action: @escaping @MainActor () async throws -> Void) {
        operation?.cancel()
        operationID = id
        busy = true
        progress = nil
        operation = Task { [weak self] in
            do {
                try await action()
            } catch {
                guard self?.operationID == id else { return }
                self?.modelReady = false
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    self?.message = "Stopped. The keyboard's previous model selection was preserved."
                } else if let error = error as? ReduxModelError {
                    self?.message = error.localizedDescription
                } else {
                    // Do not surface OS paths, request URLs, or any user content in errors.
                    self?.message = "Model setup failed. Check the connection and available storage, then retry."
                }
            }
            guard self?.operationID == id else { return }
            self?.busy = false
            self?.progress = nil
            self?.operation = nil
        }
    }
}

struct SetupView: View {
    @StateObject private var model = SetupModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var sampleText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("FreeFlow runs Parakeet on your iPhone. Choose a model, then record and insert English or Swedish text from the FreeFlow keyboard without a network connection.")
                    Text("This is a device prototype. Keyboard microphone access and memory limits still need testing on your iPhone.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("1. Choose a local model") {
                    Picker("Model to set up", selection: $model.candidateModel) {
                        ForEach(KeyboardSpeechModel.allCases, id: \.self) { candidate in
                            Text(candidate.displayName).tag(candidate)
                        }
                    }
                    .disabled(model.busy)
                    Text("\(ByteCountFormatter.string(fromByteCount: model.candidateModel.downloadBytes, countStyle: .file)) · iOS 18 or later")
                    if model.candidateModel == .v3 {
                        Text("Try v3 for Swedish. It needs about 263 MB more storage than Redux; iPhone speed and memory use are still being evaluated.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("Redux is the smaller download. You can keep it installed while trying v3.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let active = model.activeModel {
                        Text("Selected for the keyboard: \(active.displayName)")
                            .font(.subheadline)
                    }
                    Text(model.message).font(.subheadline)
                    if let progress = model.progress {
                        ProgressView(value: progress.fraction)
                        Text("\(ByteCountFormatter.string(fromByteCount: progress.completedBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file))")
                            .font(.caption).monospacedDigit()
                    } else if model.busy {
                        ProgressView()
                    }
                    if model.busy {
                        Button("Cancel", role: .cancel) { model.cancel() }
                    } else if model.modelReady {
                        Label("Ready for offline use", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        if model.activeModel != model.candidateModel {
                            Button("Use \(model.candidateModel.displayName)") { model.activate() }
                        }
                        Button("Verify local model") { model.checkModel() }
                    } else {
                        Button("Download and use \(model.candidateModel.displayName)") { model.downloadAndActivate() }
                    }
                    Text("Keep this app open during setup. Download and use verifies every file before changing the keyboard's model. Cancelling keeps the previous selection.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("2. Allow microphone access") {
                    if model.microphoneGranted {
                        Label("Microphone allowed", systemImage: "checkmark.circle")
                    } else {
                        Button("Allow microphone") { model.requestMicrophone() }
                    }
                    Text("The keyboard's recording view may ask for microphone permission separately when you tap Record. If you denied access, enable Microphone in this app's Settings page.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("3. Enable the keyboard") {
                    Text("In Settings → General → Keyboard → Keyboards → Add New Keyboard, add FreeFlow. Open its keyboard settings and enable Allow Full Access for shared model storage and the recording view.")
                    Text("Full Access does not make dictation a network request. The keyboard reads the downloaded model and transcribes on this device. Password fields and some apps use the system keyboard instead.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Open app settings") {
                        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                        UIApplication.shared.open(url)
                    }
                }
                Section("4. Try dictation") {
                    Text("Tap below, hold the globe key, and choose FreeFlow. Record a short sentence, stop, then insert the result.")
                    TextField("Dictated text appears here", text: $sampleText, axis: .vertical)
                        .lineLimit(3...8)
                        .autocorrectionDisabled()
                    Text("English: The blue bicycle is parked beside the library.")
                        .font(.footnote)
                    Text("Swedish: Den blå cykeln står parkerad bredvid biblioteket.")
                        .font(.footnote)
                    Text("For the offline check, finish setup, close FreeFlow, turn off Wi-Fi and cellular data, and test in Notes. The setup app should stay closed while the keyboard records and transcribes.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Model credits") {
                    Text("Parakeet TDT v3 by NVIDIA. Redux by moondream (vik), based on v3. Core ML conversions by Fluid Inference. Models licensed under CC BY 4.0.")
                        .font(.footnote)
                    Link("Selected model and attribution", destination: model.candidateModel.sourceURL)
                    Link("CC BY 4.0 license", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
                }
            }
            .navigationTitle("FreeFlow Setup")
            .task { model.checkModel() }
            .onChange(of: model.candidateModel) { _, _ in model.checkModel() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { model.cancel() }
                if phase == .active { model.refreshMicrophone() }
            }
        }
    }
}
