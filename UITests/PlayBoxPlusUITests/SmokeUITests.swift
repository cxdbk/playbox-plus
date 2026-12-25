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

    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(_ app: XCUIApplication,
                         _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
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

    /// Magnet self-test (v1.4.1): paste a known magnet link on the
    /// parse tab, assert the preview + cloud/local actions, start a
    /// local download, and open the task detail. Peer discovery is
    /// network-dependent, so connection state is only asserted via
    /// the (always present) diagnostics disclosure title, never via
    /// a peer count.
    ///
    /// Input method: clipboard + the app's 粘贴 button first — typing
    /// ~180 chars of `?xt=urn:btih:...&tr=https%3A%2F%2F...` with
    /// typeText is slow and brittle around symbol keyboards. The
    /// iOS 16 paste-permission alert is handled if it appears. If
    /// the preview still does not show (e.g. pasteboard not shared),
    /// fall back to tapping the input and typeText; the field has
    /// autocorrection/autocapitalization disabled.
    func testMagnetParseFlow() throws {
        let magnet = "magnet:?xt=urn:btih:dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c"
            + "&dn=Big+Buck+Bunny"
            + "&tr=https%3A%2F%2Ftracker.tamersunion.org%3A443%2Fannounce"
            + "&ws=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2F"
        let app = XCUIApplication()
        app.launch()
        let parseTab = app.tabBars.buttons["解析"]
        XCTAssertTrue(parseTab.waitForExistence(timeout: 15),
                      "parse tab should appear")
        parseTab.tap()

        let input = element(app, "parse-input")
        XCTAssertTrue(input.waitForExistence(timeout: 10),
                      "parse input should appear")
        let previewName = element(app, "preview-name")

        UIPasteboard.general.string = magnet
        let pasteButton = app.buttons["粘贴"]
        if pasteButton.waitForExistence(timeout: 5) {
            pasteButton.tap()
        }
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline && !previewName.exists {
            for label in ["允许粘贴", "Allow Paste", "允许", "Allow"] {
                let allow = app.alerts.buttons[label]
                if allow.exists {
                    allow.tap()
                    break
                }
            }
            if previewName.exists { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        if !previewName.exists {
            let clear = app.buttons["清空"]
            if clear.exists { clear.tap() }
            input.tap()
            input.typeText(magnet)
        }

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
        XCTAssertTrue(diagnostics.label.contains("连接诊断"),
                      "diagnostics title: \(diagnostics.label)")
    }
}
