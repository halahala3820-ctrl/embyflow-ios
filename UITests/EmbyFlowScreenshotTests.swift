import XCTest

/// Full-page visual & layout verification suite executed on BOTH
/// iPhone 16 Pro (Portrait + Landscape) and iPad Pro 11-inch (Landscape).
final class EmbyFlowScreenshotTests: XCTestCase {
    private var devicePrefix: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    private func snap(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "\(devicePrefix)_\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func test01_LoginScreen() {
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        sleep(1)
        snap("01_Login")
    }

    @MainActor
    func test02_FullAppFlowAndAdaptiveLayout() {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait

        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing-demo"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        sleep(2)
        snap("02_Home")

        // Tap "国产剧" channel pill on Home to verify Multi-Dimensional Library Filter Bar
        let dramaChip = app.buttons["国产剧"].firstMatch
        if dramaChip.waitForExistence(timeout: 3) {
            dramaChip.tap()
            sleep(2)
            snap("02b_Library_Filters")
            let backBtn = app.navigationBars.buttons.element(boundBy: 0)
            if backBtn.exists {
                backBtn.tap()
                sleep(1)
            }
        }

        // Open Movie Detail (4K Dolby Vision + Multi-version + Cast)
        let detailBtn = app.buttons["hero_detail_button"].firstMatch
        if detailBtn.waitForExistence(timeout: 5) {
            detailBtn.tap()
            sleep(2)
            snap("03_Detail")
        }

        // Navigate to Mine center (Tab on iPhone, Sidebar on iPad)
        if isPad {
            let mineCell = app.staticTexts["我的"].firstMatch
            if mineCell.waitForExistence(timeout: 3) {
                mineCell.tap()
                sleep(1)
                snap("04_Mine")
            }
        } else {
            let mineTab = app.tabBars.buttons["我的"].firstMatch
            if mineTab.waitForExistence(timeout: 3) {
                mineTab.tap()
                sleep(1)
                snap("04_Mine")
            }
        }
    }

    @MainActor
    func test03_LandscapePlayerAndSideDrawer() {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing-demo", "--ui-testing-open-player"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        sleep(2)
        snap("05_Player_Landscape")

        // Open Tracks / Danmaku side drawer and capture layout
        let tracksBtn = app.buttons["player_tracks_button"].firstMatch
        if tracksBtn.waitForExistence(timeout: 4) {
            tracksBtn.tap()
            sleep(1)
            snap("06_Player_Drawer")
        }
    }
}
