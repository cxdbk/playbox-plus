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
        // CI #122: a dead app surfaced only as "cannot
        // request screenshot data because it does not
        // exist" at this line, hiding where it died.
        // Name the screenshot and the app state instead.
        XCTAssertEqual(app.state, .runningForeground,
                       "app should be alive at screenshot \(name), "
                       + "state=\(app.state.rawValue)")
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

    /// v1.5.1 feedback assertions: a tap must produce a toast, a
    /// busy label, or a state change — never silence.
    private func toast(_ app: XCUIApplication,
                       containing text: String,
                       timeout: TimeInterval = 8) -> Bool {
        app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "identifier == 'pb-toast' AND label CONTAINS %@",
                text))
            .firstMatch
            .waitForExistence(timeout: timeout)
    }

    private func labelExists(_ app: XCUIApplication,
                             containing text: String,
                             timeout: TimeInterval = 5) -> Bool {
        app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", text))
            .firstMatch
            .waitForExistence(timeout: timeout)
    }

    /// Player HUD by identifier (v1.7.1): the HUD Text carries
    /// player-hud; querying staticTexts by label raced the
    /// HUD's auto-dismiss in CI run #25.
    private func hudExists(_ app: XCUIApplication,
                           containing text: String,
                           timeout: TimeInterval = 5) -> Bool {
        app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "identifier == 'player-hud' "
                    + "AND label CONTAINS %@", text))
            .firstMatch
            .waitForExistence(timeout: timeout)
            || labelExists(app, containing: text, timeout: 1)
    }

    /// Menu items exist in the accessibility tree before the
    /// iPad popover finishes presenting, with a zero/inf frame;
    /// tapping then fails with "Activation point invalid"
    /// (CI run #43: 1.5x rate item, frame {{0,0},{0,0}}).
    /// Wait for a real hit point before tapping a menu item.
    @discardableResult
    private func waitHittable(_ element: XCUIElement,
                              timeout: TimeInterval = 8) -> Bool {
        if element.isHittable { return true }
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isHittable == true"),
            object: element)
        return XCTWaiter.wait(for: [expectation],
                              timeout: timeout) == .completed
    }

    /// Player kernel/rate/more items live in custom glass
    /// panels since 1.8.17 (SwiftUI Menu duplicated item
    /// identifiers with a hidden zero-frame copy; runs
    /// #43-#45 kept resolving to the dead copy, lastly
    /// player-screenshot). Every panel-item tap/assert in
    /// this suite goes through here: poll all matches and
    /// return the hittable one, never firstMatch.
    private func hittableMenuItem(_ app: XCUIApplication,
                                  _ identifier: String,
                                  timeout: TimeInterval = 10)
        -> XCUIElement? {
        let query = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@",
                                  identifier))
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            for match in query.allElementsBoundByIndex
            where match.isHittable {
                return match
            }
            Thread.sleep(forTimeInterval: 0.3)
        } while Date() < deadline
        return nil
    }

    private func scrollUntilHittable(_ app: XCUIApplication,
                                     _ element: XCUIElement,
                                     maxSwipes: Int = 10) {
        // isHittable alone is not enough since v1.8.22: the
        // floating glass tab capsule overlays the bottom
        // ~106pt and swallows taps, yet XCUI still reports
        // elements under it as hittable (run #53:
        // cloud-pan115 tap never opened the 115 login).
        // On iPhone also require the element's frame to end
        // above the capsule before tapping.
        func clearOfTabBar() -> Bool {
            if UIDevice.current.userInterfaceIdiom == .pad {
                return true
            }
            return element.frame.maxY <= app.frame.maxY - 112
        }
        var swipes = 0
        while !(element.isHittable && clearOfTabBar())
                && swipes < maxSwipes {
            // Swipe the scroll view itself when there is one:
            // an application swipe can start over the tab
            // capsule / text editor and never scroll (run #54:
            // 本地下载 stayed under the capsule and its tap
            // landed on tab-0). Settle before re-reading the
            // frame so a bounce-back is not read mid-animation.
            if UIDevice.current.userInterfaceIdiom == .pad {
                // firstMatch scroll view can be the sidebar
                // List; swipe the detail column instead
                // (right of the ~240pt sidebar) so detail
                // content actually scrolls (CI #107:
                // me-reannounce never became hittable).
                let start = app.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.65,
                                                   dy: 0.75))
                let end = app.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.65,
                                                   dy: 0.35))
                start.press(forDuration: 0.05,
                            thenDragTo: end)
            } else if app.scrollViews.firstMatch.exists {
                app.scrollViews.firstMatch.swipeUp()
            } else {
                app.swipeUp()
            }
            Thread.sleep(forTimeInterval: 0.5)
            swipes += 1
        }
    }

    /// Reveal a List row that may be offscreen in either
    /// direction. SwiftUI List does not create offscreen rows,
    /// so waitForExistence before scrolling never succeeds for
    /// a row below (or already scrolled past above) the fold
    /// (CI run #38: theme rows and the network-mode segment in
    /// 我的 both timed out this way). Swipe blindly, checking
    /// after each swipe, first toward the expected side.
    @discardableResult
    private func reveal(_ app: XCUIApplication,
                        _ element: XCUIElement,
                        preferDown: Bool = false) -> Bool {
        // CI #114 testThemeSwitch: full-screen swipeUp()s
        // overshot the theme rows and the instantaneous
        // isHittable check ran while the list was still
        // scrolling (row exists, not yet hittable), so 16
        // swipes passed the row without ever seeing it
        // hittable. Use short drags and wait for hittable
        // after each one so momentum settles first.
        func waitHittable(_ timeout: TimeInterval) -> Bool {
            // Rows under the floating dock report hittable
            // but taps land on the dock (CI #127 theme row
            // "disappeared" = tap switched tabs).
            func clear() -> Bool {
                UIDevice.current.userInterfaceIdiom == .pad
                    || element.frame.maxY
                        <= app.frame.maxY - 112
            }
            // Poll instead of an isHittable predicate:
            // CI #249 the predicate evaluation itself
            // failed ("Failed to determine hittability")
            // while the row was mid-scroll.
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if element.exists && clear()
                    && element.frame.height > 0
                    && element.frame.minY >= 0 {
                    return true
                }
                Thread.sleep(forTimeInterval: 0.2)
            }
            return element.exists && clear()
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
            drag(up: !preferDown)
            if waitHittable(1.2) { return true }
        }
        for _ in 0..<10 {
            drag(up: preferDown)
            if waitHittable(1.2) { return true }
        }
        return element.exists
            && (UIDevice.current.userInterfaceIdiom == .pad
                || element.frame.maxY <= app.frame.maxY - 112)
    }

    /// 我的 groups with >3 rows fold into one entry
    /// (me-section-<id>); expand it if currently folded.
    /// Expanded state persists across launches/tests
    /// (AppStorage), so check the value instead of
    /// assuming a starting state.
    private func expandMeSection(_ app: XCUIApplication,
                                 _ id: String) {
        let header = element(app, "me-section-\(id)")
        XCTAssertTrue(reveal(app, header),
                      "me section \(id) entry should exist")
        if (header.value as? String) != "已展开" {
            scrollUntilHittable(app, header)
            header.tap()
        }
        XCTAssertEqual(header.value as? String, "已展开",
                       "me section \(id) should expand")
    }

    /// Sidebar rows carry section-<id> identifiers; label-only
    /// lookup is unreliable on iPad (CI run #20: sidebar hidden in
    /// portrait, and the detail navigation title shares the label,
    /// e.g. 解析, so a label tap can hit the title, not the row).
    private func sectionID(_ name: String) -> Int {
        ["首页": 0, "任务": 2, "已下载": 5,
         "视频源": 4, "我的": 3][name] ?? 0
    }

    /// Tap a top-level section whether it lives in the iPhone tab
    /// bar or the iPad sidebar. Returns false if neither is present.
    @discardableResult
    private func tapSection(_ app: XCUIApplication,
                            _ name: String) -> Bool {
        if UIDevice.current.userInterfaceIdiom == .pad {
            let row = element(app, "section-\(sectionID(name))")
            guard row.waitForExistence(timeout: 10) else { return false }
            row.tap()
            return true
        }
        // v1.8.22 floating glass tab bar: custom buttons carry
        // tab-<id> identifiers (no system tab bar anymore).
        let tab = element(app, "tab-\(sectionID(name))")
        guard tab.waitForExistence(timeout: 10) else { return false }
        tab.tap()
        return true
    }

    private func sectionExists(_ app: XCUIApplication,
                               _ name: String) -> Bool {
        if UIDevice.current.userInterfaceIdiom == .pad {
            return element(app, "section-\(sectionID(name))")
                .waitForExistence(timeout: 15)
        }
        return element(app, "tab-\(sectionID(name))")
            .waitForExistence(timeout: 15)
    }

    func testTabsAndPlayer() throws {
        let app = XCUIApplication()
        // --uitest-* isolation like every other test: a plain
        // launch loads persisted tasks and bootstrap() restarts
        // leftover downloads + cloud polling mid-test, which
        // kept the main thread busy for 30s on the slow
        // Codemagic simulator.
        app.launchArguments = ["--uitest-tabs"]
        app.launch()
        XCTAssertTrue(sectionExists(app, "首页"),
                      "home section should appear (tab bar or sidebar)")
        // v1.8.58 dock: 首页/任务/视频源/我的, no 解析 tab;
        // parse lives on 首页 (paste entry + input section).
        XCTAssertFalse(element(app, "tab-1").exists,
                       "解析 tab should be removed")
        // ONE paste/import group only (in the parse input
        // card); the old quickActions duplicate is gone.
        XCTAssertTrue(element(app, "parse-paste")
                        .waitForExistence(timeout: 5),
                      "parse paste entry should exist")
        XCTAssertTrue(element(app, "parse-import-torrent")
                        .exists,
                      "parse import entry should exist")
        XCTAssertFalse(element(app, "home-paste-parse").exists,
                       "duplicate home paste group removed")
        XCTAssertFalse(element(app, "home-import-torrent")
                        .exists,
                       "duplicate home import group removed")
        XCTAssertEqual(
            app.buttons.matching(NSPredicate(
                format: "identifier == 'parse-paste'"))
                .count, 1,
            "exactly one paste button on 首页")
        // Empty preview placeholder card (equal-height
        // column on iPad, centred hint on iPhone).
        XCTAssertTrue(element(app, "parse-preview-empty")
                        .exists,
                      "empty preview placeholder should exist")
        if UIDevice.current.userInterfaceIdiom != .pad {
            let xs = ["tab-0", "tab-2", "tab-5", "tab-4", "tab-3"].map {
                element(app, $0).frame.minX
            }
            XCTAssertTrue(zip(xs, xs.dropFirst()).allSatisfy { $0 < $1 },
                          "dock order 首页<任务<视频源<我的: \(xs)")
        }
        screenshot(app, "01-home")

        for (index, tab) in ["任务", "视频源", "我的"].enumerated() {
            XCTAssertTrue(tapSection(app, tab), "\(tab) section tappable")
            Thread.sleep(forTimeInterval: 1)
            if UIDevice.current.userInterfaceIdiom != .pad {
                // Floating lens bar: tapped tab carries the
                // selected trait (lens + label state).
                XCTAssertTrue(
                    element(app, "tab-\(sectionID(tab))").isSelected,
                    "\(tab) tab should be selected after tap")
            }
            screenshot(app, "0\(index + 2)-\(tab)")
        }
        screenshot(app, "32-floating-tabbar")

        // Player page on the bundled sample video.
        // CI run #28: terminate+relaunch crashed once with no
        // detail (simulator relaunch race after the tab walk).
        // Settle after terminate and retry the launch once if
        // the process is not foreground; the player assertions
        // below are unchanged.
        app.terminate()
        Thread.sleep(forTimeInterval: 1.5)
        app.launchArguments = ["--uitest-player"]
        app.launch()
        if app.state != .runningForeground {
            Thread.sleep(forTimeInterval: 1.5)
            app.launch()
        }
        XCTAssertEqual(app.state, .runningForeground,
                       "player relaunch should reach foreground")
        Thread.sleep(forTimeInterval: 3)
        screenshot(app, "05-player")
        // Kernel menu proves the triple-kernel UI is present.
        // Controls stay visible under --uitest-player (no auto-hide).
        XCTAssertTrue(
            element(app, "player-more-menu")
                .waitForExistence(timeout: 10),
            "player more menu should be visible")
        XCTAssertTrue(
            element(app, "player-vr-toggle")
                .waitForExistence(timeout: 5),
            "panorama button should be top-right")

        // v1.8.19 net-speed capsule top-left; v1.8.65 it is
        // not resident — shown/hidden with the controls
        // (controls stay visible under --uitest-player).
        XCTAssertTrue(
            element(app, "player-video-info")
                .waitForExistence(timeout: 5),
            "video info should exist")

        // v1.5.1: player buttons must visibly react.
        let playPause = element(app, "player-play-pause")
        XCTAssertTrue(playPause.waitForExistence(timeout: 5),
                      "play/pause button should exist")
        XCTAssertTrue(waitHittable(playPause),
                      "play/pause should be hittable")
        playPause.tap()
        // One predicate for both states: checking 已暂停 first
        // would burn the HUD's whole hold time when the tap
        // actually resumed playback.
        XCTAssertTrue(
            app.descendants(matching: .any)
                .matching(NSPredicate(
                    format: "identifier == 'player-hud' AND "
                        + "(label CONTAINS '已暂停' "
                        + "OR label CONTAINS '播放中')"))
                .firstMatch
                .waitForExistence(timeout: 5),
            "play/pause tap should flash a HUD")
        playPause.tap()

        element(app, "player-more-menu").tap()
        element(app, "player-more-kernel").tap()
        XCTAssertTrue(element(app, "player-kernel-notes")
            .waitForExistence(timeout: 3),
            "kernel menu should explain each kernel's strength")
        let vlc = hittableMenuItem(app, "player-kernel-vlc")
        XCTAssertNotNil(vlc, "kernel menu VLC item should be hittable")
        let switchStart = Date()
        vlc?.tap()
        // UI must stay responsive during the switch (v1.8.29:
        // whole interface froze for seconds): back remains
        // hittable while the incoming kernel loads underneath.
        XCTAssertTrue(element(app, "player-back").isHittable,
                      "UI responsive during kernel switch")
        XCTAssertTrue(
            hudExists(app, containing: "内核：VLC", timeout: 3)
                || element(app, "player-more-kernel").label.contains("VLC"),
            "kernel switch should show feedback")
        // VLC first-open must produce picture, not audio-only
        // black screen (v1.8.28 device report; controls/HUD
        // existed while the surface was black).
        XCTAssertTrue(
            app.descendants(matching: .any)
                .matching(NSPredicate(
                    format: "identifier == 'player-video-surface' "
                        + "AND value == 'picture'"))
                .firstMatch
                .waitForExistence(timeout: 10),
            "VLC first open should have video output")
        XCTAssertLessThan(Date().timeIntervalSince(switchStart), 15,
                          "kernel switch should complete promptly")
        XCTAssertFalse(element(app, "player-switching").exists,
                       "switching indicator clears after swap")
        screenshot(app, "23b-player-vlc-picture")
        // Back to system kernel for the rest of the flow.
        element(app, "player-more-menu").tap()
        element(app, "player-more-kernel").tap()
        if let system = hittableMenuItem(app, "player-kernel-system") {
            system.tap()
        } else {
            // Never leave a panel open: the next tap would
            // only dismiss it instead of opening the rate
            // menu. Tap the dim layer lower-left, clear of
            // the card (CI #120), and prove it closed.
            app.coordinate(withNormalizedOffset:
                CGVector(dx: 0.08, dy: 0.82)).tap()
            let kernelPanelGone = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == false"),
                object: element(app, "player-kernel-notes"))
            XCTAssertEqual(
                XCTWaiter().wait(for: [kernelPanelGone],
                                 timeout: 5),
                .completed,
                "kernel panel should close")
        }

        // mpv kernel switch (v1.8.19): manual mpv must either
        // play or land on the error overlay with a way out —
        // never a frozen/black player with no controls. The
        // simulator cannot prove device MoltenVK playback, so
        // assert the kernel took over and back stays reachable.
        element(app, "player-more-menu").tap()
        element(app, "player-more-kernel").tap()
        let mpv = hittableMenuItem(app, "player-kernel-mpv")
        XCTAssertNotNil(mpv, "kernel menu mpv item should be hittable")
        mpv?.tap()
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(
            element(app, "player-more-kernel").label.contains("mpv")
                || hudExists(app, containing: "内核：mpv", timeout: 3),
            "mpv switch should show feedback")
        XCTAssertTrue(element(app, "player-back").exists,
                      "back reachable after mpv switch")
        screenshot(app, "23-player-mpv")
        element(app, "player-more-menu").tap()
        element(app, "player-more-kernel").tap()
        if let systemAgain = hittableMenuItem(
            app, "player-kernel-system") {
            systemAgain.tap()
            Thread.sleep(forTimeInterval: 1)
        } else {
            app.coordinate(withNormalizedOffset:
                CGVector(dx: 0.08, dy: 0.82)).tap()
            let kernelPanelGone = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == false"),
                object: element(app, "player-kernel-notes"))
            XCTAssertEqual(
                XCTWaiter().wait(for: [kernelPanelGone],
                                 timeout: 5),
                .completed,
                "kernel panel should close")
        }
        // CI #121: rate menu never appeared within 5s after
        // mpv -> system. The switch back can queue behind
        // the in-flight mpv switch (10s timeout) and the
        // error state used to hide the bottom bar entirely.
        // Wait for any switching indicator to settle, then
        // give the bar a realistic window.
        let switchingGone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: element(app, "player-switching"))
        _ = XCTWaiter().wait(for: [switchingGone], timeout: 15)
        screenshot(app, "07-rate-before")
        element(app, "player-more-menu").tap()
        let rate = element(app, "player-more-rate")
        XCTAssertTrue(rate.waitForExistence(timeout: 15),
                      "rate menu should exist")
        rate.tap()
        let rate15 = hittableMenuItem(app, "player-rate-1.5")
        XCTAssertNotNil(rate15,
                        "rate menu 1.5x item should be hittable")
        rate15?.tap()
        XCTAssertTrue(hudExists(app, containing: "倍速", timeout: 3)
                        || rate.label.contains("1.5"),
                      "rate change should show feedback")

        element(app, "player-more-menu").tap()
        XCTAssertNotNil(hittableMenuItem(app, "player-more-screenshot"),
                        "more menu should list screenshot")
        // CI #120: closing the more panel with a centre tap
        // is not safe — the panel card is 240pt wide pinned
        // right, so the screen centre can land on a card row
        // (字幕/弹幕 rows present a sheet over the player)
        // instead of the dim layer. The lock button then
        // still exists in the AX tree behind the sheet and
        // every coordinate tap on it hits the sheet, so
        // "lock should reveal unlock button" could never
        // pass. Tap the dim layer at lower-left (clear of
        // the card, the lock button and the bottom bar),
        // then prove the panel is actually gone before
        // touching the lock button.
        app.coordinate(withNormalizedOffset:
            CGVector(dx: 0.08, dy: 0.82)).tap()
        let panelGone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: element(app, "player-more-screenshot"))
        if XCTWaiter().wait(for: [panelGone],
                            timeout: 3) != .completed {
            element(app, "player-more-menu").tap()
            let panelGoneRetry = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == false"),
                object: element(app, "player-more-screenshot"))
            XCTAssertEqual(
                XCTWaiter().wait(for: [panelGoneRetry],
                                 timeout: 5),
                .completed,
                "more panel should close before lock test")
        }
        screenshot(app, "07c-panel-closed")
        // v1.8.57: lock button on the left edge of the video.
        let lock = element(app, "player-lock")
        XCTAssertTrue(lock.waitForExistence(timeout: 5),
                      "left-edge lock button should exist")
        XCTAssertLessThan(lock.frame.midX, app.frame.width / 2,
                          "lock button sits on the left side")
        XCTAssertTrue(app.frame.contains(lock.frame),
                      "lock frame inside app: \(lock.frame) "
                      + "app \(app.frame)")
        screenshot(app, "07b-player-lock")
        // CI #114: lock.tap() died in AX scroll-to-visible
        // (kAXErrorCannotComplete) even though the button was
        // on screen at the left edge. CI #117: isHittable
        // never turned true either (later full-screen
        // overlays; fixed in PlayerView ordering), and the
        // centre re-reveal tap toggled the controls off, so
        // the hittable wait could never pass. Tap the
        // button's centre coordinate like a finger would —
        // re-querying the frame each attempt — and only
        // centre-tap when the button is actually gone
        // (controls hidden). The more panel is proven closed
        // above (CI #120), so no sheet/panel sits over the
        // lock button here.
        let unlock = element(app, "player-unlock")
        var lockedOK = false
        for _ in 0..<4 where !lockedOK {
            if lock.exists, lock.frame.width > 0,
               app.frame.contains(lock.frame) {
                app.coordinate(withNormalizedOffset: CGVector(
                    dx: lock.frame.midX / app.frame.width,
                    dy: lock.frame.midY / app.frame.height)).tap()
            } else {
                app.coordinate(withNormalizedOffset:
                    CGVector(dx: 0.5, dy: 0.5)).tap()
            }
            lockedOK = unlock.waitForExistence(timeout: 3)
            if !lockedOK {
                Thread.sleep(forTimeInterval: 0.6)
            }
        }
        XCTAssertTrue(lockedOK,
                      "lock should reveal unlock button")
        var unlockedOK = false
        for _ in 0..<4 where !unlockedOK {
            if unlock.exists, unlock.frame.width > 0,
               app.frame.contains(unlock.frame) {
                app.coordinate(withNormalizedOffset: CGVector(
                    dx: unlock.frame.midX / app.frame.width,
                    dy: unlock.frame.midY / app.frame.height)).tap()
            }
            unlockedOK = element(app, "player-more-menu")
                .waitForExistence(timeout: 3)
                && !unlock.exists
            if !unlockedOK {
                Thread.sleep(forTimeInterval: 0.6)
            }
        }
        XCTAssertTrue(unlockedOK,
                      "unlock should restore controls")
        screenshot(app, "08-player-feedback")

        // v1.6 player UI: fullscreen + aspect buttons visible,
        // brightness/volume side drags show percent HUDs.
        screenshot(app, "16-player-ui")
        // v1.8 freeze fix: tap fullscreen four times
        // (enter-exit-enter-exit); each tap must flash the
        // matching HUD and leave controls interactive. The old
        // build froze on the second tap on a real device.
        for round in 0..<4 {
            let fullscreen = element(app, "player-fullscreen")
            if !fullscreen.isHittable {
                // iPad immersive hides the bars; tap centre to
                // reveal them again.
                app.coordinate(withNormalizedOffset:
                    CGVector(dx: 0.5, dy: 0.5)).tap()
                Thread.sleep(forTimeInterval: 0.6)
            }
            XCTAssertTrue(fullscreen.waitForExistence(timeout: 5),
                          "fullscreen button should exist (round \(round))")
            // Wait out the rotation debounce: tapping a disabled
            // button is a silent no-op and the expected HUD
            // never comes (CI run #33 round 1).
            let enabled = XCTNSPredicateExpectation(
                predicate: NSPredicate(
                    format: "isEnabled == true AND isHittable == true"),
                object: fullscreen)
            XCTAssertEqual(
                XCTWaiter.wait(for: [enabled], timeout: 8),
                .completed,
                "fullscreen button enabled (round \(round))")
            fullscreen.tap()
            let expected = round % 2 == 0 ? "全屏" : "退出全屏"
            // Button label flips to the opposite action and
            // stays (run #40: HUD alone was overwritten by a
            // transient 旋转失败 flash); assert both signals.
            let expectedLabel = round % 2 == 0 ? "退出全屏" : "全屏"
            XCTAssertTrue(
                app.descendants(matching: .any)
                    .matching(NSPredicate(
                        format: "identifier == 'player-fullscreen' "
                            + "AND label == %@",
                        expectedLabel))
                    .firstMatch
                    .waitForExistence(timeout: 8),
                "fullscreen round should flip button label")
            // HUD flashes the target, or 旋转失败 if the
            // geometry request ultimately failed (run #41:
            // label stays flipped by intent either way, which
            // the assertion above already proved).
            XCTAssertTrue(
                app.descendants(matching: .any)
                    .matching(NSPredicate(
                        format: "identifier == 'player-hud' AND "
                            + "(label == %@ OR label CONTAINS '旋转失败')",
                        expected))
                    .firstMatch
                    .waitForExistence(timeout: 5),
                "fullscreen round \(round) should flash \(expected)")
            // Let the rotation debounce settle before next tap.
            Thread.sleep(forTimeInterval: 1.2)
            if !element(app, "player-play-pause").isHittable {
                app.coordinate(withNormalizedOffset:
                    CGVector(dx: 0.5, dy: 0.5)).tap()
                Thread.sleep(forTimeInterval: 0.6)
            }
            XCTAssertTrue(
                element(app, "player-play-pause").exists,
                "controls still present after fullscreen round \(round)")
            // After rotation settles the video surface must
            // fill the window exactly (not a stale
            // intermediate-rotation frame: mpv top strip /
            // VLC squeezed off-centre, v1.8.28 screenshots)
            // and still carry picture.
            Thread.sleep(forTimeInterval: 0.8)
            let surface = element(app, "player-video-surface")
            XCTAssertTrue(surface.exists,
                          "video surface after round \(round)")
            XCTAssertEqual(surface.frame.width, app.frame.width,
                           accuracy: 4,
                           "surface width fills window round \(round)")
            XCTAssertEqual(surface.frame.height, app.frame.height,
                           accuracy: 4,
                           "surface height fills window round \(round)")
            // Centred, not just sized: iPad rotation left the
            // picture 偏上/错位 with a stale-orientation frame.
            XCTAssertEqual(surface.frame.midX, app.frame.midX,
                           accuracy: 4,
                           "surface centred horizontally round \(round)")
            XCTAssertEqual(surface.frame.midY, app.frame.midY,
                           accuracy: 4,
                           "surface centred vertically round \(round)")
            XCTAssertEqual(surface.value as? String, "picture",
                           "picture survives rotation round \(round)")
        }
        screenshot(app, "22-player-fullscreen-x4")

        element(app, "player-more-menu").tap()
        let aspect = element(app, "player-more-aspect")
        XCTAssertTrue(aspect.waitForExistence(timeout: 5),
                      "aspect button should exist")
        // Cycle both modes (适应/填充裁剪; 拉伸 removed
        // v1.8.67); each tap must flash its HUD.
        var aspectLabels: Set<String> = [aspect.label]
        for _ in 0..<3 {
            aspect.tap()
            XCTAssertTrue(
                hudExists(app, containing: "画面比例", timeout: 3),
                "aspect tap should flash mode HUD")
            Thread.sleep(forTimeInterval: 0.4)
            aspectLabels.insert(aspect.label)
        }
        XCTAssertEqual(
            aspectLabels.count, 2,
            "aspect cycle should visit 适应 and 填充裁剪 only")
        screenshot(app, "17-player-aspect")
        app.coordinate(withNormalizedOffset:
            CGVector(dx: 0.08, dy: 0.5)).tap()

        // Left-half vertical drag = brightness HUD.
        let leftStart = app.coordinate(
            withNormalizedOffset: CGVector(dx: 0.22, dy: 0.68))
        let leftEnd = app.coordinate(
            withNormalizedOffset: CGVector(dx: 0.22, dy: 0.38))
        leftStart.press(forDuration: 0.05, thenDragTo: leftEnd)
        // HUD fades on drag end; accept either the HUD element or
        // its percent label having appeared during the drag via a
        // second slower drag held at the end point.
        let brightnessHUD = element(app, "player-brightness-hud")
        if !brightnessHUD.exists {
            leftStart.press(forDuration: 0.05, thenDragTo: leftEnd,
                            withVelocity: .slow,
                            thenHoldForDuration: 0.6)
        }
        XCTAssertTrue(
            brightnessHUD.waitForExistence(timeout: 3)
                || labelExists(app, containing: "亮度", timeout: 2),
            "left drag should show brightness HUD")
        screenshot(app, "18-player-gesture-hud")

        // v1.8.64: no right-edge volume bar (gesture only).
        XCTAssertFalse(element(app, "player-volume-bar").exists,
                       "right volume bar should not show")
        XCTAssertFalse(element(app, "player-volume-up").exists)

        // Right-half vertical drag = volume HUD.
        let rightStart = app.coordinate(
            withNormalizedOffset: CGVector(dx: 0.78, dy: 0.68))
        let rightEnd = app.coordinate(
            withNormalizedOffset: CGVector(dx: 0.78, dy: 0.38))
        rightStart.press(forDuration: 0.05, thenDragTo: rightEnd,
                         withVelocity: .slow,
                         thenHoldForDuration: 0.6)
        let volumeHUD = element(app, "player-volume-hud")
        // Same retry as the brightness drag above: one missed
        // pan recognition should not fail the whole flow.
        if !volumeHUD.exists {
            rightStart.press(forDuration: 0.05, thenDragTo: rightEnd,
                             withVelocity: .slow,
                             thenHoldForDuration: 0.6)
        }
        XCTAssertTrue(
            volumeHUD.waitForExistence(timeout: 3)
                || labelExists(app, containing: "音量", timeout: 2),
            "right drag should show volume HUD")
        if volumeHUD.exists {
            XCTAssertLessThan(volumeHUD.frame.midY,
                              app.frame.height / 2,
                              "volume tip sits at the top")
        }
    }

    /// Button-to-panel mapping audit (1.8.293 device
    /// report: 音轨 opened 更多设置, the neighbouring
    /// button opened a font page, 弹幕 opened 字体).
    /// Tap every SenPlayer bar button that opens a
    /// panel/sheet and assert the *title* of what
    /// opened, plus 44pt non-overlapping hit areas.
    func testPlayerControlMapping() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-player"]
        app.launch()
        XCTAssertTrue(
            element(app, "player-more-menu")
                .waitForExistence(timeout: 15),
            "player controls should appear")

        func closePanel() {
            // Dim layer, lower-left, clear of the
            // right-anchored card and the lock button.
            app.coordinate(withNormalizedOffset:
                CGVector(dx: 0.06, dy: 0.45)).tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        func assertPanel(_ button: String,
                         panelID: String,
                         title: String) {
            let btn = element(app, button)
            XCTAssertTrue(waitHittable(btn),
                          "\(button) should be hittable")
            btn.tap()
            let card = element(app, panelID)
            XCTAssertTrue(
                card.waitForExistence(timeout: 5),
                "\(button) should open \(panelID)")
            XCTAssertEqual(
                element(app, panelID + "-title").label,
                title,
                "\(button) panel title should be \(title)")
            closePanel()
            XCTAssertFalse(
                card.exists,
                "\(panelID) should close on dim tap")
        }

        // Hit areas: every bar button >= 44x44, and the
        // bottom-right row (音轨/字幕/弹幕/更多) frames
        // must not overlap each other.
        let barButtons = [
            "player-back", "player-airplay",
            "player-fullscreen", "player-vr-toggle",
            "player-pip", "player-screenshot",
            "player-sleep-timer", "player-audio-tracks",
            "player-subtitles", "player-danmaku",
            "player-aspect",
            "player-more-menu", "player-lock",
            "player-prev-episode", "player-seek-back",
            "player-play-pause", "player-seek-forward",
            "player-next-episode", "player-episode-list",
        ]
        for id in barButtons {
            let btn = element(app, id)
            XCTAssertTrue(btn.waitForExistence(timeout: 5),
                          "\(id) should exist")
            XCTAssertGreaterThanOrEqual(
                btn.frame.width, 44,
                "\(id) hit width \(btn.frame)")
            XCTAssertGreaterThanOrEqual(
                btn.frame.height, 44,
                "\(id) hit height \(btn.frame)")
        }
        let rowIDs = ["player-audio-tracks",
                      "player-subtitles",
                      "player-danmaku",
                      "player-aspect",
                      "player-more-menu"]
        let rowFrames = rowIDs.map {
            element(app, $0).frame
        }
        for i in 1..<rowFrames.count {
            XCTAssertLessThanOrEqual(
                rowFrames[i - 1].maxX,
                rowFrames[i].minX + 0.5,
                "\(rowIDs[i - 1]) must not overlap "
                + "\(rowIDs[i]): \(rowFrames)")
            XCTAssertGreaterThan(
                rowFrames[i].midX, rowFrames[i - 1].midX,
                "bottom-right order 音轨<字幕<弹幕<画面适应<更多")
        }
        // Labels name the action, not a neighbour's.
        XCTAssertEqual(element(app, "player-audio-tracks")
            .label, "音轨")
        XCTAssertEqual(element(app, "player-subtitles")
            .label, "字幕")
        XCTAssertEqual(element(app, "player-danmaku")
            .label, "弹幕")
        XCTAssertTrue(element(app, "player-aspect")
            .label.hasPrefix("画面适应"))
        XCTAssertEqual(element(app, "player-more-menu")
            .label, "更多")
        // 画面适应 cycles in place, no 更多 panel.
        let aspectBefore = element(app, "player-aspect")
            .label
        element(app, "player-aspect").tap()
        XCTAssertNotEqual(
            element(app, "player-aspect").label,
            aspectBefore,
            "aspect button must cycle 适应/填充裁剪")
        XCTAssertFalse(
            element(app, "player-panel-more").exists,
            "aspect button must not open 更多设置")
        // Single video: prev/next really disabled.
        XCTAssertFalse(element(app, "player-prev-episode")
            .isEnabled)
        XCTAssertFalse(element(app, "player-next-episode")
            .isEnabled)

        // 音轨 -> 音轨 panel only (not 更多设置).
        assertPanel("player-audio-tracks",
                    panelID: "player-panel-audio",
                    title: "音轨")
        XCTAssertFalse(
            element(app, "player-panel-more").exists,
            "audio button must not open 更多设置")

        // 字幕 -> 字幕 sheet: embedded-track section /
        // import on the first screen, no danmaku page.
        element(app, "player-subtitles").tap()
        XCTAssertTrue(
            app.navigationBars["字幕"]
                .waitForExistence(timeout: 5),
            "subtitle button should open 字幕 sheet")
        XCTAssertTrue(
            element(app, "subtitle-embedded-empty")
                .waitForExistence(timeout: 3)
            || element(app, "subtitle-embedded-off")
                .exists,
            "subtitle sheet should list 内嵌字幕 first")
        XCTAssertTrue(
            element(app, "subtitle-import").exists,
            "subtitle sheet should offer import")
        XCTAssertFalse(
            element(app, "danmaku-search-field").exists,
            "subtitle sheet must not be the danmaku page")
        element(app, "subtitle-done").tap()
        Thread.sleep(forTimeInterval: 0.5)

        // 弹幕 -> 弹幕 sheet: search field, no subtitle
        // font page.
        element(app, "player-danmaku").tap()
        XCTAssertTrue(
            app.navigationBars["弹幕"]
                .waitForExistence(timeout: 5),
            "danmaku button should open 弹幕 sheet")
        XCTAssertTrue(
            element(app, "danmaku-search-field")
                .waitForExistence(timeout: 5),
            "danmaku sheet should offer 搜索弹幕")
        XCTAssertFalse(
            element(app, "subtitle-import").exists,
            "danmaku sheet must not be the subtitle page")
        element(app, "danmaku-done").tap()
        Thread.sleep(forTimeInterval: 0.5)

        // Repeat switching 字幕 -> 弹幕 -> 字幕 -> 弹幕
        // (1.8.295 device report: D button reopened the
        // subtitle sheet). Every presentation must be
        // the page just tapped, never the previous one.
        for round in 0..<2 {
            element(app, "player-subtitles").tap()
            XCTAssertTrue(
                app.navigationBars["字幕"]
                    .waitForExistence(timeout: 5),
                "round \(round): 字幕 button -> 字幕 sheet")
            XCTAssertFalse(
                element(app, "danmaku-search-field")
                    .exists,
                "round \(round): 字幕 sheet is not 弹幕")
            element(app, "subtitle-done").tap()
            Thread.sleep(forTimeInterval: 0.5)
            element(app, "player-danmaku").tap()
            XCTAssertTrue(
                app.navigationBars["弹幕"]
                    .waitForExistence(timeout: 5),
                "round \(round): D button -> 弹幕 sheet, "
                + "not 字幕 again")
            XCTAssertFalse(
                element(app, "subtitle-import").exists,
                "round \(round): 弹幕 sheet is not 字幕")
            element(app, "danmaku-done").tap()
            Thread.sleep(forTimeInterval: 0.5)
        }

        // 更多 panel rows: 弹幕 row -> 弹幕 sheet,
        // 字幕 row -> 字幕 sheet (same mapping inside
        // the panel as on the bar).
        element(app, "player-more-menu").tap()
        XCTAssertTrue(
            element(app, "player-panel-more")
                .waitForExistence(timeout: 5),
            "more panel should open")
        element(app, "player-panel-more").swipeUp()
        let moreDanmaku = element(app, "player-more-danmaku")
        XCTAssertTrue(moreDanmaku.waitForExistence(timeout: 3),
                      "more panel should list 弹幕")
        moreDanmaku.tap()
        XCTAssertTrue(
            app.navigationBars["弹幕"]
                .waitForExistence(timeout: 5),
            "more-panel 弹幕 row -> 弹幕 sheet")
        element(app, "danmaku-done").tap()
        Thread.sleep(forTimeInterval: 0.5)
        element(app, "player-more-menu").tap()
        XCTAssertTrue(
            element(app, "player-panel-more")
                .waitForExistence(timeout: 5),
            "more panel should reopen")
        element(app, "player-panel-more").swipeUp()
        let moreSubtitles = element(
            app, "player-more-subtitles")
        XCTAssertTrue(
            moreSubtitles.waitForExistence(timeout: 3),
            "more panel should list 字幕")
        moreSubtitles.tap()
        XCTAssertTrue(
            app.navigationBars["字幕"]
                .waitForExistence(timeout: 5),
            "more-panel 字幕 row -> 字幕 sheet")
        element(app, "subtitle-done").tap()
        Thread.sleep(forTimeInterval: 0.5)

        // 更多 / 定时 / 选集 panels by title.
        assertPanel("player-more-menu",
                    panelID: "player-panel-more",
                    title: "更多设置")
        assertPanel("player-sleep-timer",
                    panelID: "player-panel-timer",
                    title: "定时关闭")
        assertPanel("player-episode-list",
                    panelID: "player-panel-episodes",
                    title: "选集")

        // Seek buttons flash their step HUD.
        element(app, "player-seek-forward").tap()
        XCTAssertTrue(
            hudExists(app, containing: "+", timeout: 3),
            "seek-forward should flash +N 秒")
        element(app, "player-seek-back").tap()
        XCTAssertTrue(
            hudExists(app, containing: "-", timeout: 3),
            "seek-back should flash -N 秒")
        screenshot(app, "39-player-control-mapping")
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
        XCTAssertTrue(tapSection(app, "首页"),
                      "home section (with embedded parse) should be tappable")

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

    /// v1.5.1 button-feedback flow: cloud entry points open login
    /// when logged out, row pause/resume toggles with a toast,
    /// detail has exactly one 重新找源 with busy+toast feedback,
    /// pause/start toggle, diagnostics expands, settings actions
    /// toast. Runs on iPhone and iPad simulators.
    func testButtonFeedbackFlow() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-magnet"]
        app.launch()
        XCTAssertTrue(tapSection(app, "首页"), "home section tappable")
        XCTAssertTrue(element(app, "preview-name")
                        .waitForExistence(timeout: 10),
                      "magnet preview should appear")

        // Cloud buttons while logged out must open the login sheet
        // (not silently do nothing), and 取消 must dismiss it.
        for (button, title) in [("cloud-guangya", "光鸭云盘"),
                                ("cloud-pan115", "115 网盘")] {
            let cloud = element(app, button)
            scrollUntilHittable(app, cloud)
            XCTAssertTrue(cloud.isHittable, "\(button) tappable")
            cloud.tap()
            XCTAssertTrue(app.navigationBars[title]
                            .waitForExistence(timeout: 8),
                          "\(button) should open \(title) login")
            screenshot(app, "09-login-\(button)")
            app.buttons["取消"].firstMatch.tap()
            XCTAssertTrue(element(app, "preview-name")
                            .waitForExistence(timeout: 8),
                          "cancel should return to parse preview")
        }

        // Local download -> task list row pause/resume with toast.
        let localDownload = element(app, "local-download")
        scrollUntilHittable(app, localDownload)
        localDownload.tap()
        let rowPause = element(app, "task-row-pause")
        let rowStart = element(app, "task-row-start")
        XCTAssertTrue(rowPause.waitForExistence(timeout: 15)
                        || rowStart.waitForExistence(timeout: 5),
                      "task row action button should exist")
        if rowStart.exists && !rowPause.exists { rowStart.tap() }
        XCTAssertTrue(rowPause.waitForExistence(timeout: 10),
                      "downloading row should offer pause")
        rowPause.tap()
        XCTAssertTrue(toast(app, containing: "已暂停")
                        || rowStart.waitForExistence(timeout: 8),
                      "row pause should toast / flip to start")
        XCTAssertTrue(rowStart.waitForExistence(timeout: 8),
                      "paused row should offer start")
        rowStart.tap()
        XCTAssertTrue(toast(app, containing: "已开始下载")
                        || rowPause.waitForExistence(timeout: 8),
                      "row start should toast / flip to pause")
        screenshot(app, "10-row-feedback")

        // Detail: exactly one 重新找源, busy label then toast.
        let taskTitle = app.staticTexts["Big Buck Bunny"].firstMatch
        scrollUntilHittable(app, taskTitle)
        taskTitle.tap()
        XCTAssertTrue(app.navigationBars["Big Buck Bunny"]
                        .waitForExistence(timeout: 10),
                      "task detail should open")
        let reannounceButtons = app.descendants(matching: .button)
            .matching(identifier: "task-reannounce")
        let reannounce = element(app, "task-reannounce")
        scrollUntilHittable(app, reannounce)
        XCTAssertEqual(reannounceButtons.count, 1,
                       "exactly one 重新找源 button in detail")
        XCTAssertTrue(reannounce.isHittable, "reannounce tappable")
        reannounce.tap()
        XCTAssertTrue(labelExists(app, containing: "正在重新找源", timeout: 3)
                        || toast(app, containing: "已重新向", timeout: 6),
                      "reannounce should show busy/toast feedback")
        XCTAssertTrue(toast(app, containing: "已重新向", timeout: 8),
                      "reannounce should finish with a toast")
        screenshot(app, "11-detail-feedback")

        // Detail pause/start toggle.
        let detailPause = element(app, "task-pause")
        var swipes = 0
        while !detailPause.isHittable && swipes < 6 {
            app.swipeDown()
            swipes += 1
        }
        if detailPause.waitForExistence(timeout: 5) {
            scrollUntilHittable(app, detailPause)
            detailPause.tap()
            XCTAssertTrue(toast(app, containing: "已暂停")
                            || element(app, "task-start")
                                .waitForExistence(timeout: 8),
                          "detail pause should toast / flip to start")
            let detailStart = element(app, "task-start")
            XCTAssertTrue(detailStart.waitForExistence(timeout: 8),
                          "paused detail should offer start")
            detailStart.tap()
            XCTAssertTrue(toast(app, containing: "已开始下载")
                            || element(app, "task-pause")
                                .waitForExistence(timeout: 8),
                          "detail start should toast / flip to pause")
        }

        // Diagnostics disclosure expands to real content.
        let diagnostics = element(app, "diagnostics-toggle")
        scrollUntilHittable(app, diagnostics)
        XCTAssertTrue(diagnostics.exists, "diagnostics toggle exists")
        diagnostics.tap()
        XCTAssertTrue(labelExists(app, containing: "DHT 节点", timeout: 5)
                        || labelExists(app, containing: "Tracker", timeout: 5),
                      "diagnostics should expand")
        screenshot(app, "12-diagnostics-expanded")

        // Switch-to-cloud from detail opens login when logged out.
        let switchCloud = element(app, "cloud-switch-guangya")
        swipes = 0
        while !switchCloud.isHittable && swipes < 6 {
            app.swipeDown()
            swipes += 1
        }
        scrollUntilHittable(app, switchCloud)
        if switchCloud.isHittable {
            switchCloud.tap()
            XCTAssertTrue(app.navigationBars["光鸭云盘"]
                            .waitForExistence(timeout: 8),
                          "改用光鸭云下载 should open login when logged out")
            app.buttons["取消"].firstMatch.tap()
        }

        // Settings: reannounce-all and pickers toast.
        XCTAssertTrue(tapSection(app, "我的"), "me section tappable")
        // 本地下载 has >3 rows: folded into one entry.
        expandMeSection(app, "local-download")
        let meReannounce = element(app, "me-reannounce")
        XCTAssertTrue(reveal(app, meReannounce),
                      "me reannounce tappable")
        meReannounce.tap()
        XCTAssertTrue(toast(app, containing: "重新找源", timeout: 8)
                        || toast(app, containing: "没有下载中", timeout: 8),
                      "settings reannounce should toast")
        // Custom segmented buttons (v1.8.6): every tap toasts,
        // even re-tapping the stored mode (CI run #33: Picker
        // onChange never fired when VPN 兼容 was already the
        // stored mode). Locate by identifier, not label.
        // The segment sits above me-reannounce, so it has been
        // scrolled past and its row may not exist until we
        // scroll back up (CI run #38).
        let vpnSegment = element(app, "me-network-on")
        XCTAssertTrue(reveal(app, vpnSegment, preferDown: true),
                      "network mode VPN segment should exist")
        vpnSegment.tap()
        // Inline status + toast double signal (run #40: toast
        // alone was cleared by the previous toast's cancelled
        // timer; inline text persists).
        XCTAssertTrue(element(app, "me-network-status")
                        .waitForExistence(timeout: 8),
                      "network mode inline status should show")
        XCTAssertTrue(toast(app, containing: "网络模式", timeout: 12),
                      "network mode picker should toast")
        let autoSegment = element(app, "me-network-auto")
        if reveal(app, autoSegment, preferDown: true) {
            autoSegment.tap()
        }
        screenshot(app, "13-settings-feedback")
    }

    /// Parse-page clear button feedback (separate launch so the
    /// magnet flow above keeps its preview).
    func testParseClearFeedback() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-magnet"]
        app.launch()
        XCTAssertTrue(tapSection(app, "首页"), "home section tappable")
        XCTAssertTrue(element(app, "preview-name")
                        .waitForExistence(timeout: 10),
                      "magnet preview should appear")
        let clear = app.buttons.matching(NSPredicate(
            format: "label CONTAINS '清空'")).firstMatch
        scrollUntilHittable(app, clear)
        XCTAssertTrue(clear.isHittable, "clear button tappable")
        clear.tap()
        XCTAssertTrue(toast(app, containing: "已清空", timeout: 8),
                      "clear should toast")
        XCTAssertFalse(element(app, "preview-name").exists,
                       "preview should disappear after clear")
    }
    /// Cloud-play path (v1.5.2 freeze fix): mock signed-URL fetch
    /// presents the player (fullScreenCover), controls respond,
    /// back returns without hanging; fetch failure toasts.
    func testCloudPlayFlow() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-cloud-play", "--uitest-player"]
        app.launch()
        let play = element(app, "cloud-play-mock")
        XCTAssertTrue(play.waitForExistence(timeout: 10),
                      "mock cloud play button should appear")
        play.tap()
        // v1.8 instant-open: loading stage appears immediately,
        // before the mock signed-URL fetch (1.2s) returns.
        XCTAssertTrue(
            element(app, "player-loading")
                .waitForExistence(timeout: 8),
            "player loading stage should appear immediately")
        // Back must be reachable during the loading stage too
        // (CI runs #28/#29: back vanished after kernel menu).
        XCTAssertTrue(
            element(app, "player-back")
                .waitForExistence(timeout: 8),
            "back button should exist during loading stage")
        screenshot(app, "23-cloud-play-loading")
        XCTAssertTrue(
            element(app, "player-more-menu")
                .waitForExistence(timeout: 25),
            "player should open after mock URL fetch")
        screenshot(app, "14-cloud-play")
        let back = element(app, "player-back")
        XCTAssertTrue(back.waitForExistence(timeout: 5),
                      "player back button should exist")
        back.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 10),
                      "back should return to cloud file list")
        element(app, "cloud-play-mock-fail").tap()
        XCTAssertTrue(
            element(app, "player-loading")
                .waitForExistence(timeout: 8),
            "failure path also opens player with loading stage")
        XCTAssertTrue(
            labelExists(app, containing: "获取播放地址失败",
                        timeout: 15),
            "fetch failure should land on error overlay, not freeze")
        XCTAssertTrue(
            element(app, "player-retry").waitForExistence(timeout: 5),
            "error overlay should offer retry")
        app.buttons["返回"].firstMatch.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 10),
                      "error overlay back should return to list")
        screenshot(app, "15-cloud-play-fail")
    }

    /// GuangYa drive grid (v1.7): mock files render as a grid,
    /// long-press opens the context menu, rename dialog appears,
    /// multi-select toggles with a count. Real account APIs are
    /// not exercised (no credentials in CI).
    func testGuangYaDriveGrid() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-guangya-drive"]
        app.launch()
        XCTAssertTrue(tapSection(app, "首页"), "home section tappable")
        let entry = element(app, "home-guangya-drive")
        scrollUntilHittable(app, entry)
        XCTAssertTrue(entry.isHittable, "guangya drive entry tappable")
        entry.tap()
        let cell = element(app, "gy-cell-mock-bbb")
        XCTAssertTrue(cell.waitForExistence(timeout: 10),
                      "mock grid cell should render")
        XCTAssertTrue(element(app, "gy-cell-mock-dir-movies").exists,
                      "folder cell should render")
        screenshot(app, "19-guangya-grid")
        // Long-press context menu -> rename dialog.
        cell.press(forDuration: 1.2)
        let rename = app.buttons.matching(NSPredicate(
            format: "label CONTAINS '重命名'")).firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 8),
                      "context menu should offer rename")
        rename.tap()
        // SwiftUI alert text fields ignore accessibilityIdentifier
        // (CI run #25 hierarchy: the 重命名 alert was up with the
        // field prefilled, but no gy-rename-field element), so
        // locate the field inside the alert itself.
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8),
                      "rename dialog should appear")
        XCTAssertTrue((field.value as? String)?
                        .contains("Big Buck Bunny") ?? false,
                      "rename field prefilled: \(String(describing: field.value))")
        screenshot(app, "20-guangya-rename")
        let cancel = app.alerts.buttons["取消"].firstMatch
        if cancel.waitForExistence(timeout: 5) { cancel.tap() }
        // Multi-select: enter, pick two cells, count shows.
        let toggle = element(app, "gy-select-toggle")
        XCTAssertTrue(toggle.waitForExistence(timeout: 8),
                      "select toggle should exist")
        toggle.tap()
        element(app, "gy-cell-mock-bbb").tap()
        element(app, "gy-cell-mock-poster").tap()
        XCTAssertTrue(labelExists(app, containing: "已选 2", timeout: 8),
                      "selection count should show 2")
        screenshot(app, "21-guangya-select")
        toggle.tap()
    }

    /// GuangYa drive intermittent-error fix (v1.8): a transient
    /// first-load failure auto-retries and recovers; a persistent
    /// failure lands on an error page whose 重试 button works.
    func testGuangYaDriveRetry() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-guangya-flaky"]
        app.launch()
        XCTAssertTrue(tapSection(app, "首页"), "home section tappable")
        let entry = element(app, "home-guangya-drive")
        scrollUntilHittable(app, entry)
        entry.tap()
        XCTAssertTrue(
            element(app, "gy-cell-mock-bbb")
                .waitForExistence(timeout: 15),
            "flaky first load should auto-retry and show the grid")
        screenshot(app, "24-guangya-flaky-recovered")

        app.terminate()
        app.launchArguments = ["--uitest-guangya-error"]
        app.launch()
        XCTAssertTrue(tapSection(app, "首页"), "home section tappable")
        let entry2 = element(app, "home-guangya-drive")
        scrollUntilHittable(app, entry2)
        entry2.tap()
        let retry = element(app, "gy-retry")
        XCTAssertTrue(retry.waitForExistence(timeout: 15),
                      "persistent failure should show error page + retry")
        screenshot(app, "25-guangya-error-page")
        XCTAssertTrue(retry.isHittable, "retry button hittable")
        retry.tap()
        XCTAssertTrue(
            element(app, "gy-cell-mock-bbb")
                .waitForExistence(timeout: 20),
            "manual retry should load the grid")
    }

    /// Local file delete (v1.8): swipe, long-press menu, and
    /// multi-select batch delete, each behind confirmation.
    func testLocalFilesDelete() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-local-files"]
        app.launch()
        // 1.8.287: 首页已下载 row removed (duplicate of
        // the 已下载 dock section, same LocalFilesView).
        XCTAssertTrue(tapSection(app, "已下载"),
                      "downloaded section tappable")
        let rowA = element(app, "local-file-uitest-a.mp4")
        let rowB = element(app, "local-file-uitest-b.mp4")
        let rowC = element(app, "local-file-uitest-c.mp4")
        XCTAssertTrue(rowA.waitForExistence(timeout: 10),
                      "mock local file A should render")
        XCTAssertTrue(rowB.exists && rowC.exists,
                      "mock local files B/C should render")
        // v1.8.20: downloaded files and play history are
        // separate sections; deleting a record must not
        // delete a file.
        XCTAssertTrue(element(app, "local-downloaded-section").exists,
                      "downloaded section should render")
        let historyEntry = element(
            app, "history-entry-uitest-history.mp4")
        scrollUntilHittable(app, historyEntry)
        XCTAssertTrue(historyEntry.exists,
                      "history entry should render in its section")
        XCTAssertTrue(element(app, "play-history-section").exists,
                      "history section should render")
        element(app, "history-delete-uitest-history.mp4").tap()
        XCTAssertTrue(toast(app, containing: "记录已删除", timeout: 8),
                      "history delete should toast")
        XCTAssertFalse(historyEntry.exists,
                       "history entry gone after record delete")
        scrollUntilHittable(app, rowA)
        XCTAssertTrue(rowA.exists,
                      "deleting a record must not delete files")
        screenshot(app, "26-local-files")

        func confirmDelete() {
            let confirm = app.buttons.matching(NSPredicate(
                format: "label CONTAINS '删除' AND label CONTAINS '个文件'"))
                .firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: 8),
                          "delete confirmation should appear")
            confirm.tap()
        }

        // Swipe-to-delete A. Coordinate drag instead of
        // swipeLeft (CI run #28: swipeLeft on the row left the
        // event loop unresponsive and no action appeared; a
        // slow press-drag is how a finger reveals swipe actions
        // and is not swallowed by the context-menu recognizer).
        scrollUntilHittable(app, rowA)
        XCTAssertTrue(rowA.isHittable, "row A hittable before swipe")
        // Standard swipeLeft first (row is now plain content +
        // swipeActions); coordinate drag as fallback. Assert on
        // the swipe action's own identifier so the always-visible
        // trash button cannot satisfy this by accident.
        // SwiftUI does not reliably surface accessibility
        // identifiers on swipe-action buttons; the revealed
        // action's exact label 删除 is equally specific here
        // (the always-visible trash button is 删除文件, and no
        // menu is open yet), so accept either locator. The
        // assertion is unchanged: swipe must reveal delete.
        let swipeDelete = app.buttons.matching(NSPredicate(
            format: "identifier == 'local-swipe-delete' "
                + "OR label == '删除'")).firstMatch
        // Slow simulators drop fast flicks and short drags;
        // alternate swipeLeft with a long drag, up to three
        // attempts, before asserting. The drag must be fast:
        // a slow press-drag trips the row's 0.6s long-press
        // menu instead of the List swipe pan (CI run #38).
        // Drag the CELL, not the identified inner row element
        // (run #40 hierarchy: local-file-* element is only the
        // 36.7pt content inside the 58.7pt cell; swiping it
        // never engaged the cell pan). Alternate cell
        // swipeLeft with a slow press-drag across the cell —
        // slow, because a fast flick can bounce back closed
        // before the snapshot; hold at the end so the action
        // stays revealed.
        // Custom swipe row (run #41: List swipeActions never
        // revealed); drag the row element itself.
        var revealed = false
        for attempt in 0..<4 where !revealed {
            if attempt % 2 == 0 {
                rowA.swipeLeft()
            } else {
                let start = rowA.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
                let end = rowA.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
                start.press(forDuration: 0.1,
                            thenDragTo: end,
                            withVelocity: .slow,
                            thenHoldForDuration: 0.6)
            }
            revealed = swipeDelete.waitForExistence(timeout: 4)
        }
        XCTAssertTrue(revealed, "swipe should reveal delete")
        screenshot(app, "26b-local-swipe-delete")
        swipeDelete.tap()
        confirmDelete()
        XCTAssertTrue(toast(app, containing: "已删除 1 个文件", timeout: 8),
                      "swipe delete should toast")
        XCTAssertFalse(rowA.exists, "A should be gone after swipe delete")

        // Long-press menu delete B.
        rowB.press(forDuration: 1.2)
        let menuDelete = app.buttons.matching(NSPredicate(
            format: "label == '删除'")).firstMatch
        XCTAssertTrue(menuDelete.waitForExistence(timeout: 8),
                      "context menu should offer delete")
        menuDelete.tap()
        confirmDelete()
        XCTAssertTrue(toast(app, containing: "已删除 1 个文件", timeout: 8),
                      "menu delete should toast")
        XCTAssertFalse(rowB.exists, "B should be gone after menu delete")

        // Multi-select batch delete C.
        element(app, "local-select-toggle").tap()
        rowC.tap()
        XCTAssertTrue(labelExists(app, containing: "已选 1", timeout: 8),
                      "selection count should show 1")
        element(app, "local-batch-delete").tap()
        confirmDelete()
        XCTAssertTrue(toast(app, containing: "已删除 1 个文件", timeout: 8),
                      "batch delete should toast")
        XCTAssertFalse(rowC.exists, "C should be gone after batch delete")
        screenshot(app, "27-local-files-deleted")
    }

    /// v1.8.73 挂载文件夹: seeded mount lists its video,
    /// remove drops only the authorization row.
    func testMountedFolder() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-local-files"]
        app.launch()
        XCTAssertTrue(tapSection(app, "已下载"),
                      "downloaded section tappable")
        XCTAssertTrue(element(app, "mount-folder-add")
            .waitForExistence(timeout: 10),
                      "mount folder button should render")
        let mountRow = element(app, "mount-row-uitest-mount")
        XCTAssertTrue(mountRow.waitForExistence(timeout: 10),
                      "seeded mount should render")
        screenshot(app, "40-mounted-folders")
        mountRow.tap()
        let video = element(app, "mount-video-uitest-mount.mp4")
        XCTAssertTrue(video.waitForExistence(timeout: 10),
                      "mounted folder should list its video")
        screenshot(app, "40b-mounted-folder-videos")
        // Back by label, not navigationBars.buttons[0]: on
        // iPad that first button is the sidebar toggle, so
        // the tap never left this page (CI #107:
        // mount-remove never rendered). System back label
        // is the previous title 已下载文件.
        let back = app.buttons.matching(NSPredicate(
            format: "label CONTAINS '已下载' "
                + "OR label == 'Back' OR label == '返回'"))
            .firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 8),
                      "back button should exist")
        back.tap()
        let remove = element(app, "mount-remove-uitest-mount")
        XCTAssertTrue(remove.waitForExistence(timeout: 10),
                      "remove mount button should render")
        remove.tap()
        let confirm = element(app, "mount-remove-confirm")
        XCTAssertTrue(confirm.waitForExistence(timeout: 8),
                      "remove confirmation should appear")
        confirm.tap()
        XCTAssertTrue(toast(app, containing: "已移除挂载",
                            timeout: 8),
                      "remove mount should toast")
        XCTAssertFalse(mountRow.exists,
                       "mount row gone after remove")
    }

    /// 1.8.251 回归（真机 1.8.250 点挂载直接
    /// 弹失败、系统选择器不弹）：点「挂载文件
    /// 夹」必须先弹系统文档选择器，任何签名
    /// 身份都不许预检拦截。模拟器身份 verdict
    /// 非 ok，正好覆盖旧预检拦截形状。
    func testMountTapPresentsSystemPicker() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-local-files"]
        app.launch()
        XCTAssertTrue(tapSection(app, "已下载"),
                      "downloaded section tappable")
        let add = element(app, "mount-folder-add")
        XCTAssertTrue(add.waitForExistence(timeout: 10),
                      "mount add menu should render")
        add.tap()
        let pick = element(app, "mount-folder-pick")
        XCTAssertTrue(pick.waitForExistence(timeout: 8),
                      "mount folder menu item should appear")
        pick.tap()
        // System document picker: Cancel/取消 button
        // or its navigation/search chrome. The old
        // preflight showed our own failure dialog
        // instead and none of these appeared.
        let cancel = app.buttons.matching(NSPredicate(
            format: "label == 'Cancel' OR label == '取消'"))
            .firstMatch
        let pickerChrome = app.searchFields.firstMatch
        let appeared = cancel.waitForExistence(timeout: 10)
            || pickerChrome.waitForExistence(timeout: 5)
        XCTAssertTrue(appeared,
                      "system document picker must present on mount tap")
        screenshot(app, "40c-mount-system-picker")
        XCTAssertFalse(
            labelExists(app, containing: "没挂载上", timeout: 2),
            "no failure dialog before user picks")
        if cancel.exists { cancel.tap() }
    }

    /// v1.8.8 theme switch: 清透玻璃 / 原版深色 / 跟随系统 in
    /// 我的, immediate effect + persisted. Screenshots show each
    /// theme; restores 清透玻璃 at the end so the persisted
    /// choice cannot leak into other tests.
    func testThemeSwitch() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-tabs"]
        app.launch()
        XCTAssertTrue(sectionExists(app, "首页"),
                      "home section should appear")
        screenshot(app, "28-theme-glass-home")
        XCTAssertTrue(tapSection(app, "我的"), "me section tappable")

        for (identifier, label, shot) in [
            ("theme-original", "原版深色", "29-theme-original"),
            ("theme-system", "跟随系统", "30-theme-system"),
            ("theme-glass", "清透玻璃", "31-theme-glass"),
        ] {
            // Theme section is below the fold and List does not
            // create offscreen rows: scroll to it instead of
            // waiting for it to exist (CI run #38).
            let row = element(app, identifier)
            XCTAssertTrue(reveal(app, row),
                          "\(label) theme row should exist")
            row.tap()
            // Shell rebuilds on switch and the list scrolls
            // back to the top; reveal the row again and assert
            // the selected trait landed on it.
            let selected = element(app, identifier)
            XCTAssertTrue(reveal(app, selected),
                          "\(label) row should survive theme rebuild")
            XCTAssertTrue(selected.isSelected,
                          "\(label) should be the selected theme")
            // Effective appearance must follow the choice:
            // glass/original are fixed dark; system reports
            // whichever appearance the simulator is in. The
            // old build kept dark after switching to system
            // (preferredColorScheme .dark -> nil never
            // cleared), which selection alone did not catch.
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
            screenshot(app, shot)
        }
    }

    /// v1.8.31: 视频源聚合 (mock source) search -> detail ->
    /// episode -> player, plus subtitle sheet opens.
    func testVideoSourcesAndSubtitles() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-sources"]
        app.launch()
        XCTAssertTrue(tapSection(app, "视频源"),
                      "视频源 tab should exist")
        let input = element(app, "sources-search-input")
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("演示")
        let search = element(app, "sources-search-button")
        XCTAssertTrue(waitHittable(search))
        search.tap()
        let result = element(app, "source-result-1")
        XCTAssertTrue(result.waitForExistence(timeout: 10),
                      "mock source result should appear")
        screenshot(app, "33-sources-search")
        result.tap()
        let episode = element(app, "source-episode-第1集")
        XCTAssertTrue(episode.waitForExistence(timeout: 10),
                      "episode list should appear")
        screenshot(app, "34-source-detail")
        episode.tap()
        let back = element(app, "player-back")
        XCTAssertTrue(back.waitForExistence(timeout: 15),
                      "player should open from source episode")
        // Subtitle sheet via more panel.
        let more = element(app, "player-more-menu")
        if waitHittable(more, timeout: 5) {
            more.tap()
            if let subs = hittableMenuItem(app, "player-more-subtitles") {
                subs.tap()
                XCTAssertTrue(element(app, "subtitle-import")
                    .waitForExistence(timeout: 10),
                    "subtitle sheet should open")
                screenshot(app, "35-subtitle-sheet")
                element(app, "subtitle-done").tap()
            }
        }
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
    }
    /// v1.8.39: category row + poster grid + source
    /// picker, episode prev/next + long-press boost.
    func testSourceGridCategoryPicker() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-sources"]
        app.launch()
        XCTAssertTrue(tapSection(app, "视频源"),
                      "视频源 tab should exist")
        let grid = element(app, "sources-grid")
        XCTAssertTrue(grid.waitForExistence(timeout: 10),
                      "poster grid should appear")
        let category = element(app, "sources-category-2")
        XCTAssertTrue(category.waitForExistence(timeout: 10),
                      "category row should appear")
        category.tap()
        XCTAssertTrue(element(app, "source-result-1")
            .waitForExistence(timeout: 10))
        // Grid cells must not overlap (v1.8.55 device
        // report: intrinsic image sizing overflowed into
        // neighbouring cells).
        let cell1 = element(app, "source-result-1").frame
        let cell2 = element(app, "source-result-2").frame
        let cell4 = element(app, "source-result-4").frame
        XCTAssertFalse(cell1.intersects(cell2),
                       "grid cells 1/2 overlap: \(cell1) \(cell2)")
        XCTAssertFalse(cell1.intersects(cell4),
                       "grid cells 1/4 overlap: \(cell1) \(cell4)")
        XCTAssertEqual(cell1.width, cell2.width,
                       accuracy: 2, "uniform cell width")
        screenshot(app, "36-source-grid")
        let picker = element(app, "sources-select")
        XCTAssertTrue(waitHittable(picker),
                      "left-top source picker should exist")
        picker.tap()
        XCTAssertTrue(element(app, "sources-picker-popup")
            .waitForExistence(timeout: 10),
            "tap should open the small source popup")
        XCTAssertTrue(element(app, "source-pick-演示源")
            .waitForExistence(timeout: 10),
            "popup should list sources")
        // 小弹窗只有源列表:自定义添加只在源管理里。
        XCTAssertFalse(element(app, "source-custom-add")
            .exists,
            "custom add should not be in the popup")
        screenshot(app, "37-source-picker")
        // 点选即切并关闭,不开大窗口。
        element(app, "source-pick-演示源").tap()
        XCTAssertFalse(element(app, "sources-picker-popup")
            .waitForExistence(timeout: 2),
            "popup should close after picking")
        // Long-press left-top goes straight to management.
        XCTAssertTrue(waitHittable(picker))
        picker.press(forDuration: 1.0)
        XCTAssertTrue(element(app, "source-new-name")
            .waitForExistence(timeout: 10),
            "long-press should open source management "
            + "with custom add on top")
        screenshot(app, "37b-source-manage")
        element(app, "sources-manage-done").tap()
        let result = element(app, "source-result-1")
        XCTAssertTrue(waitHittable(result))
        result.tap()
        XCTAssertTrue(element(app, "source-detail-poster")
            .waitForExistence(timeout: 10),
            "detail should show poster thumbnail")
        screenshot(app, "37c-source-detail")
        // Dock tap in detail pops back to the grid
        // (v1.8.67 device report: dock did nothing here).
        if element(app, "tab-4").exists {
            element(app, "tab-4").tap()
            XCTAssertTrue(element(app, "source-result-1")
                .waitForExistence(timeout: 10),
                "dock tap should pop detail to grid")
            element(app, "source-result-1").tap()
        }
        let episode = element(app, "source-episode-第1集")
        XCTAssertTrue(episode.waitForExistence(timeout: 10))
        episode.tap()
        let next = element(app, "player-next-episode")
        XCTAssertTrue(next.waitForExistence(timeout: 15),
                      "next episode button should appear")
        let prev = element(app, "player-prev-episode")
        XCTAssertTrue(prev.exists)
        XCTAssertFalse(prev.isEnabled,
                       "prev disabled on first episode")
        // Time label must stay on one line in episode mode
        // (run #95: squeezed into a vertical column).
        let time = element(app, "player-time")
        XCTAssertTrue(time.waitForExistence(timeout: 5),
                      "player time label should exist")
        XCTAssertGreaterThan(time.frame.width, 60,
            "time label one line, got \(time.frame)")
        XCTAssertLessThan(time.frame.height, 30,
            "time label not wrapped, got \(time.frame)")
        screenshot(app, "38-episode-player")
        next.tap()
        XCTAssertTrue(element(app, "player-hud")
            .waitForExistence(timeout: 10))
        // CI #118: element.press on the video surface left
        // no boost capsule (it vanishes on release) and the
        // next-episode HUD had already expired. Press the
        // screen centre by coordinate (no AX scroll-to-
        // visible), retry once, and accept the restore HUD
        // the player now flashes on release.
        var boostOK = false
        for _ in 0..<3 where !boostOK {
            // Upper third, not dead centre: the centred
            // buffering/error cards can cover the gesture
            // layer there (CI #128 iPad).
            app.coordinate(withNormalizedOffset:
                CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 1.4)
            boostOK = element(app, "player-boost")
                .waitForExistence(timeout: 3)
                || hudExists(app, containing: "倍速", timeout: 3)
        }
        XCTAssertTrue(boostOK,
            "long-press boost hint should appear")
        element(app, "player-back").tap()
    }

    /// v1.8.66: download queue at the top of 任务 with
    /// realtime speed, size and ETA (seeded mock item).
    func testDownloadQueue() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-download-queue"]
        app.launch()
        XCTAssertTrue(tapSection(app, "任务"),
                      "tasks section tappable")
        XCTAssertTrue(element(app, "download-queue-section")
                        .waitForExistence(timeout: 10),
                      "download queue section should appear")
        let item = element(app, "queue-item-uitest-queue.mp4")
        XCTAssertTrue(item.waitForExistence(timeout: 10),
                      "queue item should appear")
        XCTAssertTrue(labelExists(app, containing: "/s"),
                      "realtime speed should show")
        XCTAssertTrue(labelExists(app, containing: "剩余"),
                      "ETA should show")
        XCTAssertTrue(element(
            app, "queue-pause-uitest-queue.mp4")
            .waitForExistence(timeout: 5),
                      "pause button should show")
        XCTAssertTrue(element(
            app, "queue-delete-uitest-queue.mp4").exists,
                      "delete button should show")
        element(app, "queue-pause-uitest-queue.mp4").tap()
        XCTAssertTrue(element(
            app, "queue-resume-uitest-queue.mp4")
            .waitForExistence(timeout: 5),
                      "resume button after pause")
        screenshot(app, "39-download-queue")
    }

    /// v1.8.77 feedback entry: 我的 -> 反馈, text/photo picker,
    /// share/copy fallback and Telegram credential fields exist;
    /// send stays disabled until configured + content present.
    func testFeedbackEntry() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-tabs"]
        app.launch()
        XCTAssertTrue(tapSection(app, "我的"), "me section tappable")
        // 关于 has >3 rows: folded into one entry.
        expandMeSection(app, "about")
        let entry = element(app, "me-feedback")
        XCTAssertTrue(reveal(app, entry), "feedback entry should exist")
        // CI #117: reveal() only checks isHittable, which
        // stays true for a row parked under the floating tab
        // capsule — the tap then lands on the capsule and
        // never navigates (same trap as runs #53/#54).
        // Scroll until the row also clears the capsule,
        // and retry once if the editor still does not show.
        // CI #122 (iPad): editor never appeared after two
        // element taps. Element.tap() can resolve to a
        // stale/zero hit point on a List row that just
        // scrolled; tap the row centre by coordinate like
        // a finger, re-querying the frame each attempt,
        // and keep a diagnostic screenshot if it still
        // does not navigate.
        var editorShown = false
        for _ in 0..<3 where !editorShown {
            scrollUntilHittable(app, entry)
            if entry.exists, entry.frame.width > 0,
               app.frame.contains(entry.frame) {
                app.coordinate(withNormalizedOffset: CGVector(
                    dx: entry.frame.midX / app.frame.width,
                    dy: entry.frame.midY / app.frame.height)).tap()
            } else if entry.exists {
                entry.tap()
            }
            editorShown = element(app, "feedback-text")
                .waitForExistence(timeout: 8)
        }
        if !editorShown {
            screenshot(app, "41-feedback-missing")
        }
        XCTAssertTrue(editorShown,
                      "feedback text editor should appear")
        XCTAssertTrue(element(app, "feedback-pick-photo").exists,
                      "photo picker should exist")
        XCTAssertTrue(element(app, "feedback-category").exists,
                      "category picker should exist")
        XCTAssertTrue(element(app, "feedback-include-log").exists,
                      "include-log toggle should exist")
        XCTAssertTrue(element(app, "feedback-send").exists,
                      "send button should exist")
        // 中转已内置:地址与 TG 机器人填写区不再展示,
        // 用户只看到类别/文字/图片/日志/发送。
        XCTAssertFalse(element(app, "feedback-relay-url")
            .exists, "relay url field should be hidden")
        XCTAssertFalse(element(app, "feedback-token").exists,
                       "token field should be hidden")
        XCTAssertFalse(element(app, "feedback-chat-id").exists,
                       "chat id field should be hidden")
        XCTAssertFalse(element(app, "feedback-share").exists,
                       "share fallback should be hidden")
        XCTAssertFalse(element(app, "feedback-copy").exists,
                       "copy fallback should be hidden")
        screenshot(app, "41-feedback")
    }

    /// 我的分组折叠: >3-row groups show one entry row,
    /// tapping expands to the real rows, tapping again
    /// collapses; <=3-row groups （主题 3) stay flat.
    /// Expanded state persists in AppStorage, so this
    /// test normalises to folded first.
    func testMeSectionFolding() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-tabs"]
        app.launch()
        XCTAssertTrue(tapSection(app, "我的"),
                      "me section tappable")
        let header = element(app, "me-section-local-download")
        XCTAssertTrue(reveal(app, header),
                      "folded 本地下载 entry should exist")
        if (header.value as? String) == "已展开" {
            scrollUntilHittable(app, header)
            header.tap()
        }
        XCTAssertEqual(header.value as? String, "已收起",
                       "本地下载 should start folded")
        XCTAssertFalse(element(app, "me-reannounce").exists,
                       "folded group hides its rows")
        screenshot(app, "42-me-folded")
        scrollUntilHittable(app, header)
        header.tap()
        XCTAssertEqual(header.value as? String, "已展开",
                       "tap expands the group")
        XCTAssertTrue(element(app, "me-reannounce")
                        .waitForExistence(timeout: 5),
                      "expanded group shows its rows")
        screenshot(app, "43-me-expanded")
        // 主题 is exactly 3 rows: flat, no fold entry,
        // style rows reachable without expanding.
        XCTAssertFalse(element(app, "me-section-theme")
                        .exists,
                       "3-row 主题 group must not fold")
        XCTAssertTrue(reveal(app, element(app, "theme-glass")),
                      "theme rows flat and reachable")
    }

    /// 主观视角片单内嵌:我的 -> 片单入口 -> 本地
    /// WKWebView 打开(离线资源),重载按钮在。
    func testPOVListEntry() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-tabs"]
        app.launch()
        XCTAssertTrue(tapSection(app, "我的"),
                      "me section tappable")
        let entry = element(app, "me-pov-list")
        XCTAssertTrue(reveal(app, entry),
                      "pov list entry should exist")
        var shown = false
        for _ in 0..<3 where !shown {
            scrollUntilHittable(app, entry)
            if entry.exists, entry.frame.width > 0,
               app.frame.contains(entry.frame) {
                app.coordinate(withNormalizedOffset: CGVector(
                    dx: entry.frame.midX / app.frame.width,
                    dy: entry.frame.midY / app.frame.height)).tap()
            } else if entry.exists {
                entry.tap()
            }
            shown = element(app, "pov-webview")
                .waitForExistence(timeout: 10)
        }
        if !shown {
            screenshot(app, "44-pov-missing")
        }
        XCTAssertTrue(shown, "bundled pov webview should appear")
        XCTAssertTrue(element(app, "pov-reload").exists,
                      "pov reload button should exist")
        screenshot(app, "44-pov-list")
    }
}
