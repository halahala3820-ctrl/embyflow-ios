import XCTest

final class EmbyFlowScreenshotTests: XCTestCase {
    @MainActor
    func testCaptureInitialScreen() {
        let app = XCUIApplication()
        app.launch()

        // Capture launch / login screen on both iPhone and iPad simulators for visual inspection on Windows.
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "LaunchScreen-\(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    }
}
