# VR 根治路线（rPlayer 式）本地准备

状态：本地准备，未推送。1.8.147/148 CI 在跑期间不取消、不推送顶掉；
本批闭批后（当前轮出结果后）再升版推送。先测好再发包。

## 结论

不用再塞一套 FFmpeg。PlayBox+ 已通过 MPVKit 1.1.1（LGPL）带了
libmpv + FFmpeg（libavformat/libavcodec/libavutil/libswresample 等
XCFramework，project.yml 已锚定 avformat_open_input/avcodec_send_frame
等符号）。VR 专用管线直接复用这套 FFmpeg：

- 解复用：libavformat（本地文件 + http/https + headers 选项）
- 硬解：libavcodec VideoToolbox hwaccel，get_format 选
  AV_PIX_FMT_VIDEOTOOLBOX，AVFrame.data[3] 即 CVPixelBufferRef
  （NV12 IOSurface），软解兜底（yuv420p 三平面同样进 shader，
  或 swscale 转 NV12——仅软解路径付这个成本）
- 上屏：现有 PanoramaView 已是 CVMetalTextureCache 零拷贝 +
  单趟 fragment shader（NV12 Y/UV 双纹理、GPU YUV→RGB、
  球面投影、fast_math、CPU 预计算旋转矩阵）。系统内核路径
  已经证明这条链路通；新管线只是把帧源换成自有解码器，
  shader 侧基本不动，补 180/鱼眼/双眼畸变 uniform 即可。
- 只在 VR 模式启用：新增 VRBackend（PlayerBackend +
  PanoramaFrameProviding），开 VR 时切入、关 VR 切回原内核
  （同位置），普通播放三内核不动。

## 开源候选核对（2026-12-28）

| 候选 | 许可证 | iOS 16 | 体积 | 判定 |
|---|---|---|---|---|
| 复用 MPVKit 内 FFmpeg | LGPL-3.0（已在包内、已声明） | 是（现包在用） | 零新增 | **采用** |
| KSPlayer | GPL-3.0 免费版 / LGPL 付费版 | iOS 13+ | 再加一套 FFmpeg XCFramework | 不用：GPL 传染或付费，违背免费不绑卡；且是整播放器 |
| FFmpegKit（arthenica） | LGPL-3.0 | 是 | 一套 FFmpeg | 不用：官方已退役、二进制已下架 |
| SGPlayer | MIT（本体）+ FFmpeg LGPL | iOS 13+ | 自行编 FFmpeg+OpenSSL | 不用：整播放器替换、OpenGL 模型、FFmpeg 4.4 老 |
| Fisheye (hanton) | MIT | iOS 15+ | 小 | 不用：只吃 AVPlayer URL，无外部帧入口（此前已查） |

## 接入要点 / 风险

1. 头文件：MPVKit 的 SPM 只导出 MPVKit/MPVKit-GPL 两个 product，
   Libavcodec 等是内部 binary target。第一步先在 CI 探针验证
   `import Libavcodec` 是否可达；不可达则 vendor 与包内 FFmpeg
   版本匹配的最小头文件集（LGPL，保留声明），或写 C shim
   只声明用到的结构体/函数（ABI 风险高，不优先）。
2. 符号冲突：VLCKit 也带 FFmpeg，project.yml 已用链接顺序 +
   -u 锚点让 MPVKit 静态副本胜出。新管线调用的 av_* 必须走
   同一份静态副本，新增锚点随用随加，禁止绑到 VLCKit 动态副本。
3. 音频是最大工作量：libavcodec 解音频 + libswresample 转
   float32 + AVAudioEngine/AudioUnit 输出，以音频时钟为主时钟
   同步视频帧队列（PTS 对齐、丢帧/等待）。倍速、音轨切换、
   seek flush 都要在这层实现。字幕轨先不接（外挂字幕 overlay
   不受影响），内嵌字幕 VR 模式暂缺，明确提示。
4. 帧队列：解码线程 → 有界队列（~8 帧）→ panoramaPixelBuffer()
   主线程取最新到期帧，不阻塞；CVPixelBuffer 保留到 GPU 完成
   （现有 PanoramaView 已处理）。
5. 帧率：MTKView 现 cap 30fps（发热修复）。新管线帧源便宜后
   加流畅度档位（省电 30 / 均衡 60 / 极致 60+drawable 原生），
   热降档保留；displayFPS 诊断已有。
6. 视角：补陀螺仪（CoreMotion，与拖动共用 yaw/pitch）、回正、
   180/鱼眼模式、双眼分屏+瞳距/畸变 uniform——第二批，
   先把帧管线跑通出包真机验帧率/画质。

## 分批

- 批 1（闭批后推）：VRBackend 骨架 + FFmpeg 解复用/硬解/NV12
  零拷贝 + 音频时钟同步 + 开关 VR 切内核同位置；模拟器测试
  用本地测试文件断言首帧 live、seek、暂停；真机验 4K 全景
  帧率/画质/发热。
- 批 2：陀螺仪、180/鱼眼、双眼畸变、流畅度档位。
- mpv/VLC VR 取帧路径保留为兜底（新管线失败自动切回并提示）。

## 深挖补充（2026-12-29，1.8.170 本地批）

rPlayer metallib 实证：offscreenNV12/YUV/RGB 三变体 +
yuvToBGRMatrix/colorOffset/leftShift uniform（leftShift 即
10-bit 平面移位处理）、OffscreenRenderer 两段式、
ObjectQueue+CapacityProtocol+CodecCapacityDelegate 容量
协商、renderFpsLimit/resolveRenderFps 流畅度档位、
DisplayLink 呈现、pixelBufferPool 格式协商日志。

对照 1.8.169 真机：8K60 HEVC 为 10-bit P010 limited
BT.2020，我们 shader 固定 8-bit full-range 709 r8/rg8
采样 = 绿紫马赛克花屏；呈现硬 cap 30 丢一半帧；
内存估算按 NV12 1.5B/px，P010 实为 3B/px（8K 帧
~100MB）= 首次闪退；VT 表面回收后 buffer identity
不变，present-skip 误判同帧。

1.8.170 套用：格式感知平面纹理（r8/rg8 或 r16/rg16）+
CPU 协商色彩矩阵/范围 uniform、源 >40fps 呈现 60 档
（热降 20）、drawable 三缓冲、帧序号区分回收表面、
实际平面字节数队列上限、降采样池同格式+附件传播、
软解 10-bit 平面正确打包 P010、get_format 复用 hw
device。未推送，等用户确认再编译。
