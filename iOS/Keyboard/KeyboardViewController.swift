import AVFoundation
import LocalASR
import UIKit
import os

final class KeyboardViewController: UIInputViewController {
    private typealias Phase = KeyboardSessionRecovery.Phase
    private var phase: Phase = .idle
    private var capture: WebAudioCapture!
    private var engine: ReduxKeyboardTranscriber?
    private var operation: Task<Void, Never>?
    private var modelRelease: Task<Void, Never>?
    private var recordingDeadline: Task<Void, Never>?
    private var generation = UUID()
    private var insertion = TranscriptInsertionGuard()
    private var recordingAudio = KeyboardRecordingBuffer(maximumSampleCount: ReduxKeyboardTranscriber.maximumSampleCount)
    private var visible = false
    private var inserting = false
    private var prepared = false
    private enum PreparationStep { case verifyingFiles, loadingModel }
    private var preparationStep: PreparationStep = .verifyingFiles

    private let surface = KeyboardSurfaceView()
    private var inputState = KeyboardInputState()
    private var heightConstraint: NSLayoutConstraint?
    private var previewText = ""
    private var selectedModel: KeyboardSpeechModel = .redux
    private var engineModel: KeyboardSpeechModel?
    private var readyStatus: String { "\(selectedModel.displayName) · On device" }

    override func viewDidLoad() {
        super.viewDidLoad()
        capture = WebAudioCapture(webViewHost: view)
        surface.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(surface)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            surface.topAnchor.constraint(equalTo: view.topAnchor),
            surface.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        let height = view.heightAnchor.constraint(equalToConstant: surface.preferredHeight)
        height.priority = .defaultHigh
        height.isActive = true
        heightConstraint = height
        surface.onAction = { [weak self] action in self?.handle(action) }
        surface.onInputModeList = { [weak self] sender, event in
            guard let self else { return }
            if self.phase != .idle && self.phase != .releasing {
                self.endSession(unload: true)
                self.update("Tap Prepare to dictate.")
            }
            self.handleInputModeList(from: sender, with: event)
        }
        update("Open FreeFlow to set up dictation.")
        refreshTypingTraits()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        refreshTypingTraits()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        surface.bottomInset = view.safeAreaInsets.bottom
        heightConstraint?.constant = surface.preferredHeight
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        refreshTypingTraits()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        refreshTypingTraits()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visible = true
        prepare()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        visible = false
        endSession(unload: true)
        update("Tap Prepare to dictate.")
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        let action = KeyboardSessionRecovery.memoryAction(
            phase: phase, hasModel: engine != nil || prepared, releasePending: modelRelease != nil
        )
        guard action != .unchanged else { return }
        let message: String?
        if phase == .preparing {
            message = preparationStep == .verifyingFiles
                ? "Memory low while checking model files. Tap Prepare to retry."
                : "Memory low while loading \(selectedModel.displayName). Tap Prepare to retry."
        } else {
            message = action.message
        }
        endSession(unload: true, preservingResult: action.preservesResult)
        update(message ?? surface.currentStatus ?? "Tap Prepare to dictate.")
    }

    override func textWillChange(_ textInput: UITextInput?) {
        super.textWillChange(textInput)
        invalidateForDocumentChange()
    }

    override func selectionWillChange(_ textInput: UITextInput?) {
        super.selectionWillChange(textInput)
        invalidateForDocumentChange()
    }

    private func invalidateForDocumentChange() {
        guard !inserting, insertion.session != nil else { return }
        endSession(unload: false)
        update("Text or selection changed. Record again in the current field.")
    }

