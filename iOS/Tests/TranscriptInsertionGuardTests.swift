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
}
