# rPlayer VR 实现研究报告（2026-12-28）

研究对象：用户本地系统文件 `~/🄷🅆 rPlayer_8.1.0-2.ipa`（62,251,740 字节，
rPlayer 8.1.0 (89)，bundle `com.wangyuehuan.vrtef`，最低 iOS 10.0）。
方法：包内容清单、Info.plist、随包 shader、主二进制字符串/符号分析。
只研究架构，不改代码、不编译，等用户确认。

## rPlayer 怎么做

### 解码管线
- 内核是自研 FFRPlayer（基于 KSPlayer 架构，构建路径含
  TracyPlayer/Modules/KSPlayer/FFmpegKit）：FFmpeg 8.1 解复用/解码 +
  libplacebo + MoltenVK（Vulkan→Metal）+ OpenSSL。
- 硬解：VideoToolbox 异步硬解（字符串 `VideoToolboxDecode
  (async hardware decode...)`），帧以 CVPixelBuffer 交付
  （PixelBufferProtocol、CVPixelBufferPool、mtlTextureCache
  CVMetalTextureCacheRef）——与我们 NV12 零拷贝同路线。
- 渲染：MetalPlayView / CAMetalLayer + default.metallib；
  VR 分屏/鱼眼另有 OpenGL ES shader `gl.fsh`（单纹理采样、
  双眼分屏、鱼眼畸变 k1/k2、边缘 fade）。即 VR 投影在
  fragment shader 一趟完成，不经 CPU。

### 帧队列/所有权
- 有界对象队列：ObjectQueue（initialCapacity/sorted/expanding/
  isClearItem）+ CapacityProtocol + CodecCapacityDelegate，
  容量按编解码能力协商，不是固定帧数硬堆。
- 丢帧策略成熟：`Dropping frame with pts`、packet buffer
  扩容日志、帧 in/out/dropped/duplicated 计数。

### 纹理上限与降采样
- 未见固定 4096 式硬降采样字符串；靠 Metal 纹理直采 +
  drawable 尺寸控制呈现成本。8K 帧本身不复制，成本在
  GPU 采样而非内存堆积——关键是队列里同时驻留的帧数少。

### 帧率/内存/崩溃兜底
- DisplayLinkProtocol + compatibleDisplayLink：呈现由
  CADisplayLink 驱动、与刷新率对齐。
- 容量协商 + 丢帧 + packet buffer 扩容是其内存兜底；
  未见 thermal 专用字符串（靠队列有界天然防爆）。

## 我们差在哪（对照 1.8.165 已改 + 真机日志）

真机日志：8192x4096 NV12-GPU 27-29fps 跑约 15 秒闪退。
1.8.165 已改：队列 96MB 字节上限丢最旧、背压 4 帧、
宽度 >4096 降采样 4096、内存警告清队列、RETAINED 所有权。

剩余差距：
1. 队列仍是「帧数+字节」双限的自研队列，rPlayer 是
   容量协商式（解码器按消费能力产帧）。我们解码线程
   仍可能在音频时钟前抢跑，背压靠丢帧补救。
2. 降采样 4096 是硬砍画质；rPlayer 不砍源帧、靠少驻留
   + GPU 直采。8K 降到 4096 后视口有效像素减半，
   用户会感知糊——应改为先压驻留帧数（2-3 帧）、
   drawable 上限，降采样只作热/内存兜底档位。
3. 呈现帧率：我们 MTKView cap 30 + 诊断，rPlayer
   DisplayLink 对齐刷新率；59fps 源在我们这呈现 27-29，
   一半帧被 cap 丢弃却仍付解码成本，应按呈现档位
   决定解码丢帧（跳过非参考帧呈现）。
4. 崩溃兜底：我们内存警告清队列是事后；rPlayer 容量
   协商是事前。应加解码前预估：宽高×1.5×驻留帧数
   超预算自动降档并提示，而不是崩了再说。
5. VR 投影：我们单趟 shader 已对齐；缺双眼分屏/
   鱼眼畸变（gl.fsh 有现成参数形态可参考实现思路）。

