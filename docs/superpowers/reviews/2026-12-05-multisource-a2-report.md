# Phase A-2 实施报告：导出多源渲染

日期：2026-12-05
状态：DONE
分支：`feat/multisource-phase-a`
基线：`446087e`（A-1 修复后 853 全绿，控制者独立复跑）
提交：

- `8582a3a` feat: 导出多源来源解析与参数穿透
- `7ab0ee8` feat: 导出逐片段多源渲染（视频/音轨/跨源转场/按来源合成帧）
- 本报告提交（阶段三：导出片段多源兼容已含于上两条，本提交补报告）

> 阶段合并说明：建议的「2 视频逐片段 / 3 跨源+合成帧 / 4 音轨多源」在一次提交内
> 完成——三者共用同一份 `compositionPlacements` 驱动与 reader 生命周期，拆开会留下
> 「视频逐片段 + 音轨旧单 reader」的临时双路径（违反「不留双路径」）。每一步均以全量
> 套件验证后才提交；阶段一单独提交（参数穿透/重校验修复，旧渲染路径零变化）。

## 一、交付对照（brief 1–5）

### 1. 来源解析 ✅
- `OfflineZoomRenderer.EditSourceResolution { mainURL, poolURLs, url(for:) }`
  （nil → 主源；池 id 缺失 → nil）。
- `ZoomEditorModel.resolveSourceURLs()`：逐个解析媒体池 security-scoped 书签，
  返回解析结果 + **一个总的 stop 闭包**（逐来源 `startAccessing` 的释放），
  由 `export()` / `exportSelectedClip()` 持有到渲染结束。
- 解析失败的来源不阻断导出：不进 `poolURLs`，渲染侧按「该来源片段跳过并记日志」
  处理（`NSLog` 注明 sourceID 与源区间）。

### 2. 渲染缝传递 ✅
- `render` 新增 `mediaSources: [EditMediaSource] = []`、`poolSourceURLs: [String: URL] = [:]`；
- `renderZoom` / `ZoomRendering` 缝按既定三件套加参：协议要求 + extension 缺省转发
  （既有假件零改动）+ `OfflineZoomRendererService` 生产覆写真转发；
- **评审隐患已修**：`render` 与 `RecordingListViewModel.renderZoom` 内部 re-validate
  均携带 `mediaSources`——带 `sourceID` 的片段不再被当悬空丢弃（新增钉测
  `testRenderZoomForwardsMediaSourcesAndPoolURLsToSeam` 直接锁该行为）。

### 3. 渲染循环改造 ✅
- 按 `compositionPlacements` 顺序逐片段推进；每个片段按 `sourceID` 打开其来源
  `AVAssetReader`，读取 `[sourceStart, sourceEnd)`；
- 输出 PTS = `outputStart + (源时间 − sourceStart) / speed`（成品时间）；
- **同源连续片段复用 reader**：源区间单调向前的同源片段共用同一 reader（timeRange
  自首片段 sourceStart 起），逐片段消费并跳过空隙帧；源区间回跳或换源才重开
  （倒放分割后的降序源区间即回跳形态）。任意时刻最多 1 个活动视频 reader；
- 定格/倒放沿用 `synthesizedFramePlan`，按输出时刻穿插；generator 改为
  **按 sourceID 缓存的字典**，合成帧取该片段来源 asset；
- 溶解对侧帧按对侧片段 `sourceID` 的 generator 取（跨源接缝支持）；黑场不变；
- 旧单 reader 顺序读 + `outputTime(forSourceTime:)` 映射 + `isSynthesizedSourceTime`
  丢弃闸的渲染路径**整体删除**，无第二份语义。

### 4. 音轨多源 ✅
- PCM 路径：逐片段按来源打开 `AVAssetReaderAudioMixOutput`（独立于视频 reader），
  样本按输出 PTS 掺入；多源时统一各来源 PCM 到首个可解码音轨的采样率/声道，
  喂同一个 AAC 写输入（单源保持既有 reader 设置逐位不变）；
- 变调离线路径：`renderPitchPreservedAudio` 加 `poolSourceURLs`（默认空，既有直接
  调用零改动），逐来源打开 `AVAudioFile` 并缓存句柄（同源连续片段复用）；
  来源无音轨/不可读 → 该片段按显示时长补静音（音轨不塌缩）；
- 静音窗（定格/倒放）、原声增益、淡入淡出、黑场增益语义不变；
- `sourceVolume` 全局口径不变。

### 5. 导出片段多源兼容 ✅
- `renderClip` 加 `poolSourceURLs`（默认空），`exportSelectedClip()` 传入解析结果；
- 子文档已带 `mediaSources`（`subDocument` 既有携带），经缝透传后重校验不丢池来源；
- 源解析失败 → **不启动并记日志**（exportSelectedClip 前置检查）。

## 二、测试

命令：

```
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test \
  -project Hummingbird.xcodeproj -scheme Hummingbird -configuration Debug \
  -derivedDataPath .build -destination 'platform=macOS'
```

结果：**Executed 861 tests, with 0 failures**（853 基线 + 8 新增；clean build 后复跑）。
既有 46 条 `OfflineZoomRendererTests`（含全部像素/时长/转场/合成帧钉测）期望值零改动、
全绿——证明逐片段重构对主源行为等价。

