import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// 签名身份诊断 — 证书签挂载被拒的判别器。
///
/// 背景：巨魔（TrollStore）保留包内 ldid 伪签名的
/// entitlements（application-identifier =
/// PLAYBOX001.com.blmay.playboxplus，后缀 == bundle
/// id），原地文件夹授权（asCopy=false）正常。证书签
/// （lssign/Feather/AltStore 等）重签时改写身份，
/// 常见三种坏法，App 内无法修复、只能判别 + 兜底：
/// 1. 签名工具改了 bundle id（防封/防冲突加随机
///    后缀），但 entitlements 里 application-
///    identifier 后缀没跟着改（或反过来）→ 后缀与
///    bundle id 不一致，系统拒绝原地授权，选择器
///    点「打开」按 cancelled 返回（openSeconds 11
///    的真机日志即此形状）。
/// 2. 签名工具「保留原 entitlements」：假身份
///    PLAYBOX001.* 被原样保留，与证书 team 不符
///    → 同样被拒（巨魔下是对的，证书签下是错的）。
/// 3. 签名工具剥离 entitlements，或用通配 App ID
///    （TEAM.*）的描述文件：无显式 application-
///    identifier 后缀，原地授权可能不发。
/// 另外包内假 app-group / keychain 组若被合并保留，
/// 描述文件里没有对应组，也会引发安装/沙盒冲突——
/// Packaging/PlayBoxPlus.entitlements 已精简为只
/// 留 application-identifier + team-identifier。
///
/// 本文件只读判别：bundle id、自身 entitlements
/// （SecTask 私有符号 dlsym，取不到记 unreadable）、
/// embedded.mobileprovision（证书签才有，巨魔没有）。
/// 结论写 AppLog（category "files"），挂载被拒时
/// 界面按 verdict 给针对性说法并弹兜底。
enum SigningDiagnostics {

    enum Verdict: String, Equatable {
        /// 后缀 == bundle id：身份形状正确，
        /// 被拒另有原因（隐私开关/文件夹位置）。
        case ok
        /// 无 application-identifier（被剥离）。
        case missing
        /// 后缀与 bundle id 不一致（改 id /
        /// 保留假身份）。
        case suffixMismatch = "suffix-mismatch"
        /// 通配 App ID（TEAM.* / TEAM.com.x.*）。
        case wildcard
        /// entitlements 读不到（SecTask 不可用）。
        case unreadable
    }

    struct Identity: Equatable {
        var bundleID: String
        var applicationIdentifier: String?
        var teamIdentifier: String?
        var keychainGroups: [String]
        var appGroups: [String]
        var provisionPresent: Bool
        var provisionAppID: String?
        var provisionTeam: String?
        /// entitlements 读到了没有（SecTask 成功）。
        var entitlementsReadable: Bool

        var verdict: Verdict {
            SigningDiagnostics.verdict(
                bundleID: bundleID,
                applicationIdentifier:
                    applicationIdentifier,
                entitlementsReadable:
                    entitlementsReadable)
        }

        /// 包内假身份被证书签原样保留：app-id 还是
        /// PLAYBOX001 前缀，但描述文件 team 不是它。
        var fakeEntitlementsPreserved: Bool {
            guard provisionPresent,
                  let appID = applicationIdentifier,
                  appID.hasPrefix(
                    SigningDiagnostics.fakeTeamPrefix
                        + ".")
            else { return false }
            return provisionTeam
                != SigningDiagnostics.fakeTeamPrefix
        }
    }

    static let fakeTeamPrefix = "PLAYBOX001"

    // MARK: - Pure verdict logic (unit-tested)

    /// application-identifier 形状：<team>.<bundle
    /// id>，team 本身不含点，bundle id 含点，所以
    /// 只切第一个点。返回点后的后缀（本应等于
    /// bundle id）；无点/后缀为空返回 nil。
    static func applicationIdentifierSuffix(
        _ applicationIdentifier: String?
    ) -> String? {
        guard let appID = applicationIdentifier,
              let dot = appID.firstIndex(of: ".")
        else { return nil }
        let suffix = String(
            appID[appID.index(after: dot)...])
        return suffix.isEmpty ? nil : suffix
    }

