# 调研：iOS 磁力 / ed2k 客户端的开源组件现状

> 调研日期：2026-12-15。仅使用公开网络资料。区分「已核实」与「查不到」；
> 第三方站点说法会标注，不当作官方结论。版本号为调研时点状态，接入前请复核。

## 结论先行

| 需求 | 选型 | 许可证 | 状态 |
|---|---|---|---|
| BitTorrent 引擎 | libtorrent-rasterbar 2.1.x，自行交叉编译 XCFramework + ObjC++ 桥接 | BSD-3-Clause | 活跃（2.1.3，2026-11-23）；无官方 iOS 包 |
| BT 参考实现 | XITRIX/iTorrent + XITRIX/LibTorrent-Swift | iTorrent 为 MIT；封装库许可证**查不到** | 活跃，iOS 16+，只能侧载/欧盟第三方商店 |
| ed2k 引擎 | 无可直接链接的 iOS 库；Swift 自研协议层，或核实许可证后 gomobile 嵌入 goed2k | 见下 | aMule 活跃但 GPL 且为桌面单体应用 |
| 播放 | 默认 AVPlayer；MKV/AVI 需 VLCKit | VLCKit 为 LGPL-2.1-or-later | VLCKit 稳定线 3.7.x，官方 SPM 在 4.0 alpha |
| 工程生成 | XcodeGen（project.yml） | MIT | 活跃（Homebrew stable 2.49.1） |
| 分发 | 未签名 IPA + AltStore Classic / SideStore 自签 | — | 免费 Apple ID：7 天过期、每设备 3 个 App |

---

## 1. BitTorrent 引擎

### libtorrent-rasterbar（首选）

- 仓库：https://github.com/arvidn/libtorrent ，**BSD-3-Clause**
  （GitHub 显示 License 为 NOASSERTION 是 LICENSE 格式未被自动识别，
  以仓库原文为准；发行版元数据一致标注 BSD-3-Clause：
  https://archlinux.org/packages/extra/x86_64/libtorrent-rasterbar/ ）。
- 维护：活跃，稳定版 **2.1.3（2026-11-23）**。
- iOS：**查不到官方 XCFramework / Swift Package / CocoaPod**。
  官方构建文档（https://www.libtorrent.org/building.html ）只给
  Linux/macOS/Windows 与通用交叉编译说明；代码层考虑过 iOS
  （`crypto=built-in` 时 macOS/iOS 用 CommonCrypto SHA-1）。
- 依赖：Boost（Asio 等）；OpenSSL 实际必需（HTTPS tracker、加密连接），
  需静态交叉编译（`ios64-xcrun` + `iossimulator-xcrun`）。
  构建系统用 CMake（C++17）接 iOS toolchain 最顺。
- 公开实证做法：静态 OpenSSL + CMake 编 libtorrent
  （`-Dencryption=ON`），合并静态库后 `xcodebuild -create-xcframework`，
  另需链接 `SystemConfiguration.framework`。
  例：https://pub.dev/packages/libtorrent_flutter/versions/1.8.2/changelog
- 坑：官方警告构建 libtorrent 与链接方必须使用相同的
  `TORRENT_*` / `BOOST_*` 宏定义，否则 ABI 不一致。

### iTorrent / LibTorrent-Swift（参考实现）

- https://github.com/XITRIX/iTorrent ：**MIT**，iOS 16+，活跃发版，
  证明 libtorrent 路线在真机可行；结构为 C++ → ObjC++（.mm 持有
  `lt::session`）→ Swift 三层桥接，本工程的 `LibtorrentBridge`
  即按此形态设计。
- 现成封装仓库是 `XITRIX/LibTorrent-Swift`（任务中猜测的
  `XITRIX/LibTorrent` **查不到**）。其**许可证查不到**，
  直接依赖前必须到仓库确认 LICENSE 与最近提交。
- 分发限制：iTorrent 官方说明欧盟可用 AltStore PAL，其余地区只能
  AltStore/SideStore 侧载，无 App Store 渠道——这对所有 iOS BT
  客户端基本成立。

### 其他引擎（备选/不推荐）

