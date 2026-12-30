# VR 卡顿 + 挂载打开 本地修复报告（2026-12-30，未推送未编译）

## VR：无紫屏、滑动卡住、进度条动、present 2fps、dropped 上千、decoded ~30

三条 compounding 根因，逐条对应日志签名：

1. **迟到帧全丢死亡螺旋**（present 恰好 2fps 的主因）：present 2fps =
   PanoramaView 的 0.5s 心跳呈现，说明 PresentKey（帧序号+视角）数秒不变，
   即新帧从未被 vend。`handleVideoFrame` 对 lag>1.2s 的帧无条件丢弃：
   解码吞吐低于实时（如 8K59.94 只解出 ~30/s）时每帧到达都已迟到 >1.2s，
   于是每帧都被丢、序号冻结、dropped 累积上千、decoded 仍 ~30/s、
   音频时钟（进度条）照常走。修复：纯函数
   `shouldDropLateFrameWithLag:queuedCount:currentPTS:clock:hasCurrent:`——
   队列里有更新的帧或当前帧还新鲜才丢；队列空且当前帧更旧/无当前帧时
   保留最新迟到帧，画面按解码速率推进而不是冻结。
2. **drawable 阻塞主线程**（滑动卡住）：GPU 跟不上时
   `MTKView.currentDrawable` 在主线程阻塞，draw 与触摸处理一起停，
   只有 0.5s 进度轮询还能动。修复：CAMetalLayer
   `allowsNextDrawableTimeout=true`，拿不到 drawable 就跳过本帧、
   下一 tick 用最新帧/视角重试；present 诊断行新增 `drawNil=` 计数，
   下次日志可区分 GPU-bound 与解码序号冻结。
3. **视角 @State 触发整页重渲染**（滑动卡帧）：vrYaw/vrPitch/vrFOV 是
   PlayerView 的 @State，拖动时每个 pan 事件重算整个 body（条栏/材质/
   弹幕/字幕 overlay + updateUIView），与 MTKView draw 抢主线程。
   修复：视角移入普通引用盒 `VRViewpoint`，协调器在 draw() 里读，
   拖动/捏合只改盒子、零 SwiftUI 失效。
   另：均衡档 8K 帧关各向异性采样（原画保留），省 GPU 采样成本。

## 挂载：软件内打开本地文件夹/视频，picker 取消回调

对照 `~/🄷🅆 rPlayer_8.1.0-2.ipa`（Info.plist + 二进制字符串 + 签名权限）：

- rPlayer：`initForOpeningContentTypes:asCopy:` + UTTypeFolder/Movie/
  Video/Data + startAccessingSecurityScopedResource + bookmark；
  **二进制里没有 allowsMultipleSelection / shouldShowFileExtensions
  选择器**（全默认单选）；Info.plist 只有一个宽泛文档类型
  （public.data/item/movie/video/image，无 CFBundleTypeRole）、
  无 UTImportedTypeDeclarations；权限只有 team-identifier +
  与 bundle id 一致的 application-identifier（无文件权限这种东西）。
- 我们此前恰好反着：文件夹 picker 多选（tick+打开，没勾选点打开即
  cancelled，与授权被拒在日志里不可区分；此前注释误称 rPlayer 设了
  多选）、五个 Viewer 文档类型、UTImported 重声明他人 UTI
  （org.matroska.mkv / com.adobe.flash.video 等，LaunchServices
  解析毒化嫌疑）。
- 修复对齐 rPlayer：picker 单选、去掉 shouldShowFileExtensions；
  视频 picker 类型改宽泛 `[.movie,.video,.audiovisualContent,.audio,.data]`
  （mkv/rmvb/flv/m2ts 靠 public.data 可选，选中后校验扩展名，
  非媒体不误挂父文件夹）；fileImporter 同样单选；Info.plist 文档类型
  收为一个宽泛条目（public.data/item/movie/video/folder/audio，
  无 role，保留 torrent/源配置条目），UTImported 只留自有 torrent 类型。
  LSSupportsOpeningDocumentsInPlace / UIFileSharingEnabled 本就为 true，未动。

诚实边界：若真机仍 cancelled 且 openSeconds 明显是导航后点打开，
剩余嫌疑是重签名 application-identifier 与 bundle id 不一致导致
系统不发原地授权——App 代码改不了，日志 `folder picker presenting
... multi=false` + signing diag 可证伪/坐实这一点。拷贝不冒充挂载的
既有规则未动。

## 本地验证（无 Swift 工具链，未编译）

- plistlib 解析 Info.plist 通过：宽泛类型齐、UTImported 只剩 torrent、
  inPlace/fileSharing=true。
- 迟到帧逻辑镜像模拟：旧策略 60s 解码 30/s 呈现 73 帧/丢 1727；
  新策略呈现 1800/丢 0。判定函数五组边界断言全过。
- 静态断言：allowsNextDrawableTimeout、VRViewpoint、单选 picker、
  无 vrYaw @State 残留；括号平衡。
- 新增/更新单测（待 CI 跑）：testLateFrameDropDoesNotDeathSpiral、
  testVRViewpointBoxReset、testDocumentTypesDeclareVideoAudio 改宽泛口径。
- 未推送、未编译、未改版本号。工作区另有他人并发改动
  App/Sources/MagnetSources.swift，未触碰。
