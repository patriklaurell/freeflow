import XCTest

final class KeyboardSessionRecoveryTests: XCTestCase {
    private typealias Recovery = KeyboardSessionRecovery

    private func context() -> TranscriptInsertionGuard.Context {
        .init(document: UUID(), before: "Synthetic field", after: "", selection: nil)
    }

    func testIdleModelReleaseAfterInsertionAllowsPreparationOnlyAfterRelease() {
        var insertion = TranscriptInsertionGuard()
        let action = Recovery.memoryAction(phase: .ready, hasModel: true, releasePending: false)
        XCTAssertEqual(action, .unloadIdleModel)
        var phase = Recovery.endSession(
            insertion: &insertion, preservingResult: action.preservesResult,
            prepared: false, releasePending: true
        )
        XCTAssertEqual(phase, .releasing)
        XCTAssertFalse(Recovery.canPrepare(phase: phase, releasePending: true))
        phase = Recovery.phaseAfterModelRelease(phase)
        XCTAssertEqual(phase, .idle)
        XCTAssertTrue(Recovery.canPrepare(phase: phase, releasePending: false))
    }

    func testCompletedResultSurvivesWarningAndModelReleaseUntilExplicitInsert() {
        var insertion = TranscriptInsertionGuard()
        let field = context()
        let ticket = insertion.begin(context: field)
        XCTAssertTrue(insertion.finish("Synthetic result", session: ticket))
        let action = Recovery.memoryAction(phase: .result, hasModel: true, releasePending: false)
        XCTAssertEqual(action, .preserveResult)
        var phase = Recovery.endSession(
            insertion: &insertion, preservingResult: action.preservesResult,
            prepared: false, releasePending: true
        )
        XCTAssertEqual(phase, .result)
        XCTAssertTrue(insertion.accepts(ticket))
        XCTAssertFalse(Recovery.canPrepare(phase: phase, releasePending: true))
        phase = Recovery.phaseAfterModelRelease(phase)
        XCTAssertEqual(phase, .result)
        XCTAssertTrue(insertion.accepts(ticket))
        XCTAssertEqual(insertion.consume(context: field), "Synthetic result")
        XCTAssertNil(insertion.consume(context: field))
    }

    func testInsertDuringReleaseWaitsForReleaseAndDoesNotRestoreOldResult() {
        var insertion = TranscriptInsertionGuard()
        let field = context()
        let ticket = insertion.begin(context: field)
        XCTAssertTrue(insertion.finish("Synthetic result", session: ticket))
        var phase = Recovery.endSession(
            insertion: &insertion, preservingResult: true, prepared: false, releasePending: true
        )
        XCTAssertEqual(phase, .result)
        XCTAssertEqual(insertion.consume(context: field), "Synthetic result")
        phase = Recovery.phaseAfterInsertion(prepared: false, releasePending: true)
        XCTAssertEqual(phase, .releasing)
        XCTAssertFalse(insertion.accepts(ticket))
        XCTAssertFalse(Recovery.canPrepare(phase: phase, releasePending: true))
        phase = Recovery.phaseAfterModelRelease(phase)
        XCTAssertEqual(phase, .idle)
        XCTAssertNil(insertion.consume(context: field))
        XCTAssertFalse(insertion.finish("Late result", session: ticket))
    }

    func testRepeatedWarningDoesNotDiscardResultOrReplaceUsefulStatus() {
        for phase in [Recovery.Phase.result, .releasing] {
            let action = Recovery.memoryAction(phase: phase, hasModel: false, releasePending: true)
            XCTAssertEqual(action, .unchanged)
            XCTAssertNil(action.message)
        }
        // A subsequent warning after release also has nothing further to free.
        for phase in [Recovery.Phase.result, .idle] {
            let action = Recovery.memoryAction(phase: phase, hasModel: false, releasePending: false)
            XCTAssertEqual(action, .unchanged)
            XCTAssertNil(action.message)
        }
        // An existing preparation error stays visible if its empty engine is purged.
        let action = Recovery.memoryAction(phase: .idle, hasModel: true, releasePending: false)
        XCTAssertEqual(action, .unloadKeepingStatus)
        XCTAssertNil(action.message)
    }

    func testMemoryWarningInterruptsActiveWorkAndRejectsLateTranscripts() {
        for activePhase in [Recovery.Phase.preparing, .starting, .recording, .stopping, .transcribing] {
            var insertion = TranscriptInsertionGuard()
            let field = context()
            let ticket = insertion.begin(context: field)
            let action = Recovery.memoryAction(phase: activePhase, hasModel: true, releasePending: false)
            XCTAssertEqual(action, activePhase == .preparing ? .interruptPreparation : .interruptDictation)
            let phase = Recovery.endSession(
                insertion: &insertion, preservingResult: action.preservesResult,
                prepared: false, releasePending: true
            )
            XCTAssertEqual(phase, .releasing)
            XCTAssertFalse(insertion.accepts(ticket))
            XCTAssertFalse(insertion.finish("Late transcript", session: ticket))
            XCTAssertNil(insertion.consume(context: field))
            XCTAssertFalse(Recovery.canPrepare(phase: phase, releasePending: true))
        }
    }

    func testDocumentChangeOrDismissalStillInvalidatesPreservedResult() {
        var insertion = TranscriptInsertionGuard()
        let field = context()
        let ticket = insertion.begin(context: field)
        XCTAssertTrue(insertion.finish("Synthetic result", session: ticket))
        _ = Recovery.endSession(
            insertion: &insertion, preservingResult: true, prepared: false, releasePending: true
        )
        // Normal endSession calls, including document changes and dismissal,
        // never opt into the memory-warning exception for completed results.
        let phase = Recovery.endSession(
            insertion: &insertion, preservingResult: false, prepared: false, releasePending: true
        )
        XCTAssertEqual(phase, .releasing)
        XCTAssertFalse(insertion.accepts(ticket))
        XCTAssertNil(insertion.consume(context: field))
        XCTAssertFalse(insertion.finish("Late result", session: ticket))
        XCTAssertEqual(Recovery.phaseAfterModelRelease(phase), .idle)
    }

    func testReleaseBarrierWinsEvenIfPhaseWasOtherwiseReady() {
        for phase in [Recovery.Phase.ready, .idle] {
            XCTAssertFalse(Recovery.canPrepare(phase: phase, releasePending: true))
            XCTAssertTrue(Recovery.canPrepare(phase: phase, releasePending: false))
        }
        XCTAssertEqual(Recovery.phaseAfterInsertion(prepared: true, releasePending: true), .releasing)
    }
}