## 还需改什么（建议顺序，等确认）
1. 驻留帧数压到 2-3 + 解码背压按音频时钟产帧，
   取消默认 4096 硬降采样，改为兜底档位。
2. 呈现档位与解码丢帧联动（30 档不解满 59）。
3. 解码前内存预算预估 + 自动降档提示。
4. 双眼分屏/鱼眼模式（批 2）。

## 2026-12-30 超时无帧深挖（startAt=5s/24s，25s timeout）

日志事实：同管线此前 https 8K HEVC 首帧 2–4s 多次成功；本次两次
`VR pipeline load scheme=https` 后 25s 无帧、无 error，回退 VLC tap
960x480 约 2s ready，VLC 普通播放 1.7s ready，mpv 普通切换也曾
10s timeout。结论：不是 VT 解码/着色器，是首帧前 open/probe/seek/
read 阶段卡住，且 [PBVR] NSLog 不进导出 AppLog，阶段不可见。

逐项对照（rPlayer=FFRPlayer/KSPlayer 架构，字符串+KSOptions 默认）：

| 环节 | rPlayer/KSPlayer | 我们（改前） | 本次改动 |
|---|---|---|---|
| 打开 | 单管线，VR 只是投影切换，不重开流；openTime/findTime/readyTime 分段计时 | VR 入口新建后端、第二条 https 连接（旧内核暂停仍占第一条），无分段诊断进导出日志 | 阶段诊断 diagnosticText 进 AppLog（每5s+超时原因）；架构差距保留（见下） |
| 网络选项 | scan_all_pmts=1, auto_convert=0, fps_probe_size=3, multiple_requests=1, reconnect(_streamed)=1, rw_timeout=10s；protocol_whitelist 不设（嵌套协议）；UA 走 user_agent | 无前四项；rw_timeout 15s×3 阶梯=45s>25s 切换窗；whitelist 缺 async/cache/httpproxy；buffer_size 8MB；UA 在 headers 块+user_agent 双发 | 按 KS 默认复刻；阶梯 10/6/6s；whitelist 补全；去 buffer_size；UA 只走 user_agent |
| 解复用/probe | probesize/analyzeduration 可配，fps_probe_size=3 限制找帧率深读 | 默认 5MB/5s 内容，慢速第二连接 probe 就能吃掉 25s，rw_timeout 只管间隔不管总量 | probesize 2MiB、analyzeduration 3s；首帧总期限中断回调（无包22s/有包45s） |
| 解码 | VideoToolboxDecode 异步硬解，packet/frame 有界队列容量协商，demux 独立线程进 expanding 队列，呈现不 gate 首帧 | 单线程 demux+decode+音频调度；背压（demuxPTS>clock+2.5 / audioAhead>2 / 队列满）在首帧前也生效 | 首帧前不背压；首帧不 lag-drop |
| 首帧/seek | startPlayTime+seekFlags，accurate seek 丢帧到目标不按音频时钟实时追赶；PTS 与 start_time 关系由框架处理 | start_time 全程未归一（seek/pts/clock/demuxPTS）；seek 返回值忽略；seek 落后（如 range 被拒落到0、长 GOP 落关键帧）时帧被 lag-drop、demux 被音频背压按实时节流，首帧延迟≈startAt 秒（24s≈25s 超时窗） | start_time 归一全部 PTS；seek 目标加偏移并记录 ret；首包落点校验：远落后重试一次 seek，再不行时钟重定基到落点立即出帧 |
| 超时 | loadState/buffering 状态上报，无盲杀 | 固定 25s 盲杀，零字节也等满 | 进度感知：12s 后无字节进展10s 早失败回退；有进展延长至45s 上限 |
| 回退 | 同管线无回退概念 | 回退原内核 tap（有效，2s ready），但等满25s | 保留回退，触发提前且带阶段原因 |

仍存架构差距（未改，需真机验证后再议）：VR 入口仍是第二条连接
重开同 URL，旧内核暂停占连接；rPlayer 不重开。若新版日志仍显示
stage=open/probe 且 bytes=0，下一步应考虑 VR 入口先释放旧后端
连接（牺牲回滚画面）或把 VR 管线做成常驻单管线。
