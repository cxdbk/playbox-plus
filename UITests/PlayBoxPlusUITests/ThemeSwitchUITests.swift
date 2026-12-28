import UIKit
import XCTest

/// 主题切换回归(1.8.91 真机:主题切换不生效、切后台才生效):
/// 切换必须在原地即时生效,且不能重建外壳——旧 .id 整壳重建
/// 会销毁导航栈、把列表滚回顶部。断言方式:点完主题行后
/// 不滚动,行仍在原地可点且已选中;切换前后二级界面
/// (我的收藏)的栈保持。跟随系统的生效值由 theme-effective
/// 报告(浅/深随模拟器外观,不在此断言具体值)。
/// Helpers mirror SmokeUITests' proven reveal/tapSection.
final class ThemeSwitchUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func element(_ app: XCUIApplication,
                         _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @discardableResult
    private func reveal(_ app: XCUIApplication,
                        _ element: XCUIElement) -> Bool {
        func waitHittable(_ timeout: TimeInterval) -> Bool {
            // Rows under the floating dock report hittable
            // but taps land on the dock (CI #127 theme row
            // "disappeared" = tap switched tabs).
            func clear() -> Bool {
                UIDevice.current.userInterfaceIdiom == .pad
                    || element.frame.maxY
                        <= app.frame.maxY - 112
            }
            if element.exists && element.isHittable
                && clear() { return true }
            let exp = XCTNSPredicateExpectation(
                predicate: NSPredicate(
                    format: "exists == true AND isHittable == true"),
                object: element)
            return XCTWaiter.wait(for: [exp],
                                  timeout: timeout) == .completed
                && clear()
        }
        func drag(up: Bool) {
            let x: CGFloat =
                UIDevice.current.userInterfaceIdiom == .pad
                ? 0.65 : 0.5
            let start = app.coordinate(
                withNormalizedOffset:
                    CGVector(dx: x, dy: up ? 0.72 : 0.38))
            let end = app.coordinate(
                withNormalizedOffset:
                    CGVector(dx: x, dy: up ? 0.38 : 0.72))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        if waitHittable(2) { return true }
        for _ in 0..<10 {
            drag(up: true)
            if waitHittable(1.2) { return true }
        }
        for _ in 0..<10 {
            drag(up: false)
            if waitHittable(1.2) { return true }
        }
        return element.exists && element.isHittable
            && (UIDevice.current.userInterfaceIdiom == .pad
                || element.frame.maxY <= app.frame.maxY - 112)
    }

    /// Wait until the element's frame stops moving (list
    /// scroll deceleration after reveal's drags) so a tap
    /// lands on the element, not where it just was.
    private func waitStable(_ element: XCUIElement,
                            timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        var last = element.frame
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.3)
            let frame = element.frame
            if frame == last, element.isHittable { return }
            last = frame
        }
    }

    @discardableResult
    private func tapSection(_ app: XCUIApplication,
                            _ name: String) -> Bool {
        let id = ["首页": 0, "任务": 2, "视频源": 4, "我的": 3][name] ?? 0
        let identifier =
            UIDevice.current.userInterfaceIdiom == .pad
            ? "section-\(id)" : "tab-\(id)"
        let tab = element(app, identifier)
        guard tab.waitForExistence(timeout: 10) else { return false }
        tab.tap()
        return true
    }

    func testThemeSwitchInPlaceKeepsNavigationStack() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-tabs"]
        app.launch()
        XCTAssertTrue(tapSection(app, "我的"), "me section tappable")

        // Push a 二级界面, leave the tab and come back: the
        // stack must still be on 我的收藏 (baseline for the
        // theme-switch assertions below).
        let favorites = element(app, "me-favorites")
        XCTAssertTrue(reveal(app, favorites),
                      "favorites row should exist")
        favorites.tap()
        XCTAssertTrue(
            app.navigationBars["我的收藏"]
                .waitForExistence(timeout: 10),
            "favorites page should push")
        XCTAssertTrue(tapSection(app, "首页"), "home tappable")
        XCTAssertTrue(tapSection(app, "我的"), "me tappable again")
        XCTAssertTrue(
            app.navigationBars["我的收藏"]
                .waitForExistence(timeout: 10),
            "二级界面 survives tab switch")

        // Back to 我的 root (back label = previous title).
        let back = app.buttons.matching(NSPredicate(
            format: "label CONTAINS '我的' "
                + "OR label == 'Back' OR label == '返回'"))
            .firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 8),
                      "back button should exist")
        back.tap()
        XCTAssertTrue(
            element(app, "me-favorites")
                .waitForExistence(timeout: 10),
            "back at 我的 root")

        // Switch through all three themes, ending on 清透玻璃
        // so the persisted choice cannot leak into other tests.
        for (identifier, label) in [
            ("theme-original", "原版深色"),
            ("theme-system", "跟随系统"),
            ("theme-glass", "清透玻璃"),
        ] {
            let row = element(app, identifier)
            XCTAssertTrue(reveal(app, row),
                          "\(label) theme row should exist")
            // CI #132 (iPad): reveal's drags can leave the list
            // still decelerating, so the tap may land while
            // the row is moving and never select it
            // (跟随系统 timed out; the same tap on iPhone
            // and in SmokeUITests.testThemeSwitch landed).
            // Wait for the row frame to settle before
            // tapping, so the tap hits the row itself.
            waitStable(row)
            row.tap()
            // In place, immediately: no scrolling, no shell
            // rebuild — the row is still where it was, now
            // selected. A rebuild would scroll the list to
            // the top and this row would be offscreen/gone.
            let selected = element(app, identifier)
            func waitSelected() -> Bool {
                // CI #206: predicate expectation timed out
                // while exists/hittable/selected were all
                // already true (accessibility snapshot race
                // on 跟随系统). Poll the live element and
                // re-check once more after the deadline so
                // a just-landed selection still counts; a
                // shell rebuild would still fail because
                // the row would be gone/offscreen.
                let deadline = Date().addingTimeInterval(10)
                while Date() < deadline {
                    if selected.exists, selected.isHittable,
                       selected.isSelected { return true }
                    Thread.sleep(forTimeInterval: 0.25)
                }
                return selected.exists && selected.isHittable
                    && selected.isSelected
            }
            var applied = waitSelected()
            if !applied, selected.exists,
               selected.isHittable, !selected.isSelected {
                // Row stayed put but the tap missed it
                // (scroll momentum, CI #132): tap the same
                // row once more. If a rebuild had scrolled
                // it away, exists/isHittable would be false
                // here and the assertion below still fails.
                waitStable(selected)
                selected.tap()
                applied = waitSelected()
            }
            XCTAssertTrue(
                applied,
                "\(label) applies in place, row stays put "
                    + "(exists=\(selected.exists) "
                    + "hittable=\(selected.isHittable) "
                    + "selected=\(selected.isSelected) "
                    + "frame=\(selected.frame))")
            XCTAssertTrue(
                app.navigationBars["我的"].exists,
                "still on 我的 root after \(label)")

            let effective = element(app, "theme-effective")
            XCTAssertTrue(reveal(app, effective),
                          "theme-effective row should exist")
            let value = effective.value as? String ?? ""
            let styleID = String(identifier.dropFirst("theme-".count))
            XCTAssertTrue(value.hasPrefix(styleID + "-"),
                          "\(label) effective value \(value)")
            if styleID != "system" {
                XCTAssertTrue(value.hasSuffix("-dark"),
                              "\(label) is fixed dark, got \(value)")
            }
        }
    }
}