- **anacrolix/torrent**（Go，https://github.com/anacrolix/torrent ）：
  **MPL-2.0**，活跃（v1.66.0，2026-12-10）；`gomobile bind` 出
  XCFramework 有现成案例（TorrServer、Gopeed）。代价：Go runtime 体积、
  gomobile 桥接类型受限、MPL 文件级 copyleft 边界需确认。
- **librqbit**（Rust，https://github.com/ikatson/rqbit ）：
  **Apache-2.0**，活跃（9.1.0）；**查不到官方 iOS 支持**，
  需自建 C FFI/UniFFI，且有第三方为 iOS 打补丁的记录，开箱程度不如
  libtorrent。
- **Transmission 核心**：活跃但 **GPL-2.0/3.0**，无现代 iOS 封装，不推荐。

## 2. ed2k / eDonkey2000

**核心结论：没有成熟、可直接嵌入 SwiftUI iOS 工程的 ed2k 库。**

### aMule（协议参照，不是可移植的库）

- 仓库已迁至 https://github.com/amule-org/amule ，文档站
  https://amule-org.github.io/docs ；**GPL-2.0**（发行版标注
  GPL-2.0-or-later）。
- 维护：**活跃**，3.0.0 于 2026-06-08 发布，发行版已打包 3.2.0；
  平台为 Windows/macOS/Linux/BSD，**无 iOS/Android**。
- 结构：单体 C++ 应用，引擎与 GUI 同仓，GUI 用 wxWidgets ≥3.2，
  daemon 版同样依赖 wxBase；另需 Crypto++、Boost。
  没有稳定的 lib 边界，抽取移植 iOS 成本接近重写，且 GPL 与
  App Store 分发存在冲突风险。**正确用法是当协议参照与互通测试
  oracle**（本机跑 amuled 对测自研客户端）。

### libed2k 与其他实现

- **libed2k**（https://github.com/qmule/libed2k ）：C++ 协议库，
  支持 Kad2，但**基本停更**（主要提交在 2015–2016），
  **许可证查不到**（仓库无 LICENSE），按默认版权不可直接并入。
- **goed2k**（`github.com/monkeyWie/goed2k`，Go）：当前最值得关注，
  被 Gopeed 采用，活跃但无稳定 tag；**许可证查不到明确标注**，
  嵌入前必须查仓库 LICENSE 原文。Go 可经 gomobile 打 XCFramework，
  Gopeed 已在 iOS 跑通此路线。
- Rust 实现（emulebb-rust、eMule-Rust、FluxDown）较新，
  许可证为 GPL/AGPL，成熟度未核实，只适合参考。
- jed2k（Java）/ ged2k（Go 移植）：许可证查不到或 GPL，
  Java 版对 iOS 不可用。

### 协议文档资源

- 链接格式与哈希：文件按 **9,728,000 字节**分块，每块 MD4；
  多块时文件哈希 = MD4(各块 MD4 拼接)；单块直接用该块 MD4；
  旧工具存在多算一个 0 字节尾块的历史差异。AICH 为 eMule 扩展
  （180 KiB 子块 SHA-1 Merkle 树）。
  来源：https://en.wikipedia.org/wiki/Ed2k_URI_scheme 、
  https://amule-org.github.io/docs/p2p-networks/ed2k/links
- 服务器/Kad 协议无官方 RFC，以逆向文档 + 参照实现为主：
  aMule 文档站（架构、server.met、nodes.dat、Kad 路由）：
  https://amule-org.github.io/docs/p2p-networks ；
  2005 年《The eMule Protocol Specification》：
  https://archive.org/stream/emule/emule_djvu.txt ；
  opcode/tag 的最终事实来源是 aMule/eMule 源码。
- 关键端口：服务器 TCP 4661、客户端 TCP 4662（入站可达才有
  High ID）、UDP 4665/4672（搜索与 Kad）。

### 移动端现状与 iOS 约束

- iOS 已有可运行先例 **Gopeed**（GPL-3.0，Go 核心 + Flutter，
  ed2k 来自 goed2k）：iOS 仅提供需自签的 IPA，官方称因 Apple
  审核不允许 BT 类应用而未上架（https://gopeed.com/docs/install ）。
  App Store 内**查不到**在架的 ed2k 客户端。
