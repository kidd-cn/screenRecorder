# Phase B-1 实施报告：合成播放器 + 辅助片段生成（多源预览）

日期：2026-12-05
分支：`feat/multisource-phase-b`
基线：865 测试全绿（控制者独立复跑）；本期结束：**875 测试全绿**（+10 钉测；
  含评审 round 1 的 3 条追加钉测）。

## 一、交付

### 1. 辅助片段生成器（`ScreenRecorder/Sources/Core/MultiSourceComposition.swift`）

- `HelperSegmentKind { frozen, reversed }` + `HelperSegmentRequest`（Hashable：来源 URL /
  源区间 / speed / kind / duration）。
- `HelperSegmentStore.segmentURL(for:)`：缓存目录
  `temporaryDirectory/MultiSourceHelpers/<sha256(request)>.mp4`；命中直接返回，未命中离线
  生成后「临时文件 → 原子落盘」。生成器可注入（失败回退钉测/测试假件）。
  - 静帧：`AVAssetImageGenerator` 取冻结帧，`AVAssetWriter` 以 30fps 重复该帧铺满
    `duration`（帧数 = round(duration × 30)）；
  - 逆序：按输出帧反向采样源时间 `s = sourceEnd − (t + 半帧) × speed`，逐帧取帧重排写
    30fps 视频，时长 = `(sourceEnd − sourceStart) / speed`；
  - 端点兜底：源区间端点允许落在资产末尾，取帧前退到最后一帧内。
- `blackSegmentURL(duration:size:)`：黑场占位片段（辅助生成失败时按段占位）。

### 2. 合成构造器（同文件）

`MultiSourcePreviewComposition.buildPreviewComposition(document:resolution:helpers:)`：

- 先 `EditDocument.validate`，按 `compositionPlacements` **作者顺序**建单视频轨：
  - 普通片段 → `insertTimeRange` 源区间，`scaleLastInsertion` 以 `scaleTimeRange`
    精确重定到 `placement.outputDuration`（speed ≠ 1 / 取整补偿）；
  - 定格/倒放 → 辅助片段整段插入并重定时长；辅助生成失败 → 黑场占位（画面黑但时间线
    占位、不阻塞播放）；
  - 相邻段按 `placement.outputStart` 校验连续（误差 > 1e-6 抛
    `placementDiscontinuity`）；
- 音轨只插普通片段（speed ≠ 1 同样 scaleTimeRange）；定格/倒放插入**空区间**（静音窗），
  无音轨来源也以空区间对齐——音频轨与视频轨按同一 `outputStart` 落位；
- 视频插入点取轨末尾（append 语义，避免浮点落位早于末尾时 ripple 插入），残差 > 1µs
  用空区间对齐；
- 来源 security-scoped 访问由模型侧持有（构建期 → 播放生命周期）。

### 3. 模型预览切换（`ZoomEditorWindow.swift`）

- `isMultiSourceDocument`（brief 口径：池空**且**全部 `sourceID == nil` 才是单源）分流；
  单源路径的 `player` / `PlayheadTick` / 合成窗 / 墙钟 / 观察器逻辑**逐位不变**。
- 多源：异步构建合成 → `AVPlayer(playerItem:)` 替换预览（`activePlayer` 供
  `PlayerPreview` 使用；`@Published previewCompositionPlayer` 驱动换人）。
- `seek(to:)` 直接零容差 seek 合成；播放/暂停直接控制合成播放器；`synthWindow` 恒 nil、
  不启用墙钟；30Hz ticker 保留（关键帧平滑 + 原生暂停两拍去抖 + 片尾收播）。
  **速度不再写 `player.rate`**：合成已用 `scaleTimeRange` 表达速度，再按片段速度写 rate
  会二次变速（该差异已在注释与报告中明示）。
- 编辑变化 → 300ms 防抖重建（结构签名 `clips + mediaSources` 不变则不重建）；
  重建期间旧播放器继续可播；完成后按当前播放头 seek，并保持原播放状态。
- `prepareForClose`：取消重建任务、摘观察器、停播/释放合成、释放来源 security-scoped
  访问。
- 音量：安装时 `compositionPlayer.volume = sourceVolume`，`sourceVolume.didSet` 同步；
  配乐沿用既有 `voiceoverMusicPlayer` 逻辑（合成路径 `synthWindow == nil`，配乐照常播）。
