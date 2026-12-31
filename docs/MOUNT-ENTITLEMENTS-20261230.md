# 挂载根治：包没有签名身份（1.8.241）

## 症状（真机日志实锤）

UIDocumentPicker `[.folder]` asCopy=false，进文件夹点「打开」，
系统回调 `documentPickerWasCancelled`（openSeconds 3–13，多次），
不是 picked。同机 SenPlayer（巨魔 TrollStore 安装）挂载成功；
PlayBox+ 拷贝导入（asCopy=true）正常。picker 代码已是 Apple
规范形状（单选、顶层 VC、强持有 delegate、无 directoryURL），
换 fileImporter/UIKit 通道、改文档类型多轮均无效。

## 包对比实证（2026-12-30 本地解包）

| | SenPlayer 6.2.3 (`~/SenPlayer6.2.3.ipa`) | PlayBox+ 1.8.240 IPA |
|---|---|---|
| bundle id | com.wuziqi.SenPlayer | com.blmay.playboxplus |
| 主二进制签名 | 完整 App Store 签名，superblob 含 entitlements 槽 | **无 LC_CODE_SIGNATURE，零 entitlements** |
| application-identifier | `N43L2KH7JD.com.wuziqi.SenPlayer`（后缀=bundle id） | 无 |
| team-identifier | N43L2KH7JD | 无 |
| 其他 entitlements | aps、iCloud 容器+CloudKit、multicast、user-fonts、app-group、keychain 组 | 无 |
| Info.plist | LSSupportsOpeningDocumentsInPlace + UIFileSharingEnabled 均为 true；逐扩展 Viewer/Default；public.video/movie/iso-image 无 role；无 public.folder 声明；含 macOS sandbox 键字面量 | 同形状（已逐项对齐，含 sandbox 键） |
| mobileprovision / PlugIns | 均无 | 均无 |

Info.plist 形状早已对齐，唯一实质差异是**签名身份**：
CI 以 `CODE_SIGNING_ALLOWED=NO` 出包，主二进制连签名槽都没有。

## 根因链

1. TrollStore 安装时用 ldid 以假根证书重签，并**保留二进制上
   已有的 entitlements**（官方 README：
   "fakesign them with ldid and the entitlements you want
   (`ldid -S<entitlements.plist> <binary>`) and TrollStore will
   preserve the entitlements when resigning"）。
   SenPlayer 带 App Store entitlements 进去，装完身份完整。
2. PlayBox+ 包里没有任何 entitlements 可保留，装完是无
   application-identifier 的身份less 应用（此前真机日志
   signing diag: provision=false、appID=missing 与此一致）。
3. asCopy=false 的原地授权要把 security-scoped 授权发给一个
   可识别的应用身份（并登记到「文件和文件夹」隐私列表）。
   身份缺失/与 bundle id 不匹配时系统不发授权，选择器按
   **取消**关闭——与网上同类报告一致：bundle id 与签名
   application-identifier 后缀不一致时文件选择器「打开没反应/
   无法导入」（cert.fish 排障指南）；无正规签名身份安装
   （ios-deploy 直装）时文件夹 pick 不回、文件 pick 正常
   （WQFiles README）。asCopy=true 只是拷贝进沙盒，不需要
   原地授权，所以拷贝导入一直正常。
4. 没有任何「文件夹权限」entitlement 需要加（Apple 文档的
   目录授权流程不要求 iCloud 容器等 entitlement）；缺的是
   应用身份本身。

## 落地（1.8.241 / 255）

- 新增 `Packaging/PlayBoxPlus.entitlements`：固定 10 位假
  team 前缀 `PLAYBOX001`，`application-identifier =
  PLAYBOX001.com.blmay.playboxplus`（后缀严格等于 bundle id）、
  team-identifier、keychain-access-groups、app-group。
  不加 iCloud/aps 等 SenPlayer 私有能力（假容器有风险且
  与挂载无关）。
- 新增 `scripts/fake-sign-app.sh`：打包前
  `ldid -SPackaging/PlayBoxPlus.entitlements <主二进制>`，
  并校验 `ldid -e` 输出含 application-identifier，
  缺失直接让 CI 失败，杜绝再出身份less 包。ldid 缺失时
  brew 安装。
- 三处打包接线：`.github/workflows/build-ipa.yml`、
  `scripts/ci-build-unsigned.sh`（Bitrise 走它）、
  `codemagic.yaml`，均在 zip 前对 Payload 里的 .app 执行。
