# 下载引擎说明

两个引擎都已链接：BitTorrent 用 libtorrent-rasterbar，ed2k 用自研
Swift 协议层；三者（磁力/.torrent/ed2k）共用本地 HTTP Range 服务
实现边下边播。选型调研见 `../RESEARCH.md`。

## BitTorrent：libtorrent-rasterbar 2.1.3

- `scripts/build-libtorrent-ios.sh` 在 macOS 上交叉编译：
  OpenSSL 3.2.1（`ios64-xcrun` / `iossimulator-arm64-xcrun` 静态库）
  + libtorrent 2.1.3（CMake，`encryption=ON`、`webtorrent=OFF`、
  `i2p=OFF`、`deprecated-functions=ON` 即 ABI 2）+ Boost 1.86 头文件，
  合并为 `Vendor/Libtorrent.xcframework`（真机 arm64 + 模拟器 arm64），
  Boost 头文件在 `Vendor/boost-headers/`。源码包均固定版本并校验
  sha256；产物用 actions/cache 缓存，脚本本身有 stamp 幂等跳过。
- `project.yml` 已链接 XCFramework、`SystemConfiguration` /
  `Security` / `CoreFoundation` 框架与 `-lc++`，并定义与库构建一致的
  `TORRENT_*` / `BOOST_*` 宏（官方警告宏不一致会导致 ABI 问题）。
- `LibtorrentBridge.mm` 是真实 ObjC++ 封装：`lt::session` 生命周期、
  magnet/.torrent 添加、pause/resume/remove、alert 线程每秒回报
  总进度与逐文件进度、元数据到达回调（磁力文件列表回填）。
  DHT、LSD、UPnP/NAT-PMP、uTP/TCP 均开启，随机监听端口。
- 尚未做：resume data 持久化（App 重启后需重新点开始下载，
  libtorrent 会校验已有文件后断点续传）、文件选择（默认全下）、
  限速设置。iOS 后台 P2P 受系统限制，前台下载为主。

## 在线播放（边下边播）

- `App/Streaming/StreamServer.swift`：只监听 127.0.0.1 的极简
  HTTP/1.1 服务，支持 Range 请求（含 AVPlayer 的头/尾探测请求）。
  请求的区间尚未下载时阻塞等待（最长约 3 分钟/块）而不是报错，
  播放表现为缓冲。
- BitTorrent：点“在线播放”后桥接层对该文件开启 sequential
  download，头 16 个 piece 与尾 8 个 piece（MP4 moov 常在尾部）
  设 top priority + deadline；HTTP 服务读/seek 时动态移动
  sequential 窗口并给播放位置后 8 MiB 设 deadline。
  区间可用性以 piece 是否 hash 校验通过为准（`have_piece`）。
- ed2k：块调度优先文件头、保留一个槽位给尾分块，播放/seek 时
  优先位置跟随播放头；区间可用性以已落盘字节区间为准。
- MKV/AVI 等 AVPlayer 不支持的容器仍需 VLCKit（见下），UI 会标注
  “需 VLCKit”，不会假装能播。

## ed2k：自研 Swift 协议层

调研结论（2026-12 核实）：

- **goed2k**（`github.com/monkeyWie/goed2k`，Go）：活跃，被 Gopeed /
  Ghost Downloader 等用作 ed2k 核心；但无稳定 tag（伪版本），且其
  许可证未能从公开页面确切核实（衍生项目 Kelpie 标 MIT 并称部分
  源自 goed2k）。gomobile 嵌入还会给 CI 增加 Go 工具链与大体积
  framework。许可证不确切，按边界不直接打包。
- **libed2k**（`github.com/qmule/libed2k`，C++）：含 Kad，但多年
  无维护、无许可证文件，不可打包。
- **aMule/eMule**：GPL 桌面应用，只作协议参照，不复制代码。
- 结论：按公开协议文档（eMule 协议规格 / aMule wiki opcode 表）
  clean-room 自研，代码在 `App/Engine/Ed2k/Ed2kEngine.swift`，
  与主工程隔离，编译问题不拖垮 libtorrent 主线。

已实现：

1. 服务器 TCP 登录（OP_LOGINREQUEST）、ID 分配、按文件哈希请求源
   （OP_GETSOURCES / OP_FOUNDSOURCES）；内置 5 个公开 ed2k 服务器
   地址仅作协议引导（类似 DHT bootstrap 节点，只查用户粘贴链接的
   文件哈希，不列内容、不取资源）；链接 `s=` 源也会使用。
2. Peer 直连：OP_HELLO/HELLOANSWER、OP_SETREQFILEID、OP_FILESTATUS
   （分块位图）、OP_HASHSETREQUEST/ANSWER、OP_STARTUPLOADREQ 与
   排队等待、OP_REQUESTPARTS（>4 GiB 用 eMule 64 位变体）、
   OP_SENDINGPART / OP_COMPRESSEDPART（zlib 解压）。
3. 9,728,000 字节分块 MD4 校验（坏块自动重下）、断点续传状态
   落盘（`Downloads/.ed2k/<hash>.json`）、最多 6 个 peer 并发、
   进度/暂停/恢复/删除与统一 `DownloadEngine` 接口对齐。
4. 边下边播（见上）。

未实现（不要假装全功能）：Kad DHT、LowID 回调（NAT 后源连不上，
只有 HighID 源可用）、源交换、AICH 校验、协议混淆、上传给其他
peer、服务器搜索。真机验证需求：找一个有 HighID 源的真实 ed2k
链接验证找源→下载→校验全链路；服务器列表随时间会失效，需要时
更新 `Ed2kDownload.defaultServers`。

## 播放：AVPlayer 与 VLCKit

- 默认 AVPlayer：支持 MP4/M4V/MOV、HLS 及常见音频；MKV/AVI 无法播放，
  UI 会提示。
- 需要 MKV 时集成 VLCKit（LGPL-2.1-or-later）：稳定线 3.7.x 走
  CocoaPods（MobileVLCKit），官方 SPM 据报自 4.0.0-a22（alpha）起
  提供；`project.yml` 里已留注释掉的 SPM 声明，启用前核对上游
  `Package.swift` 与标签，之后在 `PlayerView` 用 `VLCMediaPlayer`
  替换 `VideoPlayer`。注意 LGPL 对分发方式的要求（见 RESEARCH.md）。
  本次未集成 VLCKit，避免拖垮主线构建。
