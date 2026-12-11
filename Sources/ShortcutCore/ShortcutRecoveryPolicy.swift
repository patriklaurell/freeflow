import Foundation

enum ShortcutListenerHealth: String {
    case missing, invalid, disabled, running
}

/// Decides when an already-requested listener may be repaired. It never requests
/// permission and never changes shortcut matching or an active dictation session.
struct ShortcutRecoveryPolicy {
    struct Snapshot {
        var shouldMonitor = true
        var hasCompletedSetup = true
        var hasAccessibility = true
        var listenerHealth: ShortcutListenerHealth = .missing
        var isRecording = false
        var isTranscribing = false
        var hasPendingShortcutStart = false
        var isCapturingShortcut = false
        var isAwaitingMicrophonePermission = false
    }

    enum Reason: String {
        case accessibilityGranted = "accessibility_granted"
        case unhealthyListener = "unhealthy_listener"
    }

    static let retryInterval: TimeInterval = 30
    private var lastAttempt: TimeInterval?
    private var lastAccessibility: Bool?
    private var permissionRecoveryPending = false

    mutating func recordAttempt(now: TimeInterval, hasAccessibility: Bool) {
        lastAttempt = now
        lastAccessibility = hasAccessibility
        permissionRecoveryPending = false
    }

    mutating func reset() {
        self = Self()
    }

    mutating func recoveryReason(for snapshot: Snapshot, now: TimeInterval) -> Reason? {
        if lastAccessibility == false && snapshot.hasAccessibility {
            permissionRecoveryPending = true
        }
        lastAccessibility = snapshot.hasAccessibility
        if !snapshot.hasAccessibility { permissionRecoveryPending = false }

        if snapshot.listenerHealth == .running {
            lastAttempt = nil
            permissionRecoveryPending = false
            return nil
        }
        guard snapshot.shouldMonitor, snapshot.hasCompletedSetup, snapshot.hasAccessibility,
              !snapshot.isRecording, !snapshot.isTranscribing, !snapshot.hasPendingShortcutStart,
              !snapshot.isCapturingShortcut, !snapshot.isAwaitingMicrophonePermission else { return nil }

        let reason: Reason
        if permissionRecoveryPending {
            reason = .accessibilityGranted
        } else {
            if let lastAttempt, now - lastAttempt < Self.retryInterval { return nil }
            reason = .unhealthyListener
        }
        recordAttempt(now: now, hasAccessibility: snapshot.hasAccessibility)
        return reason
    }
}
