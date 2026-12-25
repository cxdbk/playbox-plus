# PlayBox+ 解析版 — iOS 磁力 / ed2k / torrent 解析与云下载

PlayBox+ v1.3（云下载优先 + 本地下载提速 + VPN 兼容模式）：一个 SwiftUI iOS 工程，解析用户自己粘贴的
`magnet:` / `ed2k://` / http 链接与本地 `.torrent` 文件，优先提交到
**光鸭 / 115 云端离线下载**（服务器缓存命中时秒完成，解决本地磁链
没速度的问题），本地 P2P 下载与边下边播作兜底。深色界面，底部
四标签：**首页 / 解析 / 任务 / 我的**。云下载细节见 `docs/CLOUD.md`。

- 应用名：PlayBox+，Bundle ID：`com.blmay.playboxplus`（与原版共存）
- **最低系统：iOS 16.0**（按 iPhone 13 Pro Max / iOS 16.4.1 适配）
- v1.3 范围说明：本版只做解析、下载、边下边播与任务/本地文件管理；
  **原 PlayBox 的视频源未在本版复刻**，后续版本再逐步补。首页没有
  假的视频源占位。
- 本应用不内置、不推荐任何资源站、磁力站或片源，只处理你自己提供
  的链接和文件。请只下载你有权获取的内容。

**重要说明（先读）**

- 本仓库交付的是**可构建的工程源码**，不是现成的可安装 IPA。
  IPA 必须在 macOS + Xcode（或 GitHub Actions macOS runner）上编译，
  并用你的 Apple ID / 证书签名后才能装到 iPhone；Linux 上无法完成。
- **下载引擎已链接**：BitTorrent 走 libtorrent-rasterbar 2.1.3
  （`scripts/build-libtorrent-ios.sh` 在 CI 里交叉编译为 XCFramework，
  含 OpenSSL，支持 HTTPS tracker，部署目标 iOS 16.0）；ed2k 走自研
  Swift 协议层（服务器找源 + peer 直连下载，暂无 Kad/LowID 回调）。
  磁力/torrent/ed2k 均支持边下边播（本地 HTTP Range 服务 +
  优先下载头尾/播放位置）。细节见 `docs/ENGINE_INTEGRATION.md`。

## 功能现状

| 功能 | 状态 |
|---|---|
| 首页：快速解析入口、最近任务、本地视频入口 | ✅ |
| 解析：粘贴 magnet/ed2k 自动识别、剪贴板粘贴、清空、错误提示 | ✅ |
| 解析预览：名称、大小、哈希、文件列表、tracker 数 | ✅ |
| 导入 .torrent 文件并预览、勾选文件（未选不下载，含磁力元数据到达后在任务详情勾选） | ✅ |
| 解析页三动作：光鸭云下载 / 115 云下载（主按钮）/ 本地下载（兜底）；未登录先跳登录、回来继续提交 | ✅ v1.1 |
| 光鸭：短信登录 + Token 粘贴兜底，离线提交/轮询/云端文件/签名直链播放与下载 | ✅ v1.1（真实账号未实测） |
| 115：扫码登录 + Cookie 粘贴（UID/CID/SEID/KID 自动提取），离线提交/轮询/文件列表/pickcode 直链（UA 一致） | ✅ v1.1（真实账号未实测） |
| .torrent 转 magnet 提交云端；http 链接云下载 | ✅ v1.1 |
| 任务页云/本地分区 + 来源徽标；云任务关联持久化、重启续轮询；本地零速时详情页「改用云下载」 | ✅ v1.1 |
| 我的：光鸭/115 登录状态与出入口、云下载说明 | ✅ v1.1 |
| 凭据只存 Keychain，不打日志、不回显 | ✅ v1.1 |
| 磁力链接解析（v1 hex/base32、v2 btmh、dn/tr/xl/kt） | ✅ 已实现 + 单元测试 |
| ed2k 链接解析（file/server、p= 分块哈希、h= AICH、s= 源） | ✅ 已实现 + 单元测试 |
| .torrent bencode 解析（文件列表、tracker、infohash） | ✅ 已实现 + 单元测试 |
| MD4 / ed2k 分块哈希校验 | ✅ 已实现（RFC 1320 向量） |
| 任务：列表、进度、速度/状态、暂停/继续、删除、详情 | ✅ |
| 我的：云账号、存储占用、引擎状态、清理入口、关于（v1.3 范围） | ✅ |
| 本地 0 peer 诊断：任务详情「连接诊断」（DHT 节点、监听端口、逐个 Tracker 结果、最近 peer 错误）+「重新找源」按钮 | ✅ v1.2 |
| 本地找源增强：向全部 Tracker/Tier 汇报、更多 HTTPS Tracker 与 DHT 引导节点、magnet 网页种子（ws=）走 HTTPS 拿数据、重启自动恢复下载中任务、同哈希去重 | ✅ v1.2 |
| 本地下载提速：连接预算/每任务上限/请求队列/上行限速/peer 快速轮换/DHT 路由表持久化 | ✅ v1.3（真机速度待验证） |
| 网络模式（自动/直连优先/VPN 兼容）：NWPathMonitor 监测 Wi-Fi/蜂窝与网络变化 + getifaddrs 检测 utun/ipsec/ppp 接口，变化时自动切换引擎档位并重新找源；上传限速可选自动/512 KB/s/1 MB/s/不限；0 peer 每 60 秒自动重新找源（10 次后放宽到 5 分钟），优先 HTTPS/HTTP Tracker + TCP peer + 网页种子，关 uTP/LSD/UPnP，放宽超时加密重试，诊断显示当前找源路径 | ✅ v1.3（真机待验证） |
| magnet:/ed2k:// URL scheme 与 .torrent 文档类型（外部打开进解析页预览） | ✅ |
| 本地媒体播放（AVPlayer：MP4/MOV/HLS 等） | ✅ |
| 在线播放（边下边播）：磁力/torrent/ed2k | ✅ 本地 HTTP Range 服务喂 AVPlayer |
| BitTorrent 实际下载 | ✅ libtorrent 2.1.3 XCFramework（CI 构建） |
| ed2k 实际下载 | ✅ 自研协议层：服务器找源 + peer 下载 + MD4 校验 + 断点续传（无 Kad/LowID/AICH） |
| MKV/AVI 播放 | ⚠️ 需集成 VLCKit（project.yml 已留声明） |
| 原 PlayBox 视频源 | ❌ v1 未复刻，后续逐步补 |