- 「正在准备预览…」状态（多源构建期显示）。

## 二、测试

命令：

```
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test \
  -project Hummingbird.xcodeproj -scheme Hummingbird -configuration Debug \
  -derivedDataPath .build -destination 'platform=macOS'
```

结果：**Executed 875 tests, with 0 failures**（865 基线 + 10 新增）。全量共跑 **4 次**
（实现完成 872×1、自修 hardening 后 872×1、评审 round 1 修复后 875×2），均全绿；
单源既有播放/模型钉测期望值零改动。

| brief 测试组 | 钉测 | 结果 |
| --- | --- | --- |
| 1 合成时序 | `testBuildPreviewCompositionTimingTracksAndSilentSynthesizedSegments`：双源+变速+定格+倒放 → 时长 4.0s == outputDuration（±1e-3）、视频段数 == placements（4）、普通段音轨有覆盖 / 3–4s 静音窗零覆盖 | ✅ |
| 2 辅助生成 | `testHelperStoreFrozenSegmentDurationAndCacheHit`：静帧时长 0.4s（±0.05）、命中缓存 mtime 不变且只生成一次；`testHelperStoreReversedFirstFrameMatchesSourceEnd`：逆序首帧明显亮于末帧（像素探针，证明源区间末帧→首帧重排） | ✅ |
| 3 模型分流 | `testSingleSourceDocumentKeepsLegacyPlayerPath`：单源 `isMultiSourceDocument == false`、无合成播放器、`activePlayer === player`；`testMultiSourceDocumentBuildsCompositionPlayerAndSeeks`：合成播放器非 nil、音量 == sourceVolume、`seek(to: 0.3)` 后播放器时间 0.3（±0.05s） | ✅ |
| 4 重建防抖 | `testPreviewRebuildDebouncesConsecutiveEdits`：防抖窗内两次 `setClipSpeed` → 只成功构建一次 | ✅ |
| 5 失败回退 | `testHelperFailureFallsBackToBlackAndKeepsPlayablePreview`：注入抛错生成器 → 合成播放器仍非 nil、黑场时长 0.4s（±0.05）、可 seek 不崩 | ✅ |

### 变异验证

1. `isMultiSourceDocument` 恒 `false`（关闭合成分流）→
   `testMultiSourceDocumentBuildsCompositionPlayerAndSeeks`、
   `testPreviewRebuildDebouncesConsecutiveEdits`、
   `testHelperFailureFallsBackToBlackAndKeepsPlayablePreview` **红**；
   单源测试与合成构造器/辅助测试仍绿（分流职责边界成立）。恢复后全绿。
2. 逆序采样改为正序（`source = start + …`）→
   `testHelperStoreReversedFirstFrameMatchesSourceEnd` **红**（首/末帧亮度断言）；
   其余 6 条绿。恢复后全绿。

## 三、构建 / 警告

- `xcodebuild clean build` → **BUILD SUCCEEDED**。
- 零新增警告：新增两文件无任何编译警告；clean build 仅剩既有警告
  （`ZoomEditorWindow` 537/556 filmstrip/waveform 并发捕获、876 deprecated
  allowedFileTypes、1746 未读 weak self、2189 非隔离引用；`OfflineZoomRenderer`
  272/325；`PreferencesView` 727；`RecordingListTable` 335/346 等）。

## 四、待真机验证

1. **多源预览音画同步**：不同帧率/采样率来源拼接后的口型/动作同步；变速段预览音频走了
   `scaleTimeRange`（时间重定，非变调保持）——与导出（变调不变声）存在听感差异，需确认
   可接受或后续改用离线变调音轨。
2. **重建观感**：编辑后 300ms 防抖重建期间旧播放器继续播；换人瞬间有 seek 停顿，需真机
   观察是否黑屏/卡顿（长倒放段辅助生成越慢越明显）。
3. **辅助生成耗时**：长倒放段（数十秒 4K）逐帧 `AVAssetImageGenerator` 取帧的耗时与
   内存；缓存键只看路径/区间，不含源文件 mtime/大小（同路径换文件不会失效）。
4. **原生传输控件**：合成路径的原生悬浮控件暂停由 ticker 两拍去抖接受；暂停态原生拖动
   不会同步模型播放头（需后续补）。
5. **沙盒/书签**：真实导入池来源的 security-scoped 访问在「构建 → 播放 → 重建/关窗」
   全生命周期可用性（当前换人时先停旧播放器再释放旧 access）。

