import XCTest

/// Simulator smoke test (v1.4 self-test system): launch the app,
/// walk the four tabs, then open the player on the bundled sample
/// video. Screenshots are attached and exported by CI as artifacts
/// so a human/agent can eyeball the UI without a Mac.
final class SmokeUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTabsAndPlayer() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(
            app.tabBars.buttons["首页"].waitForExistence(timeout: 15),
            "home tab should appear")
        screenshot(app, "01-home")

        for (index, tab) in ["解析", "任务", "我的"].enumerated() {
            let button = app.tabBars.buttons[tab]
            XCTAssertTrue(button.exists, "\(tab) tab exists")
            button.tap()
            Thread.sleep(forTimeInterval: 1)
            screenshot(app, "0\(index + 2)-\(tab)")
        }

        // Player page on the bundled sample video.
        app.terminate()
        app.launchArguments = ["--uitest-player"]
        app.launch()
        Thread.sleep(forTimeInterval: 3)
        screenshot(app, "05-player")
        // Kernel menu proves the triple-kernel UI is present.
        XCTAssertTrue(
            app.buttons.matching(
                NSPredicate(format: "label CONTAINS '内核'"))
                .firstMatch.waitForExistence(timeout: 10),
            "player kernel menu should be visible")
    }
}
