import UIKit
import XCTest

final class CaptureWebKitTests: XCTestCase {
    /// Exercises the real WKWebView origin + main-frame checks and resource wiring.
    /// Only initialization runs: this test must never start/request the microphone.
    @MainActor
    func testBundledPageBecomesReadyWithoutRequestingMicrophone() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 330))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        let capture = WebAudioCapture(webViewHost: host.view)
        defer {
            capture.cancel()
            window.isHidden = true
            window.rootViewController = nil
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !capture.isReady, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(capture.isReady, "Bundled HTML must post ready from the expected secure main-frame origin")
    }
}
