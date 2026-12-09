import AVFAudio
import SwiftUI
import UIKit

@MainActor
private final class SetupModel: ObservableObject {
    @Published var modelReady = false
    @Published var busy = false
    @Published var progress: ReduxModelInstallProgress?
    @Published var message = "Checking local model…"
    @Published var microphoneGranted = AVAudioApplication.shared.recordPermission == .granted
    private var operation: Task<Void, Never>?
    private var operationID = UUID()

    func checkModel() {
        guard !busy else { return }
        run { [weak self] in
            _ = try await ReduxModelStore.verifyLocalModel()
            self?.modelReady = true
            self?.message = "Model verified. Dictation can run offline in the keyboard."
        }
    }

    func download() {
        guard !busy else { return }
        modelReady = false
        let id = UUID()
        operationID = id
        run(id: id) { [weak self] in
            let store = try ReduxModelStore.current()
            let installer = ReduxModelInstaller(store: store)
            _ = try await installer.install { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard self?.operationID == id, self?.busy == true else { return }
                    self?.progress = progress
                    switch progress.phase {
                    case .downloading: self?.message = "Downloading Parakeet Redux…"
                    case .verifying: self?.message = "Checking downloaded files…"
                    case .finishing: self?.message = "Finishing model installation…"
                    }
                }
            }
            self?.modelReady = true
            self?.message = "Model verified. Dictation can run offline in the keyboard."
        }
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
                    self?.message = "Stopped. Tap Download model to start again."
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
                    Text("FreeFlow runs Parakeet Redux on your iPhone. Download the model once, then record and insert English or Swedish text from the FreeFlow keyboard without a network connection.")
                    Text("This is a device prototype. Keyboard microphone access and memory limits still need testing on your iPhone.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("1. Download the model") {
                    Text("220.5 MB · Parakeet Redux · iOS 18 or later")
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
                        Button("Verify local model") { model.checkModel() }
                    } else {
                        Button("Download model") { model.download() }
                    }
                    Text("Keep this app open during setup. Downloads happen only when you tap Download model; cancellation discards the unfinished download.")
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
                    Text("Parakeet Redux by moondream (vik), based on NVIDIA Parakeet TDT v3. Core ML conversion by Fluid Inference. Licensed under CC BY 4.0.")
                        .font(.footnote)
                    Link("Model and attribution", destination: URL(string: "https://huggingface.co/FluidInference/parakeet-redux-coreml/tree/8c5ef97a29cd120dc76b354b3f22b7fec3b486f9")!)
                    Link("CC BY 4.0 license", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
                }
            }
            .navigationTitle("FreeFlow Setup")
            .task { model.checkModel() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { model.cancel() }
                if phase == .active { model.refreshMicrophone() }
            }
        }
    }
}
