# E 批·快赢收尾 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 落地总路线图 P0 批——清掉已实现功能的六项遗留缺口（合成窗内原生拖动、音频倒放出声、画质下拉、转场浏览面板、定格窗缩放块形态一致、删重复置灰条目）。

**Architecture:** 前四项是既有函数/UI 的小改；第 5 项在两条播放路径各加一个「原生拖动→落位」同步点；第 6 项（音频倒放）是本批最大项——新增离线反转音频生成器（内容哈希缓存，镜像视频辅助片段的既有模式），预览合成与导出两条路径消费它，`mutedOutputWindows` 语义收窄为仅定格。

**Tech Stack:** Swift / AVFoundation（AVAssetReader/Writer、AVMutableComposition）/ XCTest。

**Spec:** `docs/superpowers/specs/2026-12-17-roadmap-design.md`（P0 批）。

## Global Constraints

- 测试命令（全程用这个；测试 bundle 名是 `HummingbirdTests`，不是目录名）：
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Hummingbird.xcodeproj -scheme Hummingbird -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" test`
  定向跑加 `-only-testing:HummingbirdTests/<类名>/<方法名>`。
- macOS 13+（deploymentTarget 13.0）；新增 API 不得越过。
- 文案一律中英双语（`NSLocalizedString` + Localizable 补英文）。
- 不改既有钉测期望——除非本计划任务内明确标注「有意行为变更」。
- 逐任务提交；Task 6 完成后全量连续两次全绿才算批完。
- 播放时序断言用推进性轮询 + 截止时间，不写固定睡眠（仓库有 flake 前科）；
  落点断言避开精确边界值（源→成品映射有浮点噪声，2.5→3.0 前科）。

## Review Focus

1. **原生拖动落点恰在定格窗边界**：拖到窗边界 ±浮点噪声时会被判成「窗内拖动」或「窗外 seek」二选一，期望行为：确定性按落点所在轴处理，不抖动。→ 钉测落在窗内但避开精确边界（Task 5）。
2. **倒放音频的多声道交错**：反转必须按「帧」反转（声道交错保持成对），按样本反转会导致左右声道互换。→ 双声道钉测（Task 6）。
3. **画质设置跨合成重建**：重建 `replaceCurrentItem` 后新 item 必须重应用画质，否则下拉显示与实际不符。→ 钉测（Task 4）。
4. **mutedOutputWindows 语义收窄的波及面**：既有测试可能断言「倒放段静音」。→ Task 6 第一步先 grep 盘点，逐条标注有意变更。
5. **转场面板对「无接缝」文档**（单片段）：面板必须可用但按钮给出无接缝反馈，不得崩溃或静默无效。→ 钉测（Task 2）。

---