    static func verdict(
        bundleID: String,
        applicationIdentifier: String?,
        entitlementsReadable: Bool = true
    ) -> Verdict {
        guard entitlementsReadable else {
            return .unreadable
        }
        guard let appID = applicationIdentifier,
              !appID.isEmpty
        else { return .missing }
        guard let suffix =
            applicationIdentifierSuffix(appID)
        else { return .suffixMismatch }
        if suffix == bundleID { return .ok }
        if suffix == "*" { return .wildcard }
        if suffix.hasSuffix(".*") {
            let prefix = String(suffix.dropLast(2))
            if bundleID == prefix
                || bundleID.hasPrefix(prefix + ".") {
                return .wildcard
            }
        }
        return .suffixMismatch
    }

    /// 原地 picker 呈现策略：永远先弹系统
    /// 选择器。签名诊断只记日志、被拒后给
    /// 判别话，绝不预检拦截（1.8.250 预检
    /// 导致点挂载直接弹失败、选择器不弹，
    /// 真机否决）。用户选完后系统拒绝再走
    /// 兜底弹窗处理。
    static func shouldPresentInPlacePicker(
        verdict: Verdict
    ) -> Bool {
        _ = verdict
        return true
    }

    /// 按 verdict 给用户的一句判别话（挂载被拒
    /// 弹窗/提示用），不猜测超出证据的原因。
    static func guidance(for identity: Identity) -> String {
        if identity.fakeEntitlementsPreserved {
            return "判别：签名工具保留了包内假身份"
                + "（application-identifier 还是 "
                + (identity.applicationIdentifier ?? "?")
                + "），与证书 team 不符，系统不发"
                + "原地授权。重签时关掉「保留"
                + " entitlements/保留权限」，让签名"
                + "工具用描述文件的身份重写，且不要"
                + "改 bundle id。"
        }
        switch identity.verdict {
        case .ok:
            return "判别：签名身份形状正常"
                + "（application-identifier 后缀与"
                + " bundle id 一致），被拒更可能是"
                + "文件夹位置或「文件和文件夹」隐私"
                + "开关，见下方判别办法。"
        case .missing:
            return "判别：装完的 App 没有 "
                + "application-identifier，签名工具"
                + "剥离了 entitlements，系统不发原地"
                + "授权。重签时不要剥离/清空权限，"
                + "或换保留描述文件身份的签名方式。"
        case .suffixMismatch:
            // 确切解法二选一，后缀从当场身份算出，
            // 不让用户自己对着 app-id 猜哪段是后缀。
            // ①把 bundle id 改成 app-id 后缀；
            // ②不改 bundle id，导入随包提供的
            // PlayBoxPlus-cert.entitlements（后缀=
            // 原 bundle id）+「开启文件访问」。
            // LCSign 没有「使用证书 Bundle ID」
            // 选项，描述文件 App ID 是随机后缀；
            // 它的「修复文件导入」改坏导入通道，
            // 此前选它点挂载闪退。别人软件不用改包名
            // 是因为它们的文件导入是拷贝导入
            // (asCopy=true，不需原地授权)；原地
            // 挂载 (asCopy=false) 任何 App 在
            // 身份不一致时都会被系统拒绝，
            // SenPlayer 能挂是巨魔/App Store
            // 身份本来就对齐。
            let suffix = applicationIdentifierSuffix(
                identity.applicationIdentifier) ?? "?"
            let certFileNote =
                identity.bundleID
                    == "com.blmay.playboxplus"
                ? "（application-identifier 后缀="
                    + "com.blmay.playboxplus，与当前 "
                    + "bundle id 一致）"
                : "（先把文件里 application-"
                    + "identifier 后缀改成当前 "
                    + "bundle id「"
                    + identity.bundleID + "」）"
            return "判别：application-identifier"
                + " 后缀与 bundle id 不一致（bundle="
                + identity.bundleID + "，app-id="
                + (identity.applicationIdentifier ?? "?")
                + "），系统不发原地授权，App 内改"
                + "不了签名。确切解法二选一，重签"
                + "重装后再挂载：①在签名软件里把 "
                + "bundle id 改成 app-id 后缀「"
                + suffix + "」再签（改 bundle id "
                + "等于一个新 App，旧数据不跟随，"
                + "要留的先备份）；②不改 bundle id："
                + "在签名软件里导入我们提供的 "
                + "PlayBoxPlus-cert.entitlements"
                + certFileNote
                + "，并选「开启文件访问」、不要选"
                + "「修复文件导入」（真机选它点挂载"
                + "闪退）。改完重装先看日志 signing "
                + "diag 的 verdict=ok 再挂载；仍是 "
                + "suffix-mismatch 说明签名软件没按"
                + "所选方式改写身份，改走①。"
        case .wildcard:
            return "判别：描述文件是通配 App ID（"
                + (identity.applicationIdentifier ?? "?")
                + "），通配身份可能不发原地文件夹"
                + "授权。换显式 App ID（后缀="
                + identity.bundleID
                + "）的描述文件重签再试。"
        case .unreadable:
            return "判别：读不到自身 entitlements，"
                + "无法确认签名身份；日志里 signing "
                + "diag 那行有 bundle id 与描述文件"
                + "信息，可据此判别。"
        }
    }