## 本地下载 0 peer 排查清单

磁链本地下载靠连接做种的人（peer）。热门测试链（如 Big Buck Bunny）
在 5G 和 Wi-Fi 下都 0 peer 时，按下面顺序排查，并看任务详情页的
「连接诊断」区（截图反馈请带上这一区）：

1. **权限**：iPhone 设置 → PlayBox+，确认「无线数据」允许使用，
   「本地网络」已打开。拒绝本地网络会导致找不到 peer。
2. **VPN / 代理**：不用先关 VPN。确认「我的 → 本地下载」里
   网络模式为自动或 VPN 兼容（诊断区会显示检测到的接口和当前
   找源路径），再点「重新找源」。兼容模式改走 HTTPS/HTTP
   Tracker + TCP 连接，绕开被隧道挡住的 UDP/DHT/uTP。
3. **网络对比**：Wi-Fi 与 5G 各试一次、App 保持前台等 2–3 分钟。
   运营商 NAT 下别人连不进来，只能靠主动连出去，找源偏慢。
4. **看诊断结果**：
   - Tracker 全部「尚未收到回复/连接超时」、DHT 节点为 0：网络挡住
     了找源（UDP/DNS）。HTTPS Tracker 成功而 UDP 全失败说明 UDP
     被挡，此时 VPN 兼容模式应已自动开启；若 HTTPS 也全失败，
     多半是隧道出口本身不通 BT，换节点或改云下载。
   - Tracker 成功但拿到 0 个 peer、DHT 也找不到：这个资源确实
     没人做种，本地下不动，改用光鸭/115 云下载（服务器缓存）。
   - 监听端口「尚未监听成功」或端口映射失败：路由器/运营商不让
     外部连入，点「重新找源」多试几次，或换 Wi-Fi。
5. **重新找源**：任务详情点「重新找源」会立即重新向全部 Tracker
   和 DHT 询问，不用删任务重加；0 peer 时引擎也会每 60 秒自动
   重新找源（10 次后放宽到 5 分钟，避免刷 Tracker）。0 peer 且
   检测到 VPN 时，详情页有一键「切换 VPN 兼容模式并重新找源」。
   部分 VPN 服务商直接禁 P2P/UDP：兼容模式只能走 TCP + HTTPS
   Tracker + 网页种子绕行，仍 0 peer 时请给本 App 分流直连、
   换节点，或改云下载——App 无法绕过服务商的 P2P 封锁。
6. **速度慢**：详情页看下载/上传速度、连接中 peer 数与预计
   剩余时间。上传占满上行会拖慢下载，「我的 → 本地下载」上传
   限速默认自动（直连 1 MB/s、VPN 256 KB/s）；改完点「立即
   重新找源」生效。下载默认 rarest-first，只有边下边播窗口
   才顺序下载。
7. **云下载兜底**：本地实在连不上时，光鸭/115 云下载在服务器端
   下载，不受手机网络找源限制，缓存命中时秒完成。

## 工程结构