### Task 1: 删除重复置灰条目「分割删除」

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:4395`（删一行）

**Interfaces:** 无（纯删除）。

- [ ] **Step 1: 删除 `disabledTool("square.split.2x1", "分割删除：未实现")` 行**

分割功能已由 ⌘B 与工具栏剪刀按钮提供，该置灰条目是重复误导。

- [ ] **Step 2: 验证无残留引用**

Run: `grep -n "分割删除" ScreenRecorder/Sources/UI/ZoomEditorWindow.swift ScreenRecorder/Sources/*.swift 2>/dev/null; grep -rn "分割删除" ScreenRecorder/Sources --include="*.strings" 2>/dev/null | head -3`
Expected: 仅可能剩 ⌘B 功能自身的文案（若有），无「分割删除：未实现」。

- [ ] **Step 3: 全量跑一遍确认绿**

Run: 上方 Global Constraints 全量命令
Expected: 891 tests, 0 failures

- [ ] **Step 4: Commit**

```bash
git add ScreenRecorder/Sources/UI/ZoomEditorWindow.swift
git commit -m "chore: 删除工具栏重复置灰条目「分割删除」（⌘B 已提供）"
```

---

### Task 2: 转场浏览面板（左栏转场页签）

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（`isImplemented` 加 `.transition`；新面板 view；模型加 `setTransitionKind`）
- Test: `ScreenRecorderTests/`（转场相关既有测试文件，grep `cycleTransitionNearPlayhead` 所在测试类）
- Modify: `ScreenRecorder/Sources/**/*.strings`（双语）

**Interfaces:**
- Consumes: `nearestSeam(toOutputTime:)`、`addTransition(at:kind:)`（:1412）、`removeTransition(at:)`、`setTransitionDuration(at:duration:)`、`EditTransition.Kind`（.black/.crossfade）、`transitions[seam]?.duration`
- Produces: `func setTransitionKind(at seam: Int, _ kind: EditTransition.Kind?)`（kind nil = 移除）——面板与后续 C 批共用

- [ ] **Step 1: 写模型层失败测试**

```swift
@MainActor func testSetTransitionKindReplacesAndRemoves() throws {
    // 两片段文档；setTransitionKind(at: 0, .black) → transitions[0]?.kind == .black
    // 再 setTransitionKind(at: 0, .crossfade) → 替换为 .crossfade（不叠加）
    // setTransitionKind(at: 0, nil) → transitions[0] == nil
}
@MainActor func testTransitionPanelSingleClipHasNoSeam() throws {
    // 单片段文档 nearestSeam == nil：setTransitionKind 不崩溃、transitions 仍空
}
```

- [ ] **Step 2: 跑测试确认失败**

Run: 定向 `-only-testing:HummingbirdTests/<类>/testSetTransitionKindReplacesAndRemoves`
Expected: FAIL（`setTransitionKind` 不存在）

- [ ] **Step 3: 实现 `setTransitionKind(at:_:)`**

放在 `removeTransition`（:1455 附近）：kind 非 nil 走 `addTransition`、nil 走 `removeTransition`。

- [ ] **Step 4: 转场页签面板**

`isImplemented` 改为包含 `.transition`；为 `.transition` 页签加面板（与音频页签面板同布局模式）：
- 三个按钮 无 / 黑场 / 溶解 → `setTransitionKind(at: nearestSeam(toOutputTime: playhead)!, …)`；无接缝时按钮置灰 + help「需要两个相邻片段」；
- 时长行：Stepper 0.2…2.0（复用 `setTransitionDuration`，读 `transitions[seam]?.duration ?? 0.5` 默认）；
- 面板顶部注明「作用于播放头所在接缝」（与 ⇧⌘T 同语义）。

- [ ] **Step 5: 双语补齐**

新增字符串进 Localizable（中文源 + en 补齐），grep 校验无漏。

- [ ] **Step 6: 跑定向 + 全量，Commit**

```bash
git add -A ScreenRecorder ScreenRecorderTests
git commit -m "feat: 左栏转场页签浏览面板（无/黑场/溶解 + 时长，作用播放头接缝）"
```

---

### Task 3: 定格窗内缩放块铺块（形态一致）

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomTimelineStrip.swift:509-537`（`zoomBlockRanges` 认领定格窗）
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（若映射需新纯函数）
- Test: `zoomBlockRanges` 的既有测试文件（grep `zoomBlockRanges` 定位）

**Interfaces:**
- Consumes: `zoomBlockRanges(displayed:document:)`（nonisolated static，成品轴映射）、`EditDocument.compositionPlacements`（定格窗输出区间）
- Produces: 定格窗输出区间返回块 `(index, start, end)`——`start`/`end` 为该段在成品轴的输出区间；调用方绘制逻辑零改动

- [ ] **Step 1: 写失败测试**

```swift
func testZoomBlockRangesCoversFreezeWindow() {
    // 文档：zoom 段与一个 frozen clip 重叠（frozenDuration 非 nil）。
    // 断言：返回的 ranges 含一个覆盖定格输出窗的块，且与相邻普通段块连续无缺口。
}
func testZoomBlockRangesFreezeOnlyDocument() {
    // 无 zoom 段的纯定格文档 → ranges 不含定格窗块（无缩放就无块，避免误铺）。
}
```

- [ ] **Step 2: 跑确认失败 → Step 3: 实现**

`zoomBlockRanges` 内：定格片段（`frozenDuration != nil`）不再「退化不认领」——按 `compositionPlacements` 的输出区间产出块，缩放值取冻结点的生效变换（与既有取值口径一致：播放头生效值）。纯定格无 zoom 段不产出（第 2 条测试）。

- [ ] **Step 4: 跑定向 + 全量 → Commit**

```bash
git commit -m "fix: 定格窗内绘制缩放块（与画面实际缩放形态一致；评审遗留 Minor）"
```

---

### Task 4: 播放器画质下拉（原画 / 流畅）

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（模型属性 + 应用点 ×3 + 播放控制行 UI）
- Modify: `ScreenRecorder/Sources/**/*.strings`

**Interfaces:**
- Produces:
  - `enum PlaybackQuality: String, CaseIterable { case full, smooth }`（显示：原画 / 流畅）——放 ZoomEditorModel 同文件
  - `var playbackQuality: PlaybackQuality { get set }`（didSet 应用到两个播放器的 currentItem）
  - `private func applyPlaybackQuality()`：`.full` → `preferredForwardVideoFrameDuration = .zero`；`.smooth` → `CMTime(seconds: 1.0/15.0)`（解码减负档）
