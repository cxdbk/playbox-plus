# 挂载仍不行、导入可 — 视频抽帧与本地修复（2026-12-30，未推送）

## 抽帧（15.44s，4fps）

- 0–1.25s：已下载文件页，挂载区为空，点「挂载文件夹」。
- 1.5–2.5s：选择器直接开在 Downloads（上次位置），右上角「打开」。
- 2.75–5.25s：退到浏览 → 我的 iPhone → 叠号 → Downloads 文件夹。
- 5.5–8.5s：在 Downloads 里点「打开」（6.5s 一次、7.5–8.25s 又一次，
  按钮高亮），选择器不关也不给结果。
- 8.75–9.75s：选择器关闭回 App，挂载区仍空，**没有任何提示**。
- 10–12.25s：点「拷贝导入视频」，多选选择器开在同一 Downloads，
  勾一个 mp4 点「打开」。
- 12.5–14.5s：拷贝导入成功，文件出现在已下载文件，成功提示正常。

结论：同一文件夹、同一设备，asCopy=true 拷贝导入全链路正常；
挂载（原地授权）点了「打开」关闭且静默无提示。静默是关键：
SwiftUI `.fileImporter` 在取消时根本不调用 onCompletion（Apple
文档明说），而系统拒绝原地授权时选择器正是按取消关闭的；
加上它挂在保活 Tab / LazyVStack / confirmationDialog 同层级
（FileImport.swift 早已记录该层级会吞 fileImporter 回调），
失败既无提示也无从区分。SenPlayer 形状的底层（单选文件夹 →
security scope → minimal bookmark）本身没问题，问题在呈现
通道和声明缺口。

## 本地修复（1.8.233 / 247）

1. 挂载呈现换回 UIKit `UIDocumentPickerViewController`
   （`[.folder]`、asCopy=false、单选、无 directoryURL），
   从最上层 VC 呈现、强持有 picker+delegate，与视频里
   已证明可用的拷贝导入选择器同一形状。delegate 在
   选中/取消/下滑关闭时必回调：选中即挂载；导航后关闭
   （openSeconds≥2）判定授权被拒，日志记 openSeconds，
   提示先查设置→隐私与安全性→文件和文件夹里 PlayBox+
   是否打开，或到文件 App 长按文件夹「用 PlayBox+ 打开」，
   还不行再拷贝导入（占空间，不是挂载）。
2. Info.plist 恢复 `public.folder` Viewer/Default 文档类型：
   与 `[.folder]` 选择器类型一致，且文件 App 长按文件夹
   「用 PlayBox+ 打开」才能路由进来（此前 SenPlayer 形状
   删掉它后 FileImportCoordinator 的文件夹分支不可达）。
   video/movie/ISO 三条补 CFBundleTypeRole=Viewer
   （此前无 role，真机日志报 MISSING）。其余 SenPlayer
   形状不变：逐扩展 Viewer/Default、无 public.data/item/
   audio 宽泛条目、UTImported 只有自有 torrent/subtitle。
3. 清掉 FileImport 里指向已删「粘贴挂载」按钮的过期文案。
4. 单测与 validate_parsers.py 同步新口径，版本号 1.8.233 (247)。

## 验证与边界

- `python3 scripts/validate_parsers.py` 全过；Info.plist
  plistlib 解析通过。本机无 Swift 工具链，未编译、未推送。
- 诚实边界：若系统仍拒绝原地授权（重签名身份 / 文件和
  文件夹隐私开关关闭），App 代码无法强造授权——但这次
  失败不再静默：日志有 `mount picker closed without pick
  openSeconds=N`，界面有明确提示和两条可走的路。
  真机是否挂上，需下一包实测，不能凭模拟器/静态检查宣称。
