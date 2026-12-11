// Capture architecture adapted from stephancill/ios-keyboard-dictation, MIT.
// Copyright (c) 2026 Stephan Cilliers. See iOS/ThirdPartyNotices/KeyboardCapture-MIT.txt.

import Foundation
import UIKit
import WebKit

/// A local WebKit microphone bridge. No recognition or network service runs here.
/// The keyboard owner must cancel on disappearance and enforce its recording limit.
@MainActor
final class WebAudioCapture: NSObject {
    static let sampleRate = 16_000
    private static let origin = "freeflow-keyboard-capture.invalid"
    private static let baseURL = URL(string: "https://\(origin)/")!

    enum CaptureError: LocalizedError {
        case alreadyRecording, missingResource, startupTimedOut, stopTimedOut
        case microphoneUnavailable, interrupted, invalidPacket, webContentTerminated

        var errorDescription: String? {
            switch self {
            case .alreadyRecording: "A recording is already in progress."
            case .missingResource: "The keyboard's microphone resource is missing."
            case .startupTimedOut: "The microphone did not start. Try again."
            case .stopTimedOut: "The microphone did not finish stopping. Please record again."
            case .microphoneUnavailable: "The microphone is unavailable. Check microphone permission in the app."
            case .interrupted: "Recording was interrupted. Please try again."
            case .invalidPacket: "Recording was interrupted because audio arrived out of order."
            case .webContentTerminated: "The microphone process stopped. Please try again."
            }
        }
    }

    private enum Phase { case starting, recording, stopping }

    private final class Session {
        let id: UUID
        let onSamples: ([Float]) -> Void
        let onFailure: (Error) -> Void
        var packets: CapturePacketStream
        var phase: Phase = .starting
        var didRequestStart = false
        var startup: CheckedContinuation<Void, Error>?
        var stopWaiters: [CheckedContinuation<Void, Error>] = []

        init(id: UUID, onSamples: @escaping ([Float]) -> Void, onFailure: @escaping (Error) -> Void) {
            self.id = id
            self.onSamples = onSamples
            self.onFailure = onFailure
            packets = CapturePacketStream(sessionID: id)
        }
    }

    private let webView: WKWebView
    private var session: Session?
    private var pageIsReady = false
    private var resettingMicrophone = false
    private var microphoneResetID = UUID()
    private var resourceIsMissing = false
    private var heartbeat: Task<Void, Never>?
    private var startupDeadline: Task<Void, Never>?
    private var stopDeadline: Task<Void, Never>?

    /// Initialization probe; becoming ready never requests microphone access.
    var isReady: Bool { pageIsReady }

