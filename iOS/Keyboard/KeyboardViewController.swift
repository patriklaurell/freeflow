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
    private var samples: [Float] = []
    private var visible = false
    private var inserting = false
    private var prepared = false

    private let status = UILabel()
    private let preview = UITextView()
    private let record = UIButton(type: .system)
    private let insert = UIButton(type: .system)
    private let cancel = UIButton(type: .system)
    private let globe = UIButton(type: .system)
    private var typingButtons: [UIButton] = []
    private var shifted = false

    override func viewDidLoad() {
        super.viewDidLoad()
        capture = WebAudioCapture(webViewHost: view)
        view.backgroundColor = .systemBackground
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6)
        ])
        let height = view.heightAnchor.constraint(equalToConstant: 330)
        height.priority = .defaultHigh
        height.isActive = true
        status.font = .preferredFont(forTextStyle: .caption1)
        status.numberOfLines = 2
        status.accessibilityIdentifier = "dictationStatus"
        stack.addArrangedSubview(status)
        preview.isEditable = false
        preview.isSelectable = false
        preview.font = .preferredFont(forTextStyle: .body)
        preview.backgroundColor = .secondarySystemBackground
        preview.layer.cornerRadius = 8
        preview.accessibilityIdentifier = "transcriptPreview"
        preview.heightAnchor.constraint(equalToConstant: 62).isActive = true
        stack.addArrangedSubview(preview)
        let actions = UIStackView(arrangedSubviews: [record, insert, cancel])
        actions.distribution = .fillEqually
        record.addTarget(self, action: #selector(recordTapped), for: .touchUpInside)
        insert.setTitle("Insert", for: .normal)
        insert.addTarget(self, action: #selector(insertTapped), for: .touchUpInside)
        cancel.setTitle("Cancel", for: .normal)
        cancel.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        stack.addArrangedSubview(actions)
        for row in ["qwertyuiopå", "asdfghjklöä", "zxcvbnm,.", "1234567890"] {
            let keys = UIStackView()
            keys.spacing = 3
            keys.distribution = .fillEqually
            for character in row {
                let text = String(character)
                let button = makeKey(text) { [weak self] in
                    guard let self else { return }
                    self.type(self.shifted ? text.uppercased() : text)
                }
                keys.addArrangedSubview(button)
            }
            stack.addArrangedSubview(keys)
        }
        globe.setTitle("🌐", for: .normal)
        globe.accessibilityLabel = "Next keyboard"
        globe.addTarget(self, action: #selector(nextKeyboard), for: .touchUpInside)
        let bottom = UIStackView(arrangedSubviews: [
            globe,
            makeKey("⇧") { [weak self] in
                guard let self else { return }
                self.shifted.toggle()
                self.updateKeyLabels()
            },
            makeKey("Space") { [weak self] in self?.type(" ") },
            makeKey("⌫") { [weak self] in self?.textDocumentProxy.deleteBackward() },
            makeKey("Return") { [weak self] in self?.type("\n") }
        ])
        bottom.distribution = .fillEqually
        stack.addArrangedSubview(bottom)
        update("Open FreeFlow once to download Redux and set up the microphone.")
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
        update("Tap Prepare to load Redux.")
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        let action = KeyboardSessionRecovery.memoryAction(
            phase: phase, hasModel: engine != nil || prepared, releasePending: modelRelease != nil
        )
        guard action != .unchanged else { return }
        endSession(unload: true, preservingResult: action.preservesResult)
        update(action.message ?? status.text ?? "Tap Prepare to load Redux.")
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
        if prepared { phase = .ready; update("Parakeet Redux · English / Swedish · offline · up to 14 seconds"); return }
        let ticket = UUID()
        generation = ticket
        phase = .preparing
        update("Preparing the local Redux model…")
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                try self.requireMemory(megabytes: 64)
                let directory = try await ReduxModelStore.verifyLocalModel()
                try Task.checkCancellation()
                guard self.visible, self.generation == ticket else { return }
                let transcriber = self.engine ?? ReduxKeyboardTranscriber(modelDirectory: directory)
                self.engine = transcriber
                try await transcriber.prepare()
                try Task.checkCancellation()
                guard self.visible, self.generation == ticket else { return }
                self.prepared = true
                self.phase = .ready
                self.update("Parakeet Redux · English / Swedish · offline · up to 14 seconds")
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
        let ticket = insertion.begin(context: context())
        generation = ticket
        samples.removeAll(keepingCapacity: false)
        samples.reserveCapacity(ReduxKeyboardTranscriber.maximumSampleCount)
        preview.text = ""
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
                self.update("Recording · tap Stop when finished · maximum 14 seconds")
                self.recordingDeadline = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 14_000_000_000) } catch { return }
                    guard let self, self.insertion.accepts(ticket) else { return }
                    self.stopRecording()
                }
            } catch { self.captureFailed(error, ticket: ticket) }
        }
    }

    private func receive(_ chunk: [Float], ticket: UUID) {
        guard insertion.accepts(ticket), [.starting, .recording, .stopping].contains(phase) else { return }
        let remaining = ReduxKeyboardTranscriber.maximumSampleCount - samples.count
        samples.append(contentsOf: chunk.prefix(max(0, remaining)))
        if samples.count == ReduxKeyboardTranscriber.maximumSampleCount, phase == .recording {
            stopRecording()
        }
    }

    private func stopRecording() {
        guard phase == .recording, let ticket = insertion.session, let engine else { return }
        recordingDeadline?.cancel()
        recordingDeadline = nil
        phase = .stopping
        update("Finishing audio…")
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.capture.stop()
                try Task.checkCancellation()
                guard self.insertion.accepts(ticket), self.visible else { return }
                guard self.hasFullAccess else { throw KeyboardError.accessChanged }
                guard self.samples.count >= 1_600,
                      self.samples.contains(where: { abs($0) > 0.001 }) else {
                    throw KeyboardError.noAudio
                }
                try self.requireMemory(megabytes: 32)
                self.phase = .transcribing
                self.update("Transcribing on this iPhone…")
                let audio = self.samples
                self.samples.removeAll(keepingCapacity: false)
                let result = try await engine.transcribe(samples: audio)
                try Task.checkCancellation()
                guard self.visible, self.insertion.accepts(ticket) else { return }
                guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw KeyboardError.noAudio
                }
                guard self.insertion.finish(result, session: ticket) else { return }
                self.preview.text = result
                self.phase = .result
                self.update("Parakeet Redux · on-device result · tap Insert")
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
        inserting = true
        textDocumentProxy.insertText(text)
        inserting = false
        preview.text = ""
        phase = KeyboardSessionRecovery.phaseAfterInsertion(prepared: prepared, releasePending: modelRelease != nil)
        update(prepared ? "Inserted · Parakeet Redux · offline" : "Inserted · Parakeet Redux · offline · tap Prepare for another dictation")
    }

    @objc private func cancelTapped() {
        endSession(unload: phase == .preparing || phase == .transcribing)
        update("Cancelled. Audio and transcript discarded.")
    }

    @objc private func nextKeyboard() {
        endSession(unload: true)
        advanceToNextInputMode()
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
        samples.removeAll(keepingCapacity: false)
        if !keepsResult { preview.text = "" }
        if mustUnload {
            let previousRelease = modelRelease
            let previousEngine = engine
            engine = nil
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
                    self.update(self.status.text ?? "Tap Prepare to load Redux.")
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
        status.text = message
        let busy = ![Phase.idle, .ready, .result].contains(phase)
        record.setTitle(phase == .recording ? "Stop" : (prepared ? "Record" : "Prepare"), for: .normal)
        record.isEnabled = modelRelease == nil && [.idle, .ready, .recording].contains(phase)
        insert.isEnabled = phase == .result
        cancel.isEnabled = (busy && phase != .releasing) || phase == .result
        for button in typingButtons { button.isEnabled = (!busy || phase == .releasing) && phase != .result }
    }

    private func requireMemory(megabytes: Int) throws {
        #if !targetEnvironment(simulator)
        // Provisional admission reserve, not a claim about iOS's extension limit.
        let available = os_proc_available_memory()
        guard available >= megabytes * 1_048_576 else { throw KeyboardError.memory }
        #endif
    }

    private func makeKey(_ title: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.backgroundColor = .secondarySystemBackground
        button.layer.cornerRadius = 5
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        typingButtons.append(button)
        return button
    }

    private func updateKeyLabels() {
        for button in typingButtons {
            guard let label = button.title(for: .normal), label.count == 1,
                  label.first?.isLetter == true else { continue }
            button.setTitle(shifted ? label.uppercased() : label.lowercased(), for: .normal)
        }
    }

    private func type(_ text: String) { textDocumentProxy.insertText(text) }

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
