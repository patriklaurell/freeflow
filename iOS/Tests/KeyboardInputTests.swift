import UIKit
import XCTest

final class KeyboardInputTests: XCTestCase {
    func testSwedishLettersRemainAvailableAcrossNumberAndSymbolPages() {
        var input = KeyboardInputState()
        XCTAssertEqual(input.rows.map { $0.joined() }, ["qwertyuiopå", "asdfghjklöä", "zxcvbnm"])
        input.togglePage()
        XCTAssertEqual(input.rows[0].joined(), "1234567890")
        input.toggleSymbols()
        XCTAssertEqual(input.page, .symbols)
        XCTAssertTrue(input.rows[1].contains("€"))
        input.togglePage()
        XCTAssertEqual(input.page, .letters)
        XCTAssertEqual(input.rows[0].last, "å")
    }

    func testShiftAppliesToSwedishLettersAndSingleUseResetsAfterInsertion() {
        var input = KeyboardInputState()
        input.tapShift(at: 1)
        XCTAssertEqual(input.displayed("åäö"), "ÅÄÖ")
        input.didInsertLiteral()
        XCTAssertEqual(input.displayed("åäö"), "åäö")
        input.tapShift(at: 2)
        input.tapShift(at: 2.2)
        XCTAssertEqual(input.shift, .locked)
        input.didInsertLiteral()
        input.updateCapitalization(.none, before: "word")
        XCTAssertEqual(input.displayed("ö"), "Ö")
        input.tapShift(at: 3)
        XCTAssertEqual(input.shift, .off)
    }

    func testHostCapitalizationCanBeOverriddenUntilTheNextLiteralKey() {
        var input = KeyboardInputState()
        input.updateCapitalization(.sentences, before: "")
        XCTAssertEqual(input.shift, .once)
        input.tapShift(at: 1)
        input.updateCapitalization(.sentences, before: "")
        XCTAssertEqual(input.shift, .off)
        input.didInsertLiteral()
        input.updateCapitalization(.sentences, before: "hello\n")
        XCTAssertEqual(input.shift, .once)
        input.updateCapitalization(.none, before: "")
        XCTAssertEqual(input.shift, .off)
    }

    func testBrandedSpaceAndHostReturnLabelsDoNotChangeInsertedText() {
        XCTAssertEqual(KeyboardInputState.Action.space.literalText, " ")
        XCTAssertEqual(KeyboardInputState.returnLabel(.send), "Send")
        XCTAssertEqual(KeyboardInputState.returnLabel(.search), "Search")
        XCTAssertEqual(KeyboardInputState.Action.returnKey.literalText, "\n")
        XCTAssertNil(KeyboardInputState.Action.changePage.literalText)
        XCTAssertNil(KeyboardInputState.Action.shift.literalText)
    }
}

@MainActor
final class KeyboardSurfaceTests: XCTestCase {
    func testEmptyPreviewIsCollapsedAndResultIsShownOnlyWhenPresent() {
        let surface = KeyboardSurfaceView()
        let normal = surface.preferredHeight
        surface.render(.init(status: "Ready"))
        XCTAssertEqual(surface.preferredHeight, normal)
        surface.render(.init(status: "Ready to insert", showsCancel: true, showsInsert: true,
                             typingEnabled: false, previewText: "Synthetic transcript"))
        XCTAssertEqual(surface.preferredHeight, normal + 88)
        surface.render(.init(status: "Inserted"))
        XCTAssertEqual(surface.preferredHeight, normal)
    }

    func testNarrowPhoneLayoutKeepsKeysInsideBoundsAndSpaceIsAccessible() throws {
        let surface = KeyboardSurfaceView()
        surface.frame = CGRect(x: 0, y: 0, width: 320, height: surface.preferredHeight)
        surface.setInputState(KeyboardInputState(), needsGlobe: true, returnLabel: "Send")
        surface.layoutIfNeeded()
        let buttons = surface.subviews.compactMap { $0 as? UIButton }.filter { !$0.isHidden }
        for button in buttons {
            XCTAssertGreaterThanOrEqual(button.frame.minX, 0)
            XCTAssertLessThanOrEqual(button.frame.maxX, 320.01)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
        }
        let space = try XCTUnwrap(buttons.first { $0.accessibilityIdentifier == "key.space" })
        XCTAssertEqual(space.title(for: .normal), "FreeFlow")
        XCTAssertEqual(space.accessibilityLabel, "Space")
        XCTAssertGreaterThanOrEqual(space.frame.width, 44)
        var events: [KeyboardInputState.Action] = []
        surface.onAction = { events.append($0) }
        space.sendActions(for: .touchUpInside)
        let returnKey = try XCTUnwrap(buttons.first { $0.accessibilityIdentifier == "key.return" })
        returnKey.sendActions(for: .touchUpInside)
        XCTAssertEqual(events, [.space, .returnKey])
    }

    func testGlobeVisibilityFollowsHostAndTypingDoesNotDependOnFullAccess() throws {
        let surface = KeyboardSurfaceView()
        surface.render(.init(status: "Enable Full Access to dictate", primaryEnabled: false))
        surface.setInputState(KeyboardInputState(), needsGlobe: false, returnLabel: "return")
        let globe = try XCTUnwrap(surface.subviews.first { $0.accessibilityIdentifier == "key.globe" })
        XCTAssertTrue(globe.isHidden)
        let letter = try XCTUnwrap(surface.subviews.compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "key.a" })
        XCTAssertTrue(letter.isEnabled)
        surface.setInputState(KeyboardInputState(), needsGlobe: true, returnLabel: "return")
        XCTAssertFalse(globe.isHidden)
    }
}