    init(webViewHost: UIView) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        super.init()
        configuration.userContentController.add(CaptureMessageHandler(target: self), name: "capture")
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.alpha = 0.01
        webView.isOpaque = false
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        // WebKit must remain attached to the keyboard's window while capturing.
        webViewHost.addSubview(webView)
        webViewHost.sendSubviewToBack(webView)
        loadPage()
    }

    /// Returns after capture has started, not merely after the start command was sent.
    func start(
        sessionID: UUID,
        onSamples: @escaping ([Float]) -> Void,
        onFailure: @escaping (Error) -> Void
    ) async throws {
        try Task.checkCancellation()
        guard session == nil else { throw CaptureError.alreadyRecording }
        guard !resourceIsMissing else { throw CaptureError.missingResource }
        let current = Session(id: sessionID, onSamples: onSamples, onFailure: onFailure)
        session = current
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                current.startup = continuation
                startupDeadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard let self, self.session?.id == sessionID else { return }
                    self.fail(CaptureError.startupTimedOut)
                }
                requestStartIfReady()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.session?.id == sessionID else { return }
                self?.cancel()
            }
        }
    }

    /// Drains all sequenced PCM through the final JS acknowledgment before returning.
    func stop() async throws {
        guard let current = session else { return }
        let id = current.id
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                current.stopWaiters.append(continuation)
                guard current.phase != .stopping else { return }
                current.phase = .stopping
                startupDeadline?.cancel()
                current.startup?.resume(throwing: CancellationError())
                current.startup = nil
                stopDeadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard let self, self.session?.id == id else { return }
                    self.fail(CaptureError.stopTimedOut)
                }
                if current.didRequestStart {
                    evaluate("window.FreeFlowCapture.stop('\(id.uuidString)'); void 0", sessionID: id)
                } else {
                    finishStopping()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.session?.id == id else { return }
                self?.cancel()
            }
        }
    }

    /// Discards pending audio. Cancellation never invokes the failure callback.
    func cancel() {
        guard let current = session else {
            deactivateMicrophone()
            return
        }
        session = nil
        stopTimers()
        webView.evaluateJavaScript("window.FreeFlowCapture.cancel('\(current.id.uuidString)'); void 0", completionHandler: nil)
        deactivateMicrophone()
        current.startup?.resume(throwing: CancellationError())
        current.stopWaiters.forEach { $0.resume(throwing: CancellationError()) }
    }

    private func loadPage() {
        pageIsReady = false
        let bundle = Bundle(for: WebAudioCapture.self)
        let url = bundle.url(forResource: "capture", withExtension: "html")
            ?? bundle.url(forResource: "capture", withExtension: "html", subdirectory: "Resources")
        guard let url, let html = try? String(contentsOf: url, encoding: .utf8) else {
            resourceIsMissing = true
            return
        }
        resourceIsMissing = false
        webView.loadHTMLString(html, baseURL: Self.baseURL)
    }

    private func requestStartIfReady() {
        guard pageIsReady, !resettingMicrophone, let current = session,
              current.phase == .starting, !current.didRequestStart else { return }
        current.didRequestStart = true
        let id = current.id
        evaluate("window.FreeFlowCapture.start('\(id.uuidString)'); void 0", sessionID: id)
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.session?.id == id else { return }
                self.evaluate("window.FreeFlowCapture.heartbeat('\(id.uuidString)'); void 0", sessionID: id)
            }
        }
    }

    private func evaluate(_ script: String, sessionID: UUID) {
        webView.evaluateJavaScript(script) { [weak self] _, error in
            guard let self, self.session?.id == sessionID, error != nil else { return }
            self.fail(CaptureError.interrupted)
        }
    }

    fileprivate func receive(_ message: WKScriptMessage) {
        guard message.name == "capture", message.webView === webView,
              message.frameInfo.isMainFrame,
              Self.isExpectedOrigin(message.frameInfo.securityOrigin),
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        if type == "ready" {
            pageIsReady = true
            requestStartIfReady()
            return
        }
        guard let current = session, body["sessionID"] as? String == current.id.uuidString else { return }
        switch type {
        case "started":
            guard current.phase == .starting else { return }
            current.phase = .recording
            startupDeadline?.cancel()
            current.startup?.resume()
            current.startup = nil
        case "audio":
            guard current.phase != .starting else { return fail(CaptureError.invalidPacket) }
            do {
                if let samples = try current.packets.consume(body) { current.onSamples(samples) }
            } catch {
                fail(CaptureError.invalidPacket)
            }
        case "stopped":
            guard current.phase == .stopping else { return fail(CaptureError.interrupted) }
            do {
                if try current.packets.acceptFinal(body) { finishStopping() }
            } catch {
                fail(CaptureError.invalidPacket)
            }
        case "failed":
            fail(body["reason"] as? String == "microphone-unavailable"
                 ? CaptureError.microphoneUnavailable : CaptureError.interrupted)
        default:
            fail(CaptureError.invalidPacket)
        }
    }

    private func finishStopping() {
        guard let current = session else { return }
        session = nil
        stopTimers()
        deactivateMicrophone()
        current.stopWaiters.forEach { $0.resume() }
    }

    private func fail(_ error: Error) {
        guard let current = session else { return }
        session = nil
        stopTimers()
        webView.evaluateJavaScript("window.FreeFlowCapture.cancel('\(current.id.uuidString)'); void 0", completionHandler: nil)
        deactivateMicrophone()
        let wasStarting = current.startup != nil
        current.startup?.resume(throwing: error)
        current.stopWaiters.forEach { $0.resume(throwing: error) }
        // Start errors are delivered by throws. The callback reports failures after start.
        if !wasStarting { current.onFailure(error) }
    }

    private func stopTimers() {
        heartbeat?.cancel()
        startupDeadline?.cancel()
        stopDeadline?.cancel()
        heartbeat = nil
        startupDeadline = nil
        stopDeadline = nil
    }

    private func deactivateMicrophone() {
        // A rapid cancel/start must not let a delayed WebKit stop turn off the
        // new session. Its start waits for this completion (within its 5 s deadline).
        let resetID = UUID()
        microphoneResetID = resetID
        resettingMicrophone = true
        webView.setMicrophoneCaptureState(.none) { [weak self] in
            guard let self, self.microphoneResetID == resetID else { return }
            self.resettingMicrophone = false
            self.requestStartIfReady()
        }
    }

    private static func isExpectedOrigin(_ origin: WKSecurityOrigin) -> Bool {
        origin.protocol == "https" && origin.host == Self.origin && (origin.port == 0 || origin.port == 443)
    }
}

