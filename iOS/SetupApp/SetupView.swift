import AVFAudio
import SwiftUI
import UIKit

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
                    if let failure = model.failure {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(failure.title, systemImage: "exclamationmark.triangle.fill")
                                .font(.headline).foregroundStyle(.red)
                            Text(failure.detail).font(.subheadline)
                            Text(failure.diagnostic)
                                .font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        .accessibilityElement(children: .combine)
                    } else {
                        Text(model.message).font(.subheadline)
                    }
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
                            Button("Use \(model.candidateModel.displayName)") { _ = model.activate() }
                        }
                        Button("Verify local model") { _ = model.checkModel(userInitiated: true) }
                    } else {
                        Button(model.failure == nil ? "Download and use \(model.candidateModel.displayName)" : "Retry setup for \(model.candidateModel.displayName)") {
                            _ = model.downloadAndActivate()
                        }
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
                    Text("Tap below, hold the globe key, and choose FreeFlow. Tap Dictate in the top toolbar, speak, then tap Stop. FreeFlow inserts the text automatically when transcription finishes.")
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
            .task { _ = model.checkModel() }
            .onChange(of: model.candidateModel) { _, _ in _ = model.checkModel(userInitiated: true) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { model.cancel(reason: .background) }
                if phase == .active { model.refreshMicrophone() }
            }
        }
    }
}
