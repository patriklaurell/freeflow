import Foundation

/// A result is valid only for one visible keyboard session and one unchanged document.
/// Text stays in memory. A UUID alone does not identify a caret: context and callbacks
/// invalidate the ticket too. The prototype always requires an explicit Insert tap.
struct TranscriptInsertionGuard {
    struct Context: Equatable {
        let document: UUID
        let before: String?
        let after: String?
        let selection: String?
    }

    private(set) var session: UUID?
    private var context: Context?
    private var result: String?

    mutating func begin(context: Context) -> UUID {
        let id = UUID()
        session = id
        self.context = context
        result = nil
        return id
    }

    func accepts(_ id: UUID) -> Bool { session == id }

    mutating func finish(_ text: String, session id: UUID) -> Bool {
        guard accepts(id), result == nil else { return false }
        result = text
        return true
    }

    mutating func consume(context current: Context) -> String? {
        guard current == context, let result else { return nil }
        cancel() // Consume before calling the host, whose callbacks may be reentrant.
        return result
    }

    mutating func cancel() {
        session = nil
        context = nil
        result = nil
    }
}
