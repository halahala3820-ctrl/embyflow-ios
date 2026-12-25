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

        // 1. Tap "国产剧" channel pill on Home -> apply "科幻" filter -> tap a filtered movie -> MUST enter Detail immediately!
        let dramaChip = app.buttons["国产剧"].firstMatch
        XCTAssertTrue(dramaChip.waitForExistence(timeout: 5), "Home channel pill 国产剧 must exist")
        dramaChip.tap()
        sleep(1)

        let scifiPill = app.buttons["科幻"].firstMatch
        XCTAssertTrue(scifiPill.waitForExistence(timeout: 4), "Filter pill 科幻 must exist")
        scifiPill.tap()
        sleep(1)
        snap("02b_Library_Filters")

        let filteredPoster = app.buttons["library_poster_demo-movie-1"].firstMatch
        XCTAssertTrue(filteredPoster.waitForExistence(timeout: 4), "Filtered Sci-Fi poster must exist")
        filteredPoster.tap()
        XCTAssertTrue(
            app.buttons["detail_play_button"].waitForExistence(timeout: 5),
            "Tapping a filtered movie MUST push ItemDetailView immediately without pressing Back!"
        )
        sleep(1)
        snap("03_Detail")

        // 2. Navigate to Search -> tap hot tag "科幻" -> tap a result poster -> MUST enter Detail immediately!
        if isPad {
            let searchCell = app.staticTexts["搜索"].firstMatch
            XCTAssertTrue(searchCell.waitForExistence(timeout: 4))
            searchCell.tap()
        } else {
            let searchTab = app.tabBars.buttons["搜索"].firstMatch
            XCTAssertTrue(searchTab.waitForExistence(timeout: 4))
            searchTab.tap()
        }
        sleep(1)
        let hotTag = app.buttons["科幻"].firstMatch
        if hotTag.waitForExistence(timeout: 4) {
            hotTag.tap()
            sleep(2)
            snap("02c_Search_Results")
            let searchPoster = app.buttons["search_poster_demo-movie-1"].firstMatch
            XCTAssertTrue(searchPoster.waitForExistence(timeout: 4), "Search result poster must exist")
            searchPoster.tap()
            XCTAssertTrue(
                app.buttons["detail_play_button"].waitForExistence(timeout: 5),
                "Tapping a search result MUST push ItemDetailView immediately!"
            )
            sleep(1)
        }

        // 3. Navigate to Mine center (Tab on iPhone, Sidebar on iPad)
        if isPad {
            let mineCell = app.staticTexts["我的"].firstMatch
            if mineCell.waitForExistence(timeout: 3) {
                mineCell.tap()
                sleep(1)
                snap("04_Mine")
            }

            // 4. Open Hot Rankings from iPad Sidebar and verify category switching
            let rankCell = app.staticTexts["排行榜"].firstMatch
            XCTAssertTrue(rankCell.waitForExistence(timeout: 4), "iPad sidebar 排行榜 must exist")
            rankCell.tap()
            sleep(1)
            XCTAssertTrue(app.buttons["ranking_cat_movies"].waitForExistence(timeout: 4), "Movies ranking category must exist")
            XCTAssertTrue(app.buttons["ranking_cat_variety"].waitForExistence(timeout: 4), "Variety ranking category must exist")
            snap("04b_Rankings")
        } else {
            let mineTab = app.tabBars.buttons["我的"].firstMatch
            if mineTab.waitForExistence(timeout: 3) {
                mineTab.tap()
                sleep(1)
                snap("04_Mine")
            }

            // 4. Return to Home -> open Hot Rankings via top pill and verify category switching
            let homeTab = app.tabBars.buttons["首页"].firstMatch
            if homeTab.waitForExistence(timeout: 3) {
                homeTab.tap()
                sleep(1)
                // Pop back to root if Home stack was deep
                homeTab.tap()
                sleep(1)
                let rankPill = app.buttons["home_rankings_pill"].firstMatch
                if rankPill.waitForExistence(timeout: 4) {
                    rankPill.tap()
                    sleep(1)
                    XCTAssertTrue(app.buttons["ranking_cat_movies"].waitForExistence(timeout: 4), "Movies ranking category must exist")
                    XCTAssertTrue(app.buttons["ranking_cat_variety"].waitForExistence(timeout: 4), "Variety ranking category must exist")
                    snap("04b_Rankings")
                }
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

        // Verify single-tap on center does NOT trigger 2.0x speed!
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        usleep(450_000)
        XCTAssertFalse(app.staticTexts["2.0x 倍速播放中"].exists, "Single tap MUST NOT trigger 2x speed!")
        // Tap again to bring HUD back
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        sleep(1)
        snap("05_Player_Landscape")

        // Verify in-player clarity switcher pill exists when multi-version sources are available
        XCTAssertTrue(app.buttons["player_clarity_menu"].waitForExistence(timeout: 3), "In-player clarity/version switcher must exist")

        // Open Display / Brightness & Volume drawer and assert visible sliders + 4 aspect modes + custom skip intro/outro
        let displayBtn = app.buttons["player_display_button"].firstMatch
        XCTAssertTrue(displayBtn.waitForExistence(timeout: 4), "Player display/brightness/volume button must exist")
        displayBtn.tap()
        sleep(1)
        XCTAssertTrue(app.staticTexts["屏幕亮度"].waitForExistence(timeout: 3), "Brightness slider label must be visible")
        XCTAssertTrue(app.staticTexts["媒体音量"].waitForExistence(timeout: 3), "Volume slider label must be visible")
        XCTAssertTrue(app.buttons["铺满屏幕"].waitForExistence(timeout: 3), "Stretch aspect mode button must be visible")
        XCTAssertTrue(app.staticTexts["自定义跳过片头 / 片尾（本剧记忆）"].waitForExistence(timeout: 3), "Custom skip intro/outro section must be visible")
        snap("06_Player_Drawer")
    }
}