```
App/
  PlayBoxPlusApp.swift       入口，处理 magnet:/ed2k:// 与 .torrent 打开
  Info.plist                 URL scheme、.torrent 文档类型、文件共享、后台模式、深色
  Parsing/                   磁力 / ed2k / bencode / .torrent / MD4
  Models/                    DownloadTask 等数据模型（含勾选文件）
  Engine/                    下载引擎抽象层 + libtorrent 桥接 + ed2k 协议层
  Streaming/                 本地 HTTP Range 服务（边下边播）
  Cloud/                     光鸭 / 115 客户端、Keychain、云模型
  Store/                     任务持久化、引擎调度、云任务轮询
  Views/                     首页 / 解析 / 任务 / 我的、详情、云登录、本地文件、主题
Tests/PlayBoxPlusTests/      解析器与 MD4 的 XCTest
scripts/
  validate_parsers.py        无 Swift 工具链时复刻校验解析逻辑
  build-libtorrent-ios.sh    libtorrent XCFramework 构建脚本（iOS 16.0）
docs/ENGINE_INTEGRATION.md   引擎接入指南
docs/CLOUD.md                光鸭 / 115 云下载说明（登录、限制、安全）
.github/workflows/build-ipa.yml  CI：测试 + 构建未签名 IPA
project.yml                  XcodeGen 工程定义（iOS 16.0）
RESEARCH.md                  开源库调研（许可证、维护状态、iOS 可行性）
```

工程用 **XcodeGen**（`project.yml`）生成 `.xcodeproj`，而不是手写工程文件：
文本格式可审查、CI 与本地生成结果一致。

## 本地 Mac 构建

前置：macOS、Xcode 15+、[XcodeGen](https://github.com/yonaskolb/XcodeGen)
（`brew install xcodegen`），以及 cmake（构建 libtorrent 用）。

```bash
bash scripts/build-libtorrent-ios.sh   # 先构建 Vendor/Libtorrent.xcframework
xcodegen generate
open PlayBoxPlus.xcodeproj
```

在 Xcode 里选择你的开发团队（Signing & Capabilities）即可真机运行，
Bundle ID 已是 `com.blmay.playboxplus`。免费 Apple ID 也可以，签名
有效期 7 天。

跑单元测试：

```bash
xcodebuild test -project PlayBoxPlus.xcodeproj -scheme PlayBoxPlus \
  -destination 'platform=iOS Simulator,OS=latest,name=iPhone 16' CODE_SIGNING_ALLOWED=NO
```

## CI 构建未签名 IPA

把仓库推到 GitHub 后，`.github/workflows/build-ipa.yml` 会在
macos-15 runner 上：构建 libtorrent（带缓存）→ 生成工程 → 跑单元测试
→ 以 `CODE_SIGNING_ALLOWED=NO` 构建 Release → 把 `.app` 打包成
`PlayBoxPlus-unsigned.ipa` 并上传为 artifact
（`PlayBoxPlus-unsigned-ipa`）。

**未签名 IPA 不能直接安装**，必须先签名，任选其一：

1. **AltStore / SideStore（免费 Apple ID）**：在电脑上装 AltServer，
   手机装 AltStore，用你的 Apple ID 把未签名 IPA 签名安装。
   限制（Apple 官方口径）：免费账号签名 7 天过期需续签，每台设备
   最多 3 个 App（AltStore/SideStore 本身占 1 个），7 天内最多
   10 个 App ID。过期后刷新即可，不要删除 App 以免丢数据。
2. **自有开发者证书**：用付费 Apple Developer 账号的证书对 IPA
   重签名（`codesign` + 描述文件），或直接在 Xcode 里 Archive 分发。

## 已知限制

- 原 PlayBox 的视频源未在本版复刻；本版只有解析/云下载/本地下载/播放能力。
- 光鸭/115 均为私有接口，可能随时变化；真实账号流程未真机实测。
  115 添加离线任务可能触发验证码（需到官方端验证后重试）；
  115 明文直链接口可用性不确定，失败请到 115 官方 App 播放/下载。
  云下载消耗云盘离线配额，使用第三方客户端有账号风控风险。
- iOS 后台保活严格，P2P 下载切后台会被系统挂起；这是平台限制。
- 磁力链接的文件列表要等元数据交换完成才显示，冷门资源可能较慢；
  没人做种的链接会一直连不上 peer。
- ed2k 暂无 Kad/LowID 回调，找源能力弱于桌面客户端。
- AVPlayer 不支持 MKV/AVI 容器；需要时集成 VLCKit（LGPL，
  分发时注意其许可证义务）。
- Info.plist 里 `NSAllowsArbitraryLoads` 为开（tracker 多为 HTTP），
  适合侧载；若考虑上架需收紧并准备审核说明。
- 部署目标 iOS 16.0。

## 许可证

本工程自有代码可自由使用。第三方组件许可证见 `RESEARCH.md`：
libtorrent-rasterbar 为 BSD-3-Clause，VLCKit 为 LGPL，
XcodeGen 为 MIT。接入引擎时请遵守各自许可证。
