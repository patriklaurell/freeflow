import Foundation

enum CleanupDiagnosticTests {
    static func run() {
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let failure = CleanupFailure(stage: .outputValidation, reason: .numbersChanged)
        let event = CleanupDiagnosticEvent(attempt: id, outcome: .failed,
            elapsedMilliseconds: 1250, failure: failure)
        TestSupport.expectEqual(event.message,
            "cleanup outcome=failed attempt=00000000-0000-0000-0000-000000000001 model=qwen3.5-4b-4bit elapsed_ms=1250 stage=output_validation reason=numbers_changed")
        TestSupport.expectEqual(failure.userFacingReason, "The model changed a number or its formatting")
        let cancelled = CleanupDiagnosticEvent(attempt: id, outcome: .cancelled, elapsedMilliseconds: -1)
        TestSupport.expect(cancelled.message.contains("elapsed_ms=0 stage=none reason=none"),
            "Cancellation diagnostics do not report a content or generation failure")

        // A deliberately invalid synthetic response must never become an error message.
        let marker = "SYNTHETIC_PRIVATE_RESPONSE_7B9E"
        do {
            _ = try CleanupPolicy.validated(marker, original: "The bicycle is outside.")
            TestSupport.expect(false, "Malformed response must be rejected")
        } catch let error as CleanupFailure {
            TestSupport.expectEqual(error.stage, .outputValidation)
            TestSupport.expectEqual(error.reason, .invalidJSON)
            let logged = CleanupDiagnosticEvent(attempt: id, outcome: .failed,
                elapsedMilliseconds: 12, failure: error).message
            TestSupport.expect(!logged.contains(marker), "Failure logs omit model response data")
            TestSupport.expect(!error.localizedDescription.contains(marker), "History status omits response data")
        } catch {
            TestSupport.expect(false, "Validation must expose a fixed typed failure")
        }
        print("Cleanup diagnostics tests passed")
    }
}
