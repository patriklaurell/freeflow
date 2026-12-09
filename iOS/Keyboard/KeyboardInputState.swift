import UIKit

/// Presentation and literal key input only: no autocorrect or text rewriting.
struct KeyboardInputState {
    enum Page: Equatable { case letters, numbers, symbols }
    enum Shift: Equatable { case off, once, locked }
    enum Action: Equatable {
        case text(String), shift, delete, changePage, changeSymbols, space, returnKey
        case dictate, insert, cancel

        var literalText: String? {
            switch self {
            case .text(let value): return value
            case .space: return " "
            case .returnKey: return "\n"
            default: return nil
            }
        }
    }

    private(set) var page: Page = .letters
    private(set) var shift: Shift = .off
    private var manualShift = false
    private var lastShiftTap: TimeInterval?

    var rows: [[String]] {
        switch page {
        case .letters:
            return [Array("qwertyuiopå"), Array("asdfghjklöä"), Array("zxcvbnm")]
                .map { $0.map(String.init) }
        case .numbers:
            return [Array("1234567890").map(String.init),
                    ["-", "/", ":", ";", "(", ")", "kr", "&", "@", "\""],
                    [".", ",", "?", "!", "'"]]
        case .symbols:
            return [["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
                    ["_", "\\", "|", "~", "<", ">", "€", "£", "¥", "•"],
                    [".", ",", "?", "!", "'"]]
        }
    }

    func displayed(_ text: String) -> String {
        page == .letters && shift != .off ? text.uppercased() : text
    }

    mutating func togglePage() {
        page = page == .letters ? .numbers : .letters
    }

    mutating func toggleSymbols() {
        page = page == .symbols ? .numbers : .symbols
    }

    mutating func tapShift(at time: TimeInterval) {
        if let lastShiftTap, time - lastShiftTap >= 0, time - lastShiftTap < 0.35, shift != .locked {
            shift = .locked
        } else {
            shift = shift == .off ? .once : .off
        }
        lastShiftTap = time
        manualShift = true
    }

    mutating func didInsertLiteral() {
        if shift == .once { shift = .off }
        manualShift = false
        lastShiftTap = nil
    }

    mutating func updateCapitalization(_ type: UITextAutocapitalizationType, before: String?) {
        guard shift != .locked, !manualShift else { return }
        let context = before ?? ""
        let capitalize: Bool
        switch type {
        case .none: capitalize = false
        case .allCharacters: capitalize = true
        case .words: capitalize = context.last?.isWhitespace ?? true
        case .sentences:
            let trailing = context.reversed().prefix(while: \.isWhitespace)
            let preceding = context.trimmingCharacters(in: .whitespacesAndNewlines).last
            capitalize = preceding == nil || trailing.contains("\n") || preceding.map { ".!?…".contains($0) } == true
        @unknown default: capitalize = false
        }
        shift = capitalize ? .once : .off
    }

    static func returnLabel(_ type: UIReturnKeyType) -> String {
        switch type {
        case .go: "Go"
        case .google, .search, .yahoo: "Search"
        case .join: "Join"
        case .next: "Next"
        case .route: "Route"
        case .send: "Send"
        case .done: "Done"
        case .emergencyCall: "Call"
        case .continue: "Continue"
        default: "return"
        }
    }
}