| brief 测试组 | 钉测 | 结果 |
| --- | --- | --- |
| 1 双源拼接端到端 | `testRenderConcatenatesTwoSourcesEndToEnd`：主源暗/池源亮各 1s → 2s；0.5s 暗、1.5s 亮 | ✅ |
| 2 跨源接缝黑场 | `testRenderCrossSourceBlackTransitionDarkensMidpoint`：中点近黑、窗口外正常 | ✅ |
| 2 跨源接缝溶解 | `testRenderCrossSourceCrossfadeMixesOtherSourceFrames`：前半混入池源亮帧（>0.3），后半 base 切到池源 | ✅ |
| 3 池来源定格/倒放 | `testRenderSynthesizedClipsOnPoolSourceUsePoolGenerator`：全池源文档定格/倒放像素为亮背景（证明 generator 按来源取 asset） | ✅ |
| 4 同源连续片段复用 reader | 无正确性断言（brief 允许）：策略见「实现要点」；既有同源相邻片段文档（黑场/溶解/分割）全绿 | ✅ |
| 5 来源解析失败 | `testRenderSkipsClipsWithUnresolvablePoolSource`：缺失来源片段跳过；时长 = 剩余之和；后段像素证明时间线前移 | ✅ |
| 6 主源回归 | 既有 46 条渲染器钉测 + 全量 853 零回归 | ✅ |
| 7 缝透传 | `testRenderZoomForwardsMediaSourcesAndPoolURLsToSeam`（含 re-validate 携带媒体池）、`testRenderClipForwardsPoolSourceURLsAndDocumentMediaSources` | ✅ |
| 音轨两路径（补充） | `testRenderMultiSourceAudioPCMAndPitchPaths`：PCM 两半有声；变调 2× 两半有声（逐来源 AVAudioFile） | ✅ |

### 变异验证

临时把 `imageGenerator(for:)` 的 `contextCache[sourceID]` 改为 `contextCache[nil]`
（generator 恒用主源）：

- `testRenderSynthesizedClipsOnPoolSourceUsePoolGenerator` → **红**（池源定格/倒放像素变暗背景）；
- `testRenderCrossSourceCrossfadeMixesOtherSourceFrames` → **红**
  （0.9s 像素 0.1647 ≤ 阈值 0.3——对侧帧误取主源暗帧）。

恢复后两条全绿（已复跑整类 46 条）。

## 三、实现要点 / 口径

- **输出画布**：首个有效片段的来源可视尺寸（设计开放问题 1 定稿）；各来源独立计算
  `orientedTransform` / `canvasScale`（旋转归位、尺寸归一逐来源正确）。
- **缩放段（zoom）只作用于主源片段**：zoom 段历史上锚在**主源时间轴**；池来源片段
  有各自的源时间轴，混用两套坐标会产生错误缩放。A-2 保持「主源时间轴」口径，
  池来源片段不套主源 zoom 段。此为 A-2 范围裁定，Phase B 如需要再设计跨源缩放语义。
- **跳过片段的输出时间线前移**：有效片段重算 `outputStart`；接缝转场按原 seam 映射到
  有效下标，仅当两侧片段都存活且仍相邻时保留。
- **音画同步**：视频与音轨使用同一 `placement.outputStart/sourceStart/speed` 公式；
  PCM 路径在多源时强制统一采样率/声道；变调路径固定 48k 渲染格式。
- **进度**：按成品时间推进（视频帧与合成帧同口径），0…0.95 → finish 时 1.0。

## 四、构建 / 警告

- `xcodebuild clean build` → **BUILD SUCCEEDED**。
- 零新增警告：clean build 仅剩既有警告（OfflineZoomRenderer 272/309 的
  `try player.play()` / `scheduleSegment` 两处旧警告；ZoomEditorWindow / PreferencesView /
  RecordingListTable 的既有并发/弃用警告）；测试新增假件不再引入 NSLock-in-async 警告。

## 五、待真机验证

1. **多源导出音画同步**：真实不同来源（不同采样率/帧率/声道）长片段拼接的听感与
   口型/动作同步（多源 PCM 归一与变调路径均只在测试夹具上验证）。
2. **接缝处观感**：跨源黑场/溶解的实际画面过渡、池源与主源分辨率/色彩差异
   （画布取首片段，后续来源等比归一）。
3. **长拼接内存/句柄**：视频 reader 全程最多 1 个活动 + 1 个预取音轨 reader；
   长片（数十分钟、多来源）内存与句柄占用需真机采样确认。
4. **沙盒/书签**：用户真实导入的池来源 security-scoped 书签在导出期间的可访问性
   （`resolveSourceURLs` 的 start/stop 生命周期）。
5. 纯视频池来源 + 变调路径下补静音的实际时长（测试仅覆盖含音轨夹具）。

## 六、顾虑 / 范围

- 来源解析失败导致片段被跳过时，**关键帧未随输出时间线平移**（转场已重映射）；
  该形态属异常恢复路径，A-2 不做关键帧重锚。
- PCM 路径音轨在视频流之后逐片段写入（变调路径本就如此）；离线 realtime+isReady
  配速下测试通过，长片跨轨配速仍归真机验收。
- PCM 音频包跨片段边界时按包起始 PTS 归属（与既有单 reader 行为一致）；
  包中部越界样本可能被整包纳入（≤ 一个解码包 ≈ 0.19s 的边缘量级）。
- 本段未改 UI/预览（设计既定）；模型侧导入/插入入口仍归 Phase B。
