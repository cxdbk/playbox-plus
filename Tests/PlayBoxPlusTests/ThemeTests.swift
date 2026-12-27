import SwiftUI
import UIKit
import XCTest
@testable import PlayBoxPlus

/// 主题决策纯逻辑:三主题的玻璃/浅色/窗口 override 映射。
/// 1.8.91 真机 bug(主题切换不生效、切后台才生效、跟随系统
/// 没和系统深色联动)的修复在视图层(各主题表面自观察
/// PBThemeStore + trait 探针),这里锁住决策层不回退;
/// 即时生效与导航栈保留由 ThemeSwitchUITests 覆盖。
/// 不触碰 PBThemeStore.shared,避免污染持久化主题选择。
final class ThemeTests: XCTestCase {

    func testThreeThemesInPickerOrder() {
        XCTAssertEqual(
            PBThemeStyle.allCases,
            [.glass, .original, .system])
        XCTAssertEqual(PBThemeStyle.glass.label, "清透玻璃")
        XCTAssertEqual(PBThemeStyle.original.label, "原版深色")
        XCTAssertEqual(PBThemeStyle.system.label, "跟随系统")
        // Raw values are the persisted UserDefaults values and
        // the theme-<raw> accessibility identifiers.
        XCTAssertEqual(PBThemeStyle.glass.rawValue, "glass")
        XCTAssertEqual(PBThemeStyle.original.rawValue, "original")
        XCTAssertEqual(PBThemeStyle.system.rawValue, "system")
    }

    func testGlassResolution() {
        XCTAssertTrue(PBTheme.resolvedIsGlass(.glass))
        XCTAssertFalse(PBTheme.resolvedIsGlass(.original))
        // 跟随系统 is glass surfaces in both appearances.
        XCTAssertTrue(PBTheme.resolvedIsGlass(.system))
    }

    func testLightResolutionOnlySystemFollowsSystem() {
        // Fixed-dark themes stay dark whatever the system says.
        XCTAssertFalse(PBTheme.resolvedIsLight(
            .glass, systemIsLight: true))
        XCTAssertFalse(PBTheme.resolvedIsLight(
            .glass, systemIsLight: false))
        XCTAssertFalse(PBTheme.resolvedIsLight(
            .original, systemIsLight: true))
        XCTAssertFalse(PBTheme.resolvedIsLight(
            .original, systemIsLight: false))
        // 跟随系统 mirrors the system appearance both ways.
        XCTAssertTrue(PBTheme.resolvedIsLight(
            .system, systemIsLight: true))
        XCTAssertFalse(PBTheme.resolvedIsLight(
            .system, systemIsLight: false))
    }

    func testWindowOverrideMapping() {
        // Fixed-dark themes pin the window dark; 跟随系统
        // clears the override (.unspecified) so the window
        // follows the system live. Anything else (e.g. pinning
        // .light/.dark for system) breaks 系统深浅联动.
        XCTAssertEqual(
            PBTheme.windowOverride(for: .glass), .dark)
        XCTAssertEqual(
            PBTheme.windowOverride(for: .original), .dark)
        XCTAssertEqual(
            PBTheme.windowOverride(for: .system), .unspecified)
    }

    func testRowFillResolution() {
        // 原版深色: solid card fill in both system appearances.
        XCTAssertEqual(
            PBTheme.rowFill(style: .original,
                            systemIsLight: true),
            PBTheme.card)
        XCTAssertEqual(
            PBTheme.rowFill(style: .original,
                            systemIsLight: false),
            PBTheme.card)
        // 玻璃(固定深色): faint white wash.
        XCTAssertEqual(
            PBTheme.rowFill(style: .glass,
                            systemIsLight: true),
            Color.white.opacity(0.045))
        // 跟随系统: light appearance gets the brighter wash,
        // dark appearance matches fixed-dark glass.
        XCTAssertEqual(
            PBTheme.rowFill(style: .system,
                            systemIsLight: true),
            Color.white.opacity(0.36))
        XCTAssertEqual(
            PBTheme.rowFill(style: .system,
                            systemIsLight: false),
            Color.white.opacity(0.045))
    }
}