- iOS 上 Low ID 几乎必然（NAT/CGNAT 入站不可达），源池显著缩小；
  后台长连接受系统限制。分发现实路径是自签/侧载。

**本工程路线**：链接解析 + MD4 校验先行（已实现）；下载协议层
clean-room 自研（服务器找源 → TCP 下载 → Kad 后置），
或在核实 goed2k 许可证后 gomobile 嵌入。接入点见
`App/Engine/Ed2kEngineAdapter.swift` 与 `docs/ENGINE_INTEGRATION.md`。

## 3. 播放：AVPlayer 与 VLCKit

- AVPlayer 适合 MP4/MOV/M4V + HLS（Apple 官方定位：
  https://developer.apple.com/documentation/avfoundation/avplayer/ 、
  https://developer.apple.com/av-foundation/ ）。
  Apple 文档中**查不到** iOS AVPlayer 支持 MKV/Matroska 的承诺，
  第三方实测一致称无 Matroska demuxer；AVI 在 iOS 上同样无官方
  承诺。工程上 MKV/AVI 按不支持处理，UI 明确提示。
- **VLCKit**（https://github.com/videolan/vlckit ）：libVLC 的
  ObjC 绑定，定位正是播放 AVFoundation 不支持的媒体；
  **LGPL-2.1-or-later**（可用于闭源 App，但须保留许可证声明、
  公开对 VLCKit 本身的修改、尽量以独立动态 framework 嵌入以满足
  重链接要求；contrib 组件各自有许可证，分发前逐项核对）。
- 集成：稳定线 3.7.x 走 CocoaPods（`MobileVLCKit`）或 Carthage；
  官方 SPM 据社区封装仓库说法自 4.0.0-a22 起提供（alpha），
  **本次未直接核实到 VideoLAN 官方 SPM 文档**，采用前在上游仓库
  核对 `Package.swift` 与标签。本工程 `project.yml` 中注释掉的
  SPM 声明即按此写，使用时请锁定并实测版本。

## 4. 构建与签名

- **XcodeGen**：MIT，活跃（https://github.com/yonaskolb/XcodeGen ，
  Homebrew stable 2.49.1）。用 `project.yml` 生成 `.xcodeproj`，
  适合版本控制与 CI。
- **未签名 IPA**：社区成熟流水线（非 Apple 官方分发方式）：
  macOS runner 上 `xcodebuild build -destination 'generic/platform=iOS'`
  加 `CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
  CODE_SIGN_IDENTITY=""`（常加 `CODE_SIGN_STYLE=Manual`），
  把 `.app` 放进 `Payload/` 压缩成 `.ipa` 上传 artifact。
  注意 `macos-14` runner 已于 2026-11-02 退役，本工程 workflow
  使用 `macos-15`。
  来源：https://github.com/actions/runner-images/blob/HEAD/README.md
- **自签限制**（Apple 官方，免费 Personal Team）：
  最多 10 个 App ID（7 天过期）、3 台设备、每设备最多 3 个 App、
  描述文件 7 天过期。AltStore/SideStore 本身占 1 个 App 名额。
  https://developer.apple.com/support/compare-memberships/
- AltStore Classic 需电脑端 AltServer 同 Wi-Fi 刷新；
  SideStore 初次需电脑，之后靠 LocalDevVPN 在手机端刷新
  （官方文档：https://github.com/sidestore/sidestore-docs ）。
  AltStore 官方 FAQ 本次未直接抓取到原文，步骤细节以二手整理 +
  Apple 官方限制交叉核实，发布前建议打开官方文档复核。

## 查不到 / 未核实项汇总

- libtorrent 官方 iOS 包：查不到，判断为不存在官方分发。
- `XITRIX/LibTorrent-Swift` 许可证与最近提交：未核实。
- libed2k、goed2k、ged2k 的确切许可证文本：需直接查仓库 LICENSE。
- VLCKit 官方 SPM 文档原文：未直接核实（社区说法为 4.0.0-a22 起）。
- AltStore 官方 FAQ 原文：未直接抓取。
- Apple 对 P2P 应用的现行审核政策原文：仅有 Gopeed 等一方说法。
- FluxDown 等新 Rust ed2k 项目的协议完整度：仅搜索摘要，未审源码。