extension WebAudioCapture: WKUIDelegate, WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        let allowed = type == .microphone && frame.isMainFrame
            && Self.isExpectedOrigin(origin) && Self.isExpectedOrigin(frame.securityOrigin)
            && session?.phase == .starting
        decisionHandler(allowed ? .grant : .deny)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let url = navigationAction.request.url
        let isBundledPage = url == Self.baseURL || url?.absoluteString == "about:blank"
        decisionHandler(isBundledPage && navigationAction.targetFrame?.isMainFrame != false ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail(CaptureError.webContentTerminated)
        loadPage()
    }
}

@MainActor
private final class CaptureMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WebAudioCapture?
    init(target: WebAudioCapture) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.receive(message)
    }
}

/// Pure protocol validation, also compiled into the capture unit tests.
struct CapturePacketStream {
    enum PacketError: Error { case invalid }
    let sessionID: UUID
    private(set) var nextSequence = 0
    private(set) var totalSamples = 0
    private static let maximumPacketSamples = 4_096

    mutating func consume(_ message: [String: Any]) throws -> [Float]? {
        guard message["sessionID"] as? String == sessionID.uuidString else { return nil }
        guard message["type"] as? String == "audio",
              Self.integer(message["sampleRate"]) == 16_000,
              Self.integer(message["sequence"]) == nextSequence,
              let count = Self.integer(message["sampleCount"]), (1...Self.maximumPacketSamples).contains(count),
              let encoded = message["data"] as? String,
              encoded.utf8.count <= ((Self.maximumPacketSamples * 2 + 2) / 3) * 4,
              let data = Data(base64Encoded: encoded), data.count == count * 2 else { throw PacketError.invalid }
        var samples: [Float] = []
        samples.reserveCapacity(count)
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for offset in stride(from: 0, to: bytes.count, by: 2) {
                let bits = UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
                samples.append(Float(Int16(bitPattern: bits)) / 32_768)
            }
        }
        nextSequence += 1
        totalSamples += count
        return samples
    }

    func acceptFinal(_ message: [String: Any]) throws -> Bool {
        guard message["sessionID"] as? String == sessionID.uuidString else { return false }
        guard message["type"] as? String == "stopped",
              Self.integer(message["nextSequence"]) == nextSequence,
              Self.integer(message["totalSamples"]) == totalSamples else { throw PacketError.invalid }
        return true
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= 0, value < Double(Int.max), value.rounded(.towardZero) == value else { return nil }
        return Int(value)
    }
}