- 应用点（三处，缺一会被 Review Focus 3 咬）：① 首建 `installCompositionPlayer` 首建支；② 重建支 `replaceCurrentItem` 后；③ 源片播放器 `player` 的 item 变化处（单源路径，找 `AVPlayerItem` 创建/替换点，grep `AVPlayerItem(asset` 或 `replaceCurrentItem`）

- [ ] **Step 1: 写失败测试**

```swift
@MainActor func testPlaybackQualityAppliesToItems() { /* set .smooth → 合成 player.currentItem.preferredForwardVideoFrameDuration == 1/15 ±ε；set .full → == .zero */ }
@MainActor func testPlaybackQualitySurvivesRebuild() { /* 多源首建 → set .smooth → 触发编辑重建 await → 新 item 仍 1/15 */ }
```

- [ ] **Step 2: 确认失败 → Step 3: 实现（enum + didSet + 三处应用点）→ Step 4: 定向绿**

- [ ] **Step 5: UI**

播放控制行加紧凑 `Picker`（原画/流畅），绑定 `model.playbackQuality`；双语。

- [ ] **Step 6: 全量 → Commit**

```bash
git commit -m "feat: 播放器画质下拉（原画/流畅；跨重建与单源路径一致应用）"
```

---

### Task 5: 合成窗内原生拖动生效

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（单源 `playbackTick` 合成窗分支 :2509；合成路径 `installCompositionTimeObserver` :3071）
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（若反向映射缺）
- Test: ticker 既有测试类（grep `testTickerTreatsNativeDragAcrossSynthWindowAsSeek` 所在文件）

**Interfaces:**
- Consumes: `SynthPlaybackClock`、`synthWindow`、`clipsDocument.sourceTime(forOutputTime:)`
- Produces: `func outputTime(forSourceTime t: TimeInterval) -> TimeInterval?`（EditDocument 纯函数；`sourceTime(forOutputTime:)` 的逆映射，穿过定格占位轴）

- [ ] **Step 1: 反向映射失败测试**

```swift
func testOutputTimeForSourceTimeWithFreeze() {
    // 文档 [0,1) + 定格[1,1.5) + [1,4)：源 2.5 → 输出 3.0（定格占 0.5 的既有口径）；
    // 源超出全部片段 → nil。
}
```

- [ ] **Step 2: 单源窗内拖动失败测试**

```swift
@MainActor func testNativeDragInsideSynthWindowSeeksToMappedOutput() {
    // 进入定格窗播放中；模拟原生拖动（直接 set player 当前时间到窗内另一源时刻，
    // 避开窗口边界 ±0.1s）；推进性轮询断言 playhead == outputTime(forSourceTime:) 映射值 ±0.05，
    // 且窗照常退出后继续播。
}
```

- [ ] **Step 3: 合成路径暂停拖动失败测试**

```swift
@MainActor func testCompositionPausedNativeDragSyncsPlayhead() {
    // 多源首建 → 暂停态直接改 compositionPlayer 时间（模拟原生拖动 ±0.5s 处）；
    // 0.25s 观察器周期内轮询 playhead 同步到该值 ±0.05；isPlaying 保持 false。
}
```

- [ ] **Step 4: 跑三个测试确认失败 → Step 5: 实现**

- 单源：`playbackTick` 合成窗分支加漂移检测——期望播放器时间 = 窗锚点源时间（既有锚点变量），`|player.currentTime − 期望| > 0.25` 时视为原生 seek：`outputTime(forSourceTime:)` → `seek(to:)`（进/出窗语义复用既有 seek 分支，零新逻辑）。
- 合成路径：`installCompositionTimeObserver` 闭包加暂停支——`timeControlStatus != .playing && pendingCompositionSeek == nil && |playerTime − playhead| > 0.05` → `playhead = clamp(playerTime)`（暂停态 ticker 已停，观察器是唯一同步点；不触发播放）。
- EditDocument：实现 `outputTime(forSourceTime:)`（遍历 placements 累加轴，与 `sourceTime(forOutputTime:)` 同一数据源互逆）。

- [ ] **Step 6: 定向绿 + 全量 → Commit**

```bash
git commit -m "feat: 合成窗内与暂停态的原生拖动生效（单源映射 seek + 合成路径观察器同步）"
```

---

### Task 6: 音频倒放出声（本批最大项）

