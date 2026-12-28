# 普通播放 FF 解码兜底评估（2026-12-28，1.8.166）

结论：不接。现有三内核已覆盖 FF 解码能补的缺口，
再接一条直连 FF 普通内核是重复造 mpv，且更弱。

## 现有覆盖

- 系统内核 AVPlayer：MP4/HLS 硬解、画中画。
- VLC（libvlc）：MKV/多音轨/字幕，VideoToolbox 硬解；
  libvlc 本身内嵌 FFmpeg 系解码器。
- mpv（libmpv + FFmpeg，MPVKit）：格式最广；mpv 本体
  就是 FFmpeg 解复用+解码的成熟封装。
- 自动路由（PlayerKernel.resolved）按容器选内核；
  失败链 fallback()：系统→mpv→VLC、VLC→mpv→系统、
  mpv→VLC→系统；另有无画面看门狗（3 秒无画面重挂
  drawable 两次后自动换内核）和首帧超时换内核。

## 直连 FF 内核的缺口对照

VR 用的 PBVRFFmpegPlayer 是为全景定制的窄管线：
无字幕、无画中画、无 aspect 适配、bufferedFraction
恒 0、音频只有一条 AVAudioEngine 通道、无倍速音调
以外的音频处理。把它扩成普通内核等于重做 mpv 已
解决的字幕/音轨/同步/缓冲，且解码能力与 mpv 内嵌
FFmpeg 同源，不会多解任何格式。

## 唯一真实缺口（非解码）

三内核都打不开时目前只有错误浮层（重试/换内核）。
这属于地址失效/网络问题，FF 直连同样打不开
（VR 管线打不开时已回退原内核取帧即是证据）。
若以后要补，应补的是失败原因分类提示，不是新内核。
