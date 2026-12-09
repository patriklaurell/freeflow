import XCTest

final class TranscriptInsertionGuardTests: XCTestCase {
    private func context(_ id: UUID = UUID(), before: String? = "Hello") -> TranscriptInsertionGuard.Context {
        .init(document: id, before: before, after: "", selection: nil)
    }

    func testCancelledAndSupersededResultsCannotBeInserted() {
        var gate = TranscriptInsertionGuard()
        let field = context()
        let old = gate.begin(context: field)
        gate.cancel()
        XCTAssertFalse(gate.finish("Stale", session: old))
        let new = gate.begin(context: field)
        XCTAssertFalse(gate.finish("Stale", session: old))
        XCTAssertTrue(gate.finish("Current", session: new))
        XCTAssertEqual(gate.consume(context: field), "Current")
        XCTAssertNil(gate.consume(context: field))
    }

    func testChangedFieldOrCaretCannotConsumeResult() {
        var gate = TranscriptInsertionGuard()
        let field = context()
        let ticket = gate.begin(context: field)
        XCTAssertTrue(gate.finish("Synthetic", session: ticket))
        XCTAssertNil(gate.consume(context: context()))
        XCTAssertNil(gate.consume(context: context(field.document, before: "Changed")))
        gate.cancel()
        XCTAssertNil(gate.consume(context: field))
    }

    func testLateDuplicateCannotReplaceFinishedResult() {
        var gate = TranscriptInsertionGuard()
        let field = context()
        let ticket = gate.begin(context: field)
        XCTAssertTrue(gate.finish("First", session: ticket))
        XCTAssertFalse(gate.finish("Duplicate", session: ticket))
        XCTAssertEqual(gate.consume(context: field), "First")
    }

    func testAutomaticCompletionConsumesBeforeHostInsertionAndRejectsDuplicates() {
        var gate = TranscriptInsertionGuard()
        let field = context()
        let ticket = gate.begin(context: field)
        let text = gate.finishAndConsume("Synthetic dictation", session: ticket, context: field)
        XCTAssertEqual(text, "Synthetic dictation")
        XCTAssertNil(gate.session, "Reentrant host callbacks must see an already-consumed session")
        XCTAssertNil(gate.finishAndConsume("Duplicate", session: ticket, context: field))
        XCTAssertNil(gate.consume(context: field))
    }

    func testAutomaticCompletionRejectsCancelledAndSupersededRecordings() {
        var gate = TranscriptInsertionGuard()
        let field = context()
        let cancelled = gate.begin(context: field)
        gate.cancel()
        XCTAssertNil(gate.finishAndConsume("Cancelled", session: cancelled, context: field))
        let old = gate.begin(context: field)
        let current = gate.begin(context: field)
        XCTAssertNil(gate.finishAndConsume("Stale", session: old, context: context()))
        XCTAssertTrue(gate.accepts(current), "An old completion must leave the newer recording intact")
        XCTAssertEqual(gate.finishAndConsume("Current", session: current, context: field), "Current")
    }

    func testAutomaticCompletionInvalidatesChangedDocumentCaretAndSelection() {
        let field = context()
        let changes: [TranscriptInsertionGuard.Context] = [
            context(),
            context(field.document, before: "Moved caret"),
            .init(document: field.document, before: field.before, after: "Changed suffix", selection: nil),
            .init(document: field.document, before: field.before, after: field.after, selection: "Changed selection")
        ]
        for changed in changes {
            var gate = TranscriptInsertionGuard()
            let ticket = gate.begin(context: field)
            XCTAssertNil(gate.finishAndConsume("Must not insert", session: ticket, context: changed))
            XCTAssertNil(gate.session)
            XCTAssertNil(gate.consume(context: field), "Returning to the original context cannot revive a rejected result")
        }
    }

    func testAutomaticCompletionAllowsUnchangedUnavailableContext() {
        var gate = TranscriptInsertionGuard()
        let field = TranscriptInsertionGuard.Context(document: UUID(), before: nil, after: nil, selection: nil)
        let ticket = gate.begin(context: field)
        XCTAssertEqual(gate.finishAndConsume("Synthetic text", session: ticket, context: field), "Synthetic text")
    }
}
