import Foundation

enum ShortcutRecoveryPolicyTests {
    static func run() {
        for health in [ShortcutListenerHealth.missing, .invalid, .disabled] {
            var policy = ShortcutRecoveryPolicy()
            let state = ShortcutRecoveryPolicy.Snapshot(listenerHealth: health)
            TestSupport.expect(policy.recoveryReason(for: state, now: 0) == .unhealthyListener,
                               "Recover each unhealthy listener state while idle and authorized")
            TestSupport.expect(policy.recoveryReason(for: state, now: 29) == nil,
                               "Do not repeatedly retry a persistent failure")
            TestSupport.expect(policy.recoveryReason(for: state, now: 30) == .unhealthyListener,
                               "Retry persistent failure after the bounded cooldown")
        }

        var policy = ShortcutRecoveryPolicy()
        let healthy = ShortcutRecoveryPolicy.Snapshot(listenerHealth: .running)
        for now in [0.0, 5.0, 35.0, 100.0] {
            TestSupport.expect(policy.recoveryReason(for: healthy, now: now) == nil,
                               "Never reset a healthy listener")
        }

        for keyPath in [\ShortcutRecoveryPolicy.Snapshot.isRecording, \.isTranscribing,
                        \.hasPendingShortcutStart, \.isCapturingShortcut, \.isAwaitingMicrophonePermission] {
            var policy = ShortcutRecoveryPolicy()
            var state = ShortcutRecoveryPolicy.Snapshot()
            state[keyPath: keyPath] = true
            TestSupport.expect(policy.recoveryReason(for: state, now: 0) == nil,
                               "Never reset the listener during an active or suspended session")
            state[keyPath: keyPath] = false
            TestSupport.expect(policy.recoveryReason(for: state, now: 1) == .unhealthyListener,
                               "A deferred idle repair does not spend its retry budget")
        }
        for keyPath in [\ShortcutRecoveryPolicy.Snapshot.shouldMonitor, \.hasCompletedSetup, \.hasAccessibility] {
            var policy = ShortcutRecoveryPolicy()
            var state = ShortcutRecoveryPolicy.Snapshot()
            state[keyPath: keyPath] = false
            TestSupport.expect(policy.recoveryReason(for: state, now: 0) == nil,
                               "Never bypass setup, explicit stop, or denied permission")
        }

        policy = ShortcutRecoveryPolicy()
        policy.recordAttempt(now: 0, hasAccessibility: false)
        var state = ShortcutRecoveryPolicy.Snapshot(isRecording: true)
        TestSupport.expect(policy.recoveryReason(for: state, now: 1) == nil,
                           "A new permission grant must wait for idle")
        state.isRecording = false
        TestSupport.expect(policy.recoveryReason(for: state, now: 2) == .accessibilityGranted,
                           "Remember the grant and retry promptly once idle")
        TestSupport.expect(policy.recoveryReason(for: state, now: 3) == nil,
                           "A permission grant permits only one immediate retry")
        TestSupport.expect(policy.recoveryReason(for: healthy, now: 4) == nil,
                           "Healthy observation clears the failed-outage cooldown")
        TestSupport.expect(policy.recoveryReason(for: state, now: 5) == .unhealthyListener,
                           "A new outage can recover promptly")
        policy.reset()
        TestSupport.expect(policy.recoveryReason(for: state, now: 6) == .unhealthyListener,
                           "Explicit stop/start resets recovery bookkeeping")
    }
}
