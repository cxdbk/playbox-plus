import UIKit
import XCTest

/// Simulator smoke test (v1.4 self-test system): launch the app,
/// walk the four tabs, then open the player on the bundled sample
/// video. Screenshots are attached and exported by CI as artifacts
/// so a human/agent can eyeball the UI without a Mac.
final class SmokeUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Screenshot names carry the device family so iPhone and iPad
    /// artifacts never collide (v1.5 iPad canvas self-test).
    private var devicePrefix: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    }

    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "\(devicePrefix)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(_ app: XCUIApplication,
                         _ identifier: String) -> XCUIElement {
        // firstMatch: SwiftUI containers (e.g. DisclosureGroup label)
        // can surface the same accessibilityIdentifier on both the
        // control and its inner text, and reading .label on a
        // multi-match query fails the test (CI run #19,
        // diagnostics-toggle). Identifiers are unique by design,
        // so the first match is the intended element.
        app.descendants(matching: .any)[identifier].firstMatch
    }

    private func scrollUntilHittable(_ app: XCUIApplication,
                                     _ element: XCUIElement,
                                     maxSwipes: Int = 6) {
        var swipes = 0
        while !element.isHittable && swipes < maxSwipes {
            app.swipeUp()
            swipes += 1
        }
    }

    /// Tap a top-level section whether it lives in the iPhone tab
    /// bar or the iPad sidebar. Returns false if neither is present.
    @discardableResult
    private func tapSection(_ app: XCUIApplication,
                            _ name: String) -> Bool {
        let tab = app.tabBars.buttons[name]
        if tab.waitForExistence(timeout: 3) {
            tab.tap()
            return true
        }
        // iPad sidebar rows surface as cells/buttons with the label.
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", name))
            .firstMatch
        if row.waitForExistence(timeout: 5) {
            row.tap()
            return true
        }
        return false
    }

    private func sectionExists(_ app: XCUIApplication,
                               _ name: String) -> Bool {
        if app.tabBars.buttons[name].waitForExistence(timeout: 5) {
            return true
        }
        return app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", name))
            .firstMatch.waitForExistence(timeout: 10)
    }

    func testTabsAndPlayer() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(sectionExists(app, "首页"),
                      "home section should appear (tab bar or sidebar)")
        screenshot(app, "01-home")

        for (index, tab) in ["解析", "任务", "我的"].enumerated() {
            XCTAssertTrue(tapSection(app, tab), "\(tab) section tappable")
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
        // Controls stay visible under --uitest-player (no auto-hide).
        XCTAssertTrue(
            element(app, "player-kernel-menu")
                .waitForExistence(timeout: 10),
            "player kernel menu should be visible")
    }

    /// Magnet self-test (v1.4.1): paste a known magnet link on the
    /// parse tab, assert the preview + cloud/local actions, start a
    /// local download, and open the task detail. Peer discovery is
    /// network-dependent, so connection state is only asserted via
    /// the (always present) diagnostics disclosure title, never via
    /// a peer count.
    ///
    /// Input method: `--uitest-magnet` launch argument. The app
    /// injects the known magnet through pendingParseText (same
    /// path as opening a magnet: URL from another app). The
    /// pasteboard route is unusable in the simulator: reading a
    /// pasteboard written by the test runner blocks the app's
    /// main thread on the paste-permission prompt (CI run #18:
    /// "process main thread busy for 30.0s" after tapping 粘贴),
    /// and typeText of ~180 symbol-heavy chars is brittle.
    func testMagnetParseFlow() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-magnet"]
        app.launch()
        XCTAssertTrue(tapSection(app, "解析"),
                      "parse section should appear and be tappable")

        let input = element(app, "parse-input")
        XCTAssertTrue(input.waitForExistence(timeout: 10),
                      "parse input should appear")
        let previewName = element(app, "preview-name")

        XCTAssertTrue(previewName.waitForExistence(timeout: 10),
                      "magnet preview should appear")
        XCTAssertTrue(previewName.label.contains("Big Buck Bunny"),
                      "preview name: \(previewName.label)")
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(
                format: "label CONTAINS 'dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c'"))
                .firstMatch.exists,
            "preview should show the infohash")
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS '网页种子'"))
                .firstMatch.exists,
            "preview should show the web seed row")
        XCTAssertTrue(element(app, "cloud-guangya").exists,
                      "光鸭 cloud button should exist")
        XCTAssertTrue(element(app, "cloud-pan115").exists,
                      "115 cloud button should exist")
        let localDownload = element(app, "local-download")
        XCTAssertTrue(localDownload.exists,
                      "local download button should exist")
        screenshot(app, "06-magnet-preview")

        scrollUntilHittable(app, localDownload)
        XCTAssertTrue(localDownload.isHittable,
                      "local download button should be tappable")
        localDownload.tap()

        // Task list: the task may already exist from an earlier run
        // (addLink de-duplicates by infohash); either way one row
        // with this title must be there.
        let taskTitle = app.staticTexts["Big Buck Bunny"].firstMatch
        XCTAssertTrue(taskTitle.waitForExistence(timeout: 15),
                      "task should appear in the task list")
        scrollUntilHittable(app, taskTitle)
        taskTitle.tap()

        XCTAssertTrue(
            app.navigationBars["Big Buck Bunny"]
                .waitForExistence(timeout: 10),
            "task detail should open")
        XCTAssertTrue(app.staticTexts["状态"].waitForExistence(timeout: 5),
                      "detail should show status")
        screenshot(app, "07-task-detail")

        // Diagnostics is folded by default; its title (连接诊断 ·
        // Tracker 成功/失败 summary) is the connection assertion.
        let diagnostics = element(app, "diagnostics-toggle")
        var swipes = 0
        while !diagnostics.exists && swipes < 6 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 5),
                      "diagnostics toggle should exist")
        // Title text itself, not diagnostics.label: the
        // DisclosureGroup may expose the identifier on multiple
        // elements whose labels differ.
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(
                format: "label CONTAINS '连接诊断'"))
                .firstMatch.waitForExistence(timeout: 5),
            "diagnostics title should be visible")
    }
}