**Files:**
- Create: `ScreenRecorder/Sources/Core/ReversedAudioGenerator.swift`
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift:740-742`（`mutedOutputWindows` 收窄为仅定格）
- Modify: `ScreenRecorder/Sources/Core/MultiSourceComposition.swift`（预览合成：倒放 placement 插反转音轨）
- Modify: `ScreenRecorder/Sources/Core/ExportCore.swift`（导出：倒放段消费反转音频）
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:4372`（help 文案去「音频静音」）
- Test: `ScreenRecorderTests/ReversedAudioTests.swift`（新建）+ 既有导出探针测试文件补端到端

**Interfaces:**
- Produces:
  - `struct ReversedAudioGenerator`：`static func reversedAudioFile(for sourceURL: URL, range: CMTimeRange, cacheDirectory: URL) async throws -> URL`——读 PCM（AVAssetReader，`kAudioFormatLinearPCM` 交错格式）→ **按帧反转**（声道交错保持成对）→ AVAssetWriter 写 CAF；缓存键 = 路径 + 文件 mtime + 区间（与视频辅助片段缓存键同口径，含版本段）
  - `mutedOutputWindows()` 语义：仅定格窗（倒放窗移出）——**有意行为变更**
- Consumes: 视频辅助片段的缓存目录与键格式（grep MultiSourceComposition.swift 的 helper cache 键构造，镜像之）

- [ ] **Step 0: 盘点语义变更波及面**

Run: `grep -rn "mutedOutputWindows\|倒放.*静音\|静音.*倒放" ScreenRecorder/Sources ScreenRecorderTests`
逐条列出既有断言里「倒放段静音」的测试——Task 6 内逐条改期望并在提交信息里标注有意变更（不含定格）。

- [ ] **Step 1: 生成器失败测试**

```swift
func testReversedAudioReversesFramesKeepsChannelPairing() async throws {
    // 夹具：双声道 44.1k，左=440Hz 扫频、右=880Hz（左右可区分）。
    // reversedAudioFile → AVAssetReader 读回：
    // 1) 时长 == 原区间时长 ±1 样本；
    // 2) 首帧区间的左声道内容 ≈ 原尾帧区间的左声道内容（按帧反转）；
    // 3) 任一帧内左右声道保持原配对（左 440 特征、右 880 特征，不被互换）。
}
func testReversedAudioCacheKeyInvalidatesOnRangeChange() { /* 同源不同区间 → 不同缓存文件 */ }
```

- [ ] **Step 2: 实现生成器（按帧反转 + 缓存）**

- [ ] **Step 3: 预览合成失败测试**

```swift
func testCompositionReversedPlacementHasAudioTrack() async throws {
    // 双源文档含倒放段（既有诊断夹具风格）→ buildPreviewComposition：
    // 倒放窗输出区间上存在音轨 insert（此前空区间），时长 == 窗时长 ±0.05。
}
```

- [ ] **Step 4: 预览合成实现**——倒放 placement：先 `reversedAudioFile(for: 来源, range: 源区间)`，插入音轨该文件全量、`scaleTimeRange` 到窗时长（变速倒放段同缩）；辅助生成失败回退空区间（黑场逻辑同级，不阻塞预览）。

- [ ] **Step 5: 导出失败测试**

```swift
func testExportReversedSegmentAudibleFreezeSilent() async throws {
    // 端到端（既有导出探针风格）：文档 普通段 + 倒放段 + 定格段 → 导出 →
    // 倒放窗 RMS > 阈值（出声）；定格窗 RMS ≈ 0；普通段 RMS 正常。
}
```

- [ ] **Step 6: 导出实现**——`ExportCore` 音频装配处：倒放段不再走静音窗，消费 `reversedAudioFile` 产物（与普通段同一插入通路，时间键为输出轴）。

- [ ] **Step 7: mutedOutputWindows 收窄 + 既有测试逐条更新（Step 0 清单）+ help 文案与双语**

- [ ] **Step 8: 定向绿 + 全量连续两次 → Commit**

```bash
git commit -m "feat: 倒放段音频反转出声（离线反转生成器 + 预览/导出双路径；定格仍静音；mutedOutputWindows 收窄为仅定格——有意行为变更）"
```

---

## 批次收尾（Task 6 之后）

- [ ] 全量连续两次 0 失败（记录数字）
- [ ] 快照自查：转场面板、画质下拉、定格窗缩放块各一张
- [ ] 派范围复审（重点：Review Focus 五项 + Task 6 语义变更波及面）
- [ ] 复审通过后按既有授权合并/推送前向用户汇报
