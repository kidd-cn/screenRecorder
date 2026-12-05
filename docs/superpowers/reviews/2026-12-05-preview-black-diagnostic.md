# 诊断报告：新插入视频预览「无画面只有声音」（2026-12-05）

范围：Phase B-1 多源预览（master @ c174644 + 诊断提交 390da20）。
纪律：先复现不先修。四条诊断探针测试已提交（`MultiSourceCompositionTests`，
诊断前缀 `testDiagnostic*`）。

## 复现测试

1. `testDiagnosticInsertedPoolSourceCompositionLayers` —— 完整走 B-2 用户路径：
   真实 `importVideoSource(from:)` 书签导入 → `insertSourceToTimeline(id:)` 插入 →
   **真实 `resolveSourceURLs()`**（不走注入）→ `buildPreviewComposition` →
   结构探针 + 合成帧采样 + 模型层状态 + AVPlayerLayer 就绪探针。
2. `testDiagnosticAVPlayerPresentationSizeVersusGenerator` —— 同一合成分别走
   离线 generator 与真实 AVPlayer 管线（同编码 / 混合编码两组）。
3. `testDiagnosticDifferentSizeSourcesInOneTrack` —— 不同分辨率来源同一合成轨。
4. `testDiagnosticRotatedPoolSourceInsertBehavior` —— 旋转来源（preferredTransform 90°）。

## 逐层实测值（全绿，均为主源 2s 暗灰40 + 池源 2s 亮灰200 双声轨夹具）

| 层 | 探针 | 实测值 |
| --- | --- | --- |
| 插入路径 | clips.last | `displayDuration=2.0, sourceID=<pool uuid>`（真实书签路径成功） |
| 来源解析 | `resolveSourceURLs()` | poolKeys 含该 uuid；主源 URL 正确 |
| 合成结构 | composition.duration | **4.0s** == outputDuration；`naturalSize=(320,180)` |
| 合成结构 | 视频轨 | 1 条；naturalSize=(320,180)；轨长 4.0s |
| 合成结构 | 视频段 ↔ placements | **段数 == 2、逐段 target 起点/时长 == placement（±1e-3）**；插入段 `tgt=[2.0,4.0]` |
| 合成结构 | 音轨 | 1 条、4.0s、**2 个非空段**（两普通段声音均已插入 = 用户听到的声音真源） |
| 合成内容 | generator 帧采样 | 主源中点 1.0s **luma=0.174**（暗灰夹具 ≈0.157 预期）；**插入段中点 3.0s luma=0.809**（亮灰 ≈0.784 预期）——**插入段画面在合成里存在且非黑、非黑场回退** |
| 模型层 | previewPreparation / 播放器 | `.ready`；合成播放器已安装；**`activePlayer === previewCompositionPlayer`**（视图消费的上游状态正确） |
| 播放管线 | AVPlayerItem | `status=readyToPlay`、`presentationSize=(320,180)` 非零、无 error——**真实实时管线可加载可渲染** |
| 视图层上游 | AVPlayerLayer（AVPlayerView 渲染核心） | **`isReadyForDisplay=true`、`videoRect=(0,0,320,180)` 非空** |

真实源分歧探针（模拟真实导入与夹具的差异）全部可渲染：
- **混合编码**（H.264 主源 + HEVC 池源）：readyToPlay + presentationSize 非零；
- **不同分辨率**（320×180 + 640×360 同轨）：合成可渲染、插段帧 luma 0.81；
- **旋转源**（preferredTransform 90°，iPhone 竖拍形态）：insertTimeRange 不抛错、
  段存在、帧非黑（朝向未归位是已记账项，不产生黑屏）。

## 定位

**Case A（合成层无辜）成立，且比 brief 预设的更强**：不仅合成结构对、采样帧有内容，
连真实 AVPlayer 实时管线（presentationSize）与 AVPlayerLayer（isReadyForDisplay）
都在 headless 探针中全部就绪。插入路径 B（轨空/解析失败黑场）与 C（辅助生成失败）
均被实测排除（辅助片段不参与普通插入段；音轨两段俱全 = 解析成功）。

**剩余嫌疑收敛在「headless 不可探」的一层：AppKit 视图层的 AVPlayerView 换人**
（`PlayerPreview.updateNSView` 对 `AVPlayerView.player` 赋新实例），以及
「用户真实文件特定形态」（探针未覆盖的 HDR/Dolby Vision/AV1 等解码域）。

## 根因假设（按可能性排序）

**H1（主嫌疑）：AVPlayerView 换 player 实例后视频层未重挂。**
音频不依赖视频层——若 `AVPlayerView.player` 赋新 AVPlayer 实例后 layer 未重建/
未重绑，症状恰好是「声音正常、画面停格/黑」。本仓库已知先例：手建 NSHostingView
宿主里 AppKit/SwiftUI 混层有行为怪癖（手势层死同源）。注意一个关键时间线事实：
导入（未插入）就已经把预览切上合成路径并完成第一次换人，插入只是第二次换人——
用户首次注意到黑屏可能正是第一次真实渲染发生在插入之后，因此「换人从不生效」
与「换人偶发生效」两种形态都未被现有观察排除。
（旁证：Task 15 时代 legacy 预览从 makeNSView 一次挂载，从未做过 player 实例
替换——这条路径在生产中**从未被走过**。）

**H2：用户真实文件特定编码在合成播放时解码失败（黑帧）而离线解码正常。**
探针已清 h264/hevc/混合/异尺寸/旋转；未覆盖 HDR 10-bit / Dolby Vision
（iPhone 默认录制形态之一）/ AV1（macOS 13 无解码器）等。此类文件
`insertTimeRange` 成功、generator 常能抽帧，但实时管线渲染黑帧。

**H3：`insertVideo` 对用户真实文件抛错 → B-1 的 per-segment 黑场回退在「正常工作」
地显示黑段（画面黑、声音插入成功）。** 若是此因，应用控制台必有
`多源预览：视频段插入失败，回退黑场` 或 `来源不可达，黑场占位` 日志——
拿用户 Console 输出即可一票裁定/排除。

## 建议的下一步（供控制者定修复方向，本次未修）

1. **拿用户 Console 日志**（存在上述两条 NSLog 即 H3 实锤；无日志则回落 H1/H2）。
2. H1 的低成本修复方向：**换 item 不换 player**——预览复用同一个 AVPlayer 实例
   （legacy 与合成各持 item，或统一 `replaceCurrentItem(with:)`），避开
   AVPlayerView 换人；或换人后强制 `playerView.needsLayout` / 短暂 `isHidden`
   翻转迫使 layer 重挂。
3. H2/H3 都指向「对用户文件构造合成后先做一次 `AVPlayerItem` ready +
   presentationSize 预检」：presentationSize == 0 时退回旧播放器并提示
   （`.failed` 状态已有 UI 承接）。
4. 若需真机定位 H1：在 `updateNSView` 换人分支加一次性 NSLog（旧/新 player 身份 +
   AVPlayerView hash），用户操作一轮即可读出「换人是否发生、何时发生」。

## 测试影响

全量 **889/889 绿**（885 基线 + 4 条诊断探针；`makeMovieWithAudio` 加 `grayLevel`
参数，既有调用零改动）。生产代码零改动（纪律：先复现不先修）。