    private func prepare() {
        guard visible, KeyboardSessionRecovery.canPrepare(phase: phase, releasePending: modelRelease != nil) else { return }
        guard hasFullAccess else {
            endSession(unload: true)
            update("Enable Allow Full Access for FreeFlow in Settings. Typing still works.")
            return
        }
        guard AVAudioApplication.shared.recordPermission == .granted else {
            endSession(unload: true)
            update("Open FreeFlow and allow microphone access before dictating.")
            return
        }
        if prepared { phase = .ready; update(readyStatus); return }
        let ticket = UUID()
        generation = ticket
        phase = .preparing
        preparationStep = .verifyingFiles
        update("Preparing dictation…")
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                try self.requireMemory(megabytes: 64)
                let selected = try ReduxModelStore.selectedModel()
                self.selectedModel = selected
                self.update("Checking \(selected.displayName) files…")
                let store = try ReduxModelStore.current(model: selected)
                let directory = try await store.verifyLocalModel()
                try Task.checkCancellation()
                guard self.visible, self.generation == ticket else { return }
                if let previous = self.engine, self.engineModel != selected {
                    await previous.unload()
                    try Task.checkCancellation()
                    guard self.visible, self.generation == ticket else { return }
                    self.engine = nil
                }
                let transcriber = self.engine ?? ReduxKeyboardTranscriber(
                    modelDirectory: directory, version: selected == .v3 ? .v3 : .redux
                )
                self.engine = transcriber
                self.engineModel = selected
                self.preparationStep = .loadingModel
                self.update("Loading \(selected.displayName)…")
                try await transcriber.prepare()
                try Task.checkCancellation()
                guard self.visible, self.generation == ticket else { return }
                self.prepared = true
                self.phase = .ready
                self.update(self.readyStatus)
            } catch {
                guard self.generation == ticket else { return }
                self.phase = .idle
                self.prepared = false
                self.update(error.localizedDescription)
            }
        }
    }

    @objc private func recordTapped() {
        if phase == .recording { stopRecording(); return }
        if phase == .idle { prepare(); return }
        guard phase == .ready, modelRelease == nil, hasFullAccess, prepared else { return }
        // Admit the bounded recording buffer before taking audio, keeping the
        // existing inference reserve. This is headroom, not a measured iOS limit.
        let recordingBytes = ReduxKeyboardTranscriber.maximumSampleCount * MemoryLayout<Float>.stride
        do {
            try requireMemory(megabytes: 32 + (recordingBytes + 1_048_575) / 1_048_576)
        } catch {
            update(error.localizedDescription)
            return
        }
        let ticket = insertion.begin(context: context())
        generation = ticket
        recordingAudio.begin()
        previewText = ""
        phase = .starting
        update("Starting microphone…")
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.capture.start(sessionID: ticket, onSamples: { [weak self] chunk in
                    self?.receive(chunk, ticket: ticket)
                }, onFailure: { [weak self] error in
                    self?.captureFailed(error, ticket: ticket)
                })
                try Task.checkCancellation()
                guard self.insertion.accepts(ticket), self.visible else { return }
                self.phase = .recording
                self.update(self.recordingStatus(elapsedSeconds: 0))
                self.recordingDeadline = Task { [weak self] in
                    let clock = ContinuousClock()
                    let started = clock.now
                    let deadline = started.advanced(by: .seconds(ReduxKeyboardTranscriber.maximumAudioSeconds))
                    while true {
                        do { try await clock.sleep(until: min(deadline, clock.now.advanced(by: .seconds(1)))) }
                        catch { return }
                        guard let self, self.insertion.accepts(ticket), self.phase == .recording else { return }
                        if clock.now >= deadline {
                            self.stopRecording(reachedLimit: true)
                            return
                        }
                        self.update(self.recordingStatus(elapsedSeconds: Int(started.duration(to: clock.now).components.seconds)))
                    }
                }
            } catch { self.captureFailed(error, ticket: ticket) }
        }
    }

    private func receive(_ chunk: [Float], ticket: UUID) {
        guard insertion.accepts(ticket), [.starting, .recording, .stopping].contains(phase) else { return }
        recordingAudio.append(chunk)
        if recordingAudio.isFull, phase == .recording {
            stopRecording(reachedLimit: true)
        }
    }

    private func recordingStatus(elapsedSeconds: Int) -> String {
        let maximum = ReduxKeyboardTranscriber.maximumAudioSeconds
        return String(format: "Listening · %d:%02d / %d:%02d", elapsedSeconds / 60, elapsedSeconds % 60,
                      maximum / 60, maximum % 60)
    }

    private func stopRecording(reachedLimit: Bool = false) {
        guard phase == .recording, let ticket = insertion.session, let engine else { return }
        recordingDeadline?.cancel()
        recordingDeadline = nil
        phase = .stopping
        update(reachedLimit ? "Recording limit reached. Finishing audio…" : "Finishing audio…")
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.capture.stop()
                try Task.checkCancellation()
                guard self.insertion.accepts(ticket), self.visible else { return }
                guard self.hasFullAccess else { throw KeyboardError.accessChanged }
                guard self.recordingAudio.count >= 1_600,
                      self.recordingAudio.samples.contains(where: { abs($0) > 0.001 }) else {
                    throw KeyboardError.noAudio
                }
                try self.requireMemory(megabytes: 32)
                self.phase = .transcribing
                self.update(reachedLimit ? "Transcribing full-length recording…" : "Transcribing on this iPhone…")
                let audio = self.recordingAudio.take()
                let result = try await engine.transcribe(samples: audio)
                try Task.checkCancellation()
                guard self.visible, self.insertion.accepts(ticket) else { return }
                guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw KeyboardError.noAudio
                }
                guard let text = self.insertion.finishAndConsume(result, session: ticket, context: self.context()) else {
                    self.endSession(unload: false)
                    self.update("The target changed. Record again in the current field.")
                    return
                }
                // No suspension between validating the current field, consuming
                // the session and inserting. The host can call back reentrantly.
                self.insertTranscript(text)
            } catch { self.captureFailed(error, ticket: ticket) }
        }
    }

    @objc private func insertTapped() {
        guard phase == .result else { return }
        guard let text = insertion.consume(context: context()) else {
            endSession(unload: false)
            update("The target changed. Record again in the current field.")
            return
        }
        insertTranscript(text)
    }

    private func insertTranscript(_ text: String) {
        inserting = true
        textDocumentProxy.insertText(text)
        inserting = false
        previewText = ""
        phase = KeyboardSessionRecovery.phaseAfterInsertion(prepared: prepared, releasePending: modelRelease != nil)
        update(prepared ? "Inserted · \(selectedModel.displayName)" : "Inserted · tap Prepare to dictate again")
    }

    @objc private func cancelTapped() {
        endSession(unload: phase == .preparing || phase == .transcribing)
        update("Cancelled. Audio and transcript discarded.")
    }

    private func captureFailed(_ error: Error, ticket: UUID) {
        guard insertion.accepts(ticket) else { return }
        endSession(unload: true)
        update(error.localizedDescription)
    }

    private func endSession(unload: Bool, preservingResult: Bool = false) {
        // A cancelled adapter operation releases its session. Do not leave the
        // UI marked ready, or let a delayed unload cancel a new model load.
        let mustUnload = unload || phase == .preparing || phase == .transcribing || modelRelease != nil
        let keepsResult = preservingResult && phase == .result
        if mustUnload { prepared = false }
        phase = KeyboardSessionRecovery.endSession(
            insertion: &insertion,
            preservingResult: keepsResult,
            prepared: prepared,
            releasePending: mustUnload && (modelRelease != nil || engine != nil)
        )
        generation = UUID()
        operation?.cancel()
        operation = nil
        recordingDeadline?.cancel()
        recordingDeadline = nil
        capture?.cancel()
        recordingAudio.reset()
        if !keepsResult { previewText = "" }
        if mustUnload {
            let previousRelease = modelRelease
            let previousEngine = engine
            engine = nil
            engineModel = nil
            if previousRelease != nil || previousEngine != nil {
                let ticket = generation
                modelRelease = Task { [weak self] in
                    await previousRelease?.value
                    await previousEngine?.unload()
                    guard let self, self.generation == ticket else { return }
                    self.modelRelease = nil
                    self.phase = KeyboardSessionRecovery.phaseAfterModelRelease(self.phase)
                    // Preserve the cancellation/error message while enabling
                    // Prepare only after all old inference work has finished.
                    self.update(self.surface.currentStatus ?? "Tap Prepare to dictate.")
                }
                return
            }
        }
    }

    private func context() -> TranscriptInsertionGuard.Context {
        .init(document: textDocumentProxy.documentIdentifier,
              before: textDocumentProxy.documentContextBeforeInput,
              after: textDocumentProxy.documentContextAfterInput,
              selection: textDocumentProxy.selectedText)
    }

    private func update(_ message: String) {
        let busy = ![Phase.idle, .ready, .result].contains(phase)
        surface.render(.init(
            status: message,
            primaryTitle: phase == .recording ? "Stop" : (prepared ? "Dictate" : "Prepare"),
            primarySymbol: phase == .recording ? "stop.fill" : "mic.fill",
            primaryEnabled: modelRelease == nil && [.idle, .ready, .recording].contains(phase),
            showsCancel: (busy && phase != .releasing) || phase == .result,
            showsInsert: phase == .result,
            typingEnabled: (!busy || phase == .releasing) && phase != .result,
            previewText: phase == .result ? previewText : nil
        ))
        heightConstraint?.constant = surface.preferredHeight
    }

    private func refreshTypingTraits() {
        switch textDocumentProxy.keyboardAppearance ?? .default {
        case .dark: overrideUserInterfaceStyle = .dark
        case .light: overrideUserInterfaceStyle = .light
        default: overrideUserInterfaceStyle = .unspecified
        }
        inputState.updateCapitalization(textDocumentProxy.autocapitalizationType ?? .sentences,
                                        before: textDocumentProxy.documentContextBeforeInput)
        surface.setInputState(inputState, needsGlobe: needsInputModeSwitchKey,
                              returnLabel: KeyboardInputState.returnLabel(textDocumentProxy.returnKeyType ?? .default))
    }

    private func handle(_ action: KeyboardInputState.Action) {
        switch action {
        case .dictate: recordTapped()
        case .insert: insertTapped()
        case .cancel: cancelTapped()
        case .shift:
            inputState.tapShift(at: CACurrentMediaTime())
            refreshTypingTraits()
        case .changePage:
            inputState.togglePage()
            refreshTypingTraits()
        case .changeSymbols:
            inputState.toggleSymbols()
            refreshTypingTraits()
        case .delete:
            textDocumentProxy.deleteBackward()
            refreshTypingTraits()
        case .text(let value): type(inputState.displayed(value))
        case .space, .returnKey:
            // One control event, one literal insertion: Return never submits twice.
            if let text = action.literalText { type(text) }
        }
    }

    private func requireMemory(megabytes: Int) throws {
        #if !targetEnvironment(simulator)
        // Provisional admission reserve, not a claim about iOS's extension limit.
        let available = os_proc_available_memory()
        guard available >= megabytes * 1_048_576 else { throw KeyboardError.memory }
        #endif
    }

    private func type(_ text: String) {
        textDocumentProxy.insertText(text)
        inputState.didInsertLiteral()
        refreshTypingTraits()
    }

    private enum KeyboardError: LocalizedError {
        case memory, noAudio, accessChanged
        var errorDescription: String? {
            switch self {
            case .memory: return "Not enough keyboard memory. Close the keyboard and try again."
            case .noAudio: return "No speech was recognized. Please try again."
            case .accessChanged: return "Full Access changed. Enable it in Settings before dictating."
            }
        }
    }
}
