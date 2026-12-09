import UIKit
import XCTest

@MainActor
final class KeyboardSurfaceViewTests: XCTestCase {
    func testBrandedSpacebarStillEmitsOnlyASpace() throws {
        let surface = KeyboardSurfaceView()
        surface.frame = CGRect(x: 0, y: 0, width: 393, height: surface.preferredHeight)
        surface.layoutIfNeeded()
        let space = try XCTUnwrap(buttons(in: surface).first { $0.accessibilityIdentifier == "key.space" })
        XCTAssertEqual(space.title(for: .normal), "FreeFlow")
        XCTAssertEqual(space.accessibilityLabel, "Space")
        var emitted: KeyboardInputState.Action?
        surface.onAction = { emitted = $0 }
        space.sendActions(for: .touchUpInside)
        XCTAssertEqual(emitted, .space)
        XCTAssertEqual(emitted?.literalText, " ")
    }

    func testResultPresentationProtectsTypingAndClearsOldPreview() throws {
        let surface = KeyboardSurfaceView()
        let compactHeight = surface.preferredHeight
        surface.render(.init(status: "Result ready", showsCancel: true, showsInsert: true,
                             typingEnabled: false, previewText: "A synthetic test result."))
        let preview = try XCTUnwrap(surface.subviews.compactMap { $0 as? UITextView }.first)
        XCTAssertFalse(preview.isHidden)
        XCTAssertGreaterThan(surface.preferredHeight, compactHeight)
        let controls = buttons(in: surface)
        XCTAssertFalse(try XCTUnwrap(controls.first { $0.accessibilityIdentifier == "key.space" }).isEnabled)
        XCTAssertTrue(try XCTUnwrap(controls.first { $0.accessibilityIdentifier == "key.globe" }).isEnabled)
        let insert = try XCTUnwrap(controls.first { $0.accessibilityLabel == "Insert transcript" })
        XCTAssertFalse(insert.isHidden)
        var emitted: KeyboardInputState.Action?
        surface.onAction = { emitted = $0 }
        insert.sendActions(for: .touchUpInside)
        XCTAssertEqual(emitted, .insert)
        surface.render(.init(status: "Ready"))
        XCTAssertTrue(preview.isHidden)
        XCTAssertTrue(preview.text?.isEmpty != false)
        XCTAssertTrue(insert.isHidden)
        XCTAssertEqual(surface.preferredHeight, compactHeight)
    }

    func testPhoneLayoutsAndLightDarkRenderings() throws {
        for width: CGFloat in [320, 393, 430] {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 450))
                let host = UIViewController()
                window.rootViewController = host
                window.overrideUserInterfaceStyle = style
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                let surface = KeyboardSurfaceView()
                host.view.addSubview(surface)
                surface.render(.init(status: "Parakeet v3 · On device"))
                surface.frame = CGRect(x: 0, y: 0, width: width, height: surface.preferredHeight)
                host.view.layoutIfNeeded()
                surface.layoutIfNeeded()
                for button in buttons(in: surface) where !button.isHidden {
                    XCTAssertGreaterThanOrEqual(button.frame.minX, -0.5)
                    XCTAssertLessThanOrEqual(button.frame.maxX, width + 0.5)
                    XCTAssertGreaterThanOrEqual(button.frame.minY, 0)
                    XCTAssertLessThanOrEqual(button.frame.maxY, surface.bounds.height + 0.5)
                    XCTAssertGreaterThanOrEqual(button.frame.height, 44)
                }
                if width == 393 {
                    attach(surface, name: style == .light ? "FreeFlow-keyboard-light" : "FreeFlow-keyboard-dark")
                    surface.render(.init(status: "Parakeet v3 · Result ready", showsCancel: true,
                                         showsInsert: true, typingEnabled: false,
                                         previewText: "Jag vill boka ett möte på fredag efter lunch."))
                    surface.frame.size.height = surface.preferredHeight
                    surface.layoutIfNeeded()
                    attach(surface, name: style == .light ? "FreeFlow-result-light" : "FreeFlow-result-dark")
                }
            }
        }
    }

    private func buttons(in view: UIView) -> [UIButton] {
        view.subviews.flatMap { child in
            (child as? UIButton).map { [$0] } ?? buttons(in: child)
        }
    }

    private func attach(_ view: UIView, name: String) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { context in
            view.layer.render(in: context.cgContext)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