    // MARK: - Provision parsing (unit-tested)

    /// embedded.mobileprovision 是 CMS 签名包，
    /// 内嵌一段 XML plist；截出 plist 段解析。
    static func parseProvisionPlist(
        _ data: Data
    ) -> [String: Any]? {
        guard let start = data.range(
            of: Data("<?xml".utf8))?.lowerBound,
              let end = data.range(
                of: Data("</plist>".utf8),
                options: .backwards)?.upperBound,
              start < end
        else { return nil }
        let slice = data[start..<end]
        return (try? PropertyListSerialization
            .propertyList(
                from: slice, options: [],
                format: nil)) as? [String: Any]
    }

    static func provisionFields(
        _ plist: [String: Any]
    ) -> (appID: String?, team: String?) {
        let ents = plist["Entitlements"]
            as? [String: Any]
        let appID = ents?["application-identifier"]
            as? String
        let team = (plist["TeamIdentifier"]
            as? [String])?.first
            ?? ents?[
                "com.apple.developer.team-identifier"]
                as? String
        return (appID, team)
    }

    // MARK: - Live identity

    static func current() -> Identity {
        let bundleID = Bundle.main.bundleIdentifier
            ?? "?"
        let ents = ownEntitlements()
        let provisionURL = Bundle.main.bundleURL
            .appendingPathComponent(
                "embedded.mobileprovision")
        var provisionAppID: String?
        var provisionTeam: String?
        var provisionPresent = false
        if let data = try? Data(
            contentsOf: provisionURL) {
            provisionPresent = true
            if let plist = parseProvisionPlist(data) {
                let fields = provisionFields(plist)
                provisionAppID = fields.appID
                provisionTeam = fields.team
            }
        }
        return Identity(
            bundleID: bundleID,
            applicationIdentifier:
                ents?["application-identifier"]
                    as? String,
            teamIdentifier: ents?[
                "com.apple.developer.team-identifier"]
                as? String,
            keychainGroups:
                ents?["keychain-access-groups"]
                    as? [String] ?? [],
            appGroups: ents?[
                "com.apple.security.application-groups"]
                as? [String] ?? [],
            provisionPresent: provisionPresent,
            provisionAppID: provisionAppID,
            provisionTeam: provisionTeam,
            entitlementsReadable: ents != nil)
    }