- picker 代码：去掉 `shouldShowFileExtensions = true`
  （SenPlayer/rPlayer 均为默认 false）；文件夹 pick 在
  openSeconds≥2 时回调 cancelled 判定为系统拒绝原地授权，
  改走 failed 提示+判别办法，不再静默无反应
  （`DocumentPickerPresenter.cancelIsRefusedGrant`，有单测）。
- 证书签名器（Feather/AltStore/lssign 等）安装时会以其
  profile 的 entitlements 替换本文件内容；只要其
  application-identifier 后缀与实际安装的 bundle id 一致，
  挂载同样成立；若签名器改了 bundle id 却保留旧后缀，
  会重现本故障。

## 验证边界

- 本机无 Swift/ldid 工具链，未编译（主任务统一编译）。
  CI 打包步会打印嵌入的 entitlements 并做硬校验；
  出包后应解包复核主二进制 entitlements 槽存在。
- 真机判据：巨魔重新安装 1.8.241 包后挂载，日志应出现
  `mount picker picked ... asCopy=false` 并挂载成功；
  若仍 cancelled 且 openSeconds≥2，界面会弹拒绝提示，
  下一嫌疑才是「文件和文件夹」隐私开关或文件夹位置。
  旧包（≤1.8.240）无论怎么装都挂不上，不要再拿旧包测。

## 证书签仍被拒（1.8.246 后，用户证书签真机）

巨魔可挂、证书签（lssign/Feather 等）点「打开」没用，
日志 `mount picker cancelled openSeconds=11`、期间多次
`app launched`。证书重签改写身份，App 内无法修复签名，
只能判别 + 兜底。坏法四种（`SigningDiagnostics` 判别，
启动/点挂载/被拒各打一行 `signing diag[...]` 日志，含
bundle id、entitlements 可读项 application-identifier/
team/keychain 组/app 组、描述文件 app-id/team、verdict）：

1. 签名工具改 bundle id（加随机后缀防封/防冲突），
   entitlements 后缀没跟上 → `verdict=suffix-mismatch`。
2. 「保留原 entitlements」把假身份 `PLAYBOX001.*`
   原样保留，与证书 team 不符 →
   `fakeEntitlementsPreserved=true`。
3. 剥离 entitlements → `verdict=missing`。
4. 通配 App ID 描述文件（`TEAM.*`）→ `verdict=wildcard`，
   可能不发原地授权，换显式 App ID。
身份形状正常（`verdict=ok`）仍被拒，才查隐私开关/位置。

落地组合（最稳）：

- entitlements 精简为只留 application-identifier +
  team-identifier：删假 app-group（代码未用）与假
  keychain 组。合并型签名工具保留假组、描述文件未
  provision，是证书签的冲突面；删掉后巨魔默认钥匙串
  组仍为 application-identifier 本身，不变。
- 被拒不再只弹失败：`DocumentPickerPresenter.Result`
  新增 `refusedGrant`，挂载页弹兜底弹窗（判别话按当场
  身份生成）：①选视频原地挂载（多选媒体 asCopy=false，
  不占空间，文件授权有时能过）；②拷贝整个文件夹
  （[.folder] asCopy=true，媒体按相对结构移进
  Downloads/<名>/，已下载文件递归可见，保证能播，
  占空间、峰值约两倍、不是挂载）。菜单亦有直达
  「拷贝文件夹导入」。拷贝查空间、报进度、跳非媒体。
- 判别办法文案更新证书签重签要求：不改 bundle id、
  不保留原 entitlements、不剥离权限、显式 App ID。

真机判据：证书签装新版，日志先看 `signing diag[launch]`
verdict；挂载被拒应弹兜底弹窗，拷贝文件夹后视频在
「已下载文件」可播。若 verdict=ok 仍 cancelled，嫌疑
转隐私开关/文件夹位置。多次 launched 本身不判故障，
对照每行 diag 身份是否一致。

补充（suffix-mismatch 实锤后）：确切解法二选一——签名
软件里把 bundle id 改成 app-id 后缀，或导入
`Packaging/PlayBoxPlus-cert.entitlements` 并选「开启
文件访问」、不要选「修复文件导入」（真机选它点挂载
闪退）。详见 `docs/CERT-SIGN-MOUNT.md`。另修拷贝文件
夹兜底呈现闪退：兜底弹窗里点拷贝此前零延迟从正在
关闭的 confirmationDialog 上呈现 picker，呈现后约
1 秒 app 重启；现拷贝先关弹窗+延迟 450ms，
`DocumentPickerPresenter` 呈现前若 top 是
UIAlertController/正在 dismiss/转场中则等待重试
（24×0.2s），超时可见失败，绝不从弹窗上呈现。