## 五、顾虑 / 范围

- 预览画布近似：合成普通段直接插入来源自然尺寸，播放器 aspect-fit；不同尺寸来源在
  同一合成轨上的尺寸/旋转归一不如导出（导出逐来源 `orientedTransform + canvasScale`）；
  定格/倒放辅助片段经 generator 已烘焙 preferredTransform。屏幕录制来源（identity）
  无差异，旋转导入源的真实观感待真机确认。
- 合成音频在变速段不做变调保持（见上）；预览为近似，导出为权威。
- 未触碰导出（A 批）与素材库 UI（B-2）；测试只新增 `MultiSourceCompositionTests`。
- composition 为进程内对象；辅助片段为临时缓存（不随草稿持久化，可随时重生成）。

## 六、评审 round 1 修复（2026-12-05）

### Important 1：首次合成未就绪/失败的静默死锁 → 显式状态 + 重试

- 新增 `PreviewPreparationState { ready / preparing / failed(String) }`（模型
  `@Published previewPreparation`）。首次构建（无播放器）即 `.preparing`；成功换人
  `.ready`；首次失败**自动重试一次**，仍失败 → `.failed(原因)`；重建失败但旧播放器仍在
  → 保持 `.ready`（旧预览可播）。
- **未就绪不得假播放**：`beginPlayback` 在多源且 `previewCompositionPlayer == nil` 时
  直接返回（`isPlaying` 保持 false）；`seek(to:)` 仍更新模型播放头与
  `pendingCompositionSeek`（时间线/面板可用）。
- UI：`PlayerPreview` 区覆盖层——`preparing` 显示「正在准备预览…」，`failed` 显示
  「预览不可用：<原因>」+「重试」按钮（`retryPreviewBuild()` 强制立即重建）。
- 钉测：`testFailedPreparationStateRetriesBlocksPlaybackButAllowsSeek`——注入恒失败
  构造器 → 尝试 2 次（自动重试 1 次）→ `.failed`、无播放器、`isPlaying == false`、
  `seek` 后 playhead 正确、不崩；恢复真实构造器并「重试」→ `.ready`、按保留播放头落位。

### Important 2：普通片段视频越界 → 钳制 + per-segment 回退

- `insertVideo` 新增 `maxSourceEnd`（来源资产时长），视频源区间对齐音轨侧既有钳制。
- 插入仍失败（含部分插入）→ `removeTimeRange` 回滚到插入前轨末 → 该段黑场占位
  （时长达标），其余段继续。
- 钉测：`testBuildClampsOutOfRangeSourceAndKeepsFollowingPlacementsAligned`——主源
  1s 资产配 `[0,2)` 段 → 钳制内容拉伸占满 2s；完全越界 `[5,6)` 段黑场占位；后续段
  起点仍为 2/3/4s，总时长 4.5s（±1e-3）。

### Minor 1：合成轨负缺口

- `alignVideo(to:)` 返回后续实际插入起点：正缺口补空区间；负缺口（`scaleTimeRange`
  取整后轨末超出 placement）**记日志并按实际轨末继续**；构建末尾自检合成时长与
  `outputDuration` 偏差 >1e-3 时记日志（不静默漂移）。
- 原 4 段时序钉测扩展：断言含变速段（0.5×）的段起点 `[0, 1, 3, 3.4]` 与轨末 4.0s
  均在 1e-3 内。

### Minor 2：辅助片段偶数尺寸

- 定格/逆序写码尺寸 `& ~1`（与黑场路径一致），取帧经黑底等比合成到偶数画布。

### Minor 3：缓存键含来源 size + mtime

- `HelperSegmentStore` 缓存键加入来源文件 `size` 与 `mtime`（同路径换文件不复用陈旧
  片段）；钉测 `testHelperCacheKeyInvalidatesWhenSourceMTimeChanges`：touch 源文件后
  请求 → 新缓存文件、生成计数 +1。

### 修复后测试 / 构建

- **875/875 绿**（round 1 修复后全量 2 次）；单源零漂移硬约束保持。
- 增量/clean build 均 **BUILD SUCCEEDED**；新增文件零编译警告，仅剩既有警告。
- 记账不改：预览画布/旋转近似、变速合成音频音高变化（导出变调保持）、长倒放生成
  耗时、池非空但无片段的文档判多源（B-2 产品行为）。