    /// 一行诊断日志。启动、点挂载、挂载被拒时各
    /// 打一行，真机日志据此一眼分清巨魔/证书签与
    /// 身份坏法。组名不是秘密，可原样记录。
    @discardableResult
    static func logSummary(
        context: String
    ) -> Identity {
        let identity = current()
        let verdict = identity.verdict
        var parts: [String] = []
        parts.append("signing diag[\(context)]")
        parts.append("bundle=\(identity.bundleID)")
        parts.append("appID=" + (identity.applicationIdentifier
            ?? (identity.entitlementsReadable
                ? "missing" : "unreadable")))
        parts.append("team="
            + (identity.teamIdentifier ?? "missing"))
        parts.append("keychainGroups="
            + (identity.keychainGroups.isEmpty
               ? "none"
               : identity.keychainGroups
                   .joined(separator: ",")))
        parts.append("appGroups="
            + (identity.appGroups.isEmpty
               ? "none"
               : identity.appGroups
                   .joined(separator: ",")))
        parts.append("provision="
            + (identity.provisionPresent
               ? "present" : "absent"))
        parts.append("provisionAppID="
            + (identity.provisionAppID ?? "none"))
        parts.append("provisionTeam="
            + (identity.provisionTeam ?? "none"))
        parts.append("verdict=\(verdict.rawValue)")
        if identity.fakeEntitlementsPreserved {
            parts.append("fakeEntitlementsPreserved=true")
        }
        AppLog.log(
            parts.joined(separator: " "),
            category: "files",
            level: verdict == .ok ? .info : .warning)
        return identity
    }

    // MARK: - Own entitlements via SecTask (dlsym)

    /// SecTaskCreateFromSelf /
    /// SecTaskCopyValueForEntitlement 在 iOS 上是
    /// 私有符号（Security 框架内存在），dlsym 动态
    /// 取，取不到返回 nil 走 unreadable 判别，绝不
    /// 崩。只读四个身份键。
    private static func ownEntitlements()
        -> [String: Any]?
    {
        // iPadOS 16.4.1 TrollStore: tapping mount
        // crashed right where this private-symbol
        // diagnostic ran (removed at launch in
        // 1.8.273, still on mount-present). Never
        // touch SecTask below iOS 17; unreadable
        // verdict is fine, picker must open.
        guard ProcessInfo.processInfo
            .isOperatingSystemAtLeast(
                OperatingSystemVersion(
                    majorVersion: 17,
                    minorVersion: 0,
                    patchVersion: 0))
        else { return nil }
        typealias CreateFn = @convention(c) (
            UnsafeRawPointer?
        ) -> UnsafeMutableRawPointer?
        typealias CopyValueFn = @convention(c) (
            UnsafeMutableRawPointer,
            UnsafeRawPointer,
            UnsafeMutablePointer<
                UnsafeMutableRawPointer?>?
        ) -> UnsafeMutableRawPointer?

        // RTLD_DEFAULT
        let handle = UnsafeMutableRawPointer(
            bitPattern: -2)
        guard let createSym = dlsym(
            handle, "SecTaskCreateFromSelf"),
              let copySym = dlsym(
                handle,
                "SecTaskCopyValueForEntitlement")
        else { return nil }
        let create = unsafeBitCast(
            createSym, to: CreateFn.self)
        let copyValue = unsafeBitCast(
            copySym, to: CopyValueFn.self)
        guard let task = create(nil) else {
            return nil
        }
        // task 是 CF 对象；诊断每进程只跑几次，
        // 故意不释放，避免私有类型释放姿势出错
        // 崩掉（泄漏一个小对象可接受）。
        var out: [String: Any] = [:]
        for key in [
            "application-identifier",
            "com.apple.developer.team-identifier",
            "keychain-access-groups",
            "com.apple.security.application-groups",
        ] {
            let keyRef = Unmanaged.passUnretained(
                key as CFString).toOpaque()
            guard let valueRef = copyValue(
                task, keyRef, nil)
            else { continue }
            let value = Unmanaged<CFTypeRef>
                .fromOpaque(valueRef)
                .takeRetainedValue()
            out[key] = value
        }
        return out
    }
}
