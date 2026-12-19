# 媒体池平权 + 时间线拖动换位 实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 主源录屏升格为媒体池普通条目（可删、删则相关片段涟漪移除），时间线片段块拖动换位（转场重映射、可撤销）。

**Architecture:** 升格在模型边界单点完成（init / loadMediaInfo 装载后），validate 的 nil 兼容语义保留为垫片，活流程不再出现 nil 引用；池删除复用既有 `removingOutputRange` 波纹删除原语（转场/关键帧语义免费复用）；换位走既有 DragSession 框架 + 统一闸；播放路由随升格自动统一到合成预览路径（旧直连路径代码保留、测试仍覆盖）。

**Tech Stack:** Swift 5 / AppKit / AVFoundation；测试 XcodeGen 工程 `HummingbirdTests`。

**Spec:** `docs/superpowers/specs/2026-12-19-pool-equal-footing-drag-reorder-design.md`

## Global Constraints

- 一切编辑走 `applyEdit`/`applyClipEdit` 统一闸（落库 + 存草稿 + 撤销栈）；clips 缩短后 `clampSelections()`。
- 旧草稿无损升格；`EditDocument.validate` 的 nil 兼容语义不改（垫片）。
- 升格书签以 `.securityScope` 创建；`resolveSourceURLs()` 对与 `item.url` 同文件的条目**身份直供**（不走 startAccessing 闸，R1）。
- 命中优先级：缩放段块/手柄 > 接缝手柄（±4pt）> 片段块 > 音频车道。
- 换位拖拽阈值 ≥6px；Esc 取消；转场重映射规则 = 两端片段仍相邻才保留。
- 测试跑法：`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Hummingbird.xcodeproj -scheme Hummingbird -destination 'platform=macOS' CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM="" test`（bundle 名 `HummingbirdTests`；ad-hoc 签名）。
- 每个任务收尾跑**全量**测试（952 起步）并全绿才 commit。

## Review Focus

1. 旧草稿全要素无损升格（转场/关键帧/叠层/定格/倒放/变速混合）——Task 1 升格测试覆盖。
2. 已升格草稿二次打开：书签安全域闸失败不得剔除主源条目（身份直供）——Task 2 测试覆盖。
3. 池删除涟漪的转场缝收敛与撤销回放——Task 3/4 测试覆盖。
4. 换位转场重映射：相邻保留/断裂丢弃/两旧缝不映射到同一新缝——Task 6 测试覆盖。
5. 视频带手势不回归：⌥+拖选仍批量删、块单击播放头落点、接缝手柄优先级——Task 7/8 步骤钉测 + 快照。

---

## Part 1：主源升格 + 删除规则 + UI

### Task 1: `EditDocument.promotingImplicitMainSource` 升格纯函数

**Files:**
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（媒体池 API 区，`removingMediaSource` 前）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`

**Interfaces:**
- Produces: `func promotingImplicitMainSource(id: String, name: String, bookmark: Data) -> EditDocument`——含 nil 引用片段 → 全部改写为 `id`、`EditMediaSource(id:name:bookmark:)` 插 `mediaSources` **首位**、过 `validate` 收口；无 nil 引用 → `self` 原样返回（幂等）。

- [ ] **Step 1: 写失败测试**（EditDocumentTests.swift）

```swift
func testPromotingImplicitMainSourceRewritesClipsAndInsertsPoolEntryFirst() {
    let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
    let doc = EditDocument(
        clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")],
        zoomSegments: [], mediaSources: [pool])
    let promoted = doc.promotingImplicitMainSource(
        id: "main-x", name: "主源.mp4", bookmark: Data([1]))
    XCTAssertEqual(promoted.clips.map(\.sourceID), ["main-x", "pool-b"])
    XCTAssertEqual(promoted.mediaSources.first?.id, "main-x")
    XCTAssertEqual(promoted.mediaSources.count, 2)
    XCTAssertEqual(promoted.mediaSources.first?.name, "主源.mp4")
    let again = promoted.promotingImplicitMainSource(id: "main-y", name: "x", bookmark: Data())
    XCTAssertEqual(again.clips.map(\.sourceID), ["main-x", "pool-b"], "幂等：不重复升格")
    XCTAssertEqual(again.mediaSources.count, 2)
}
```

- [ ] **Step 2: 跑测试确认红**——`-only-testing:HummingbirdTests/EditDocumentTests/testPromotingImplicitMainSourceRewritesClipsAndInsertsPoolEntryFirst`，期望编译红（方法不存在）。
- [ ] **Step 3: 实现**（签名如上；nil 改写用值拷贝 `var c = clip; c.sourceID = id`，插入 `mediaSources` 首位后 `EditDocument.validate`）。
- [ ] **Step 4: 跑测试确认绿 + 全量绿**。
- [ ] **Step 5: Commit** `feat: EditDocument 主源升格纯函数（nil 引用改写 + 条目插池首位）`

### Task 2: 模型边界接线（init/loadMediaInfo 升格 + 主源条目识别 + 解析身份直供）

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:795`（init 的 `listViewModel.loadDraft` 调用处）、`loadMediaInfo()` 内 clips.isEmpty 重读分支（~832）、`resolveSourceURLs()`（~2111）
- Test: `ScreenRecorderTests/MultiSourceCompositionTests.swift`

**Interfaces:**
- Consumes: Task 1 `promotingImplicitMainSource(id:name:bookmark:)`
- Produces: `ZoomEditorModel.mainSourceEntryID: String?`（`private(set)`）——升格路径直接赋值；已升格草稿按书签解析 URL 与 `item.url` 同文件识别。`resolveSourceURLs()` 对 `url.standardized == item.url.standardized` 的条目直供 `poolURLs[id] = item.url`（跳过安全域闸）。

- [ ] **Step 1: 写失败测试**（MultiSourceCompositionTests.swift；夹具 nil 片段草稿 + makePlainMovie 2s 主源）

```swift
@MainActor
func testPromotedMainSourceSurvivesReloadAndResolution() async throws {
    // 夹具：saveDraft 含 nil 片段草稿 → model 初始化
    // 断言1: model.clips 全非 nil；mediaSources 首位条目 id == model.mainSourceEntryID
    // 断言2: model.resolveSourceURLs()?.resolution.url(for: model.mainSourceEntryID) == item.url
    // 断言3: listViewModel.saveDraft(model.clipsDocument) 后再建第二个 model（模拟重开）：
    //        clips 仍全非 nil、mainSourceEntryID 与首例一致（书签 URL 身份识别路径）
    //        且 resolveSourceURLs 身份直供依旧
}
```

- [ ] **Step 2: 跑测试确认红**（mainSourceEntryID 不存在 → 编译红）。
- [ ] **Step 3: 实现**——init：`let document = promoteMainSourceIfNeeded(listViewModel.loadDraft(for: item, sourceDuration: 0))`，`loadMediaInfo` 重读分支同款；helper：

```swift
/// 主源升格（模型边界，设计 R1）：nil 引用 → 升格条目插池首位（书签 .securityScope；
/// 创建失败 → 原样返回 + NSLog，保持现状语义）。同时识别/赋值 mainSourceEntryID。
private func promoteMainSourceIfNeeded(_ document: EditDocument) -> EditDocument
```
识别逻辑：升格路径直接赋 `mainSourceEntryID = id`；已升格文档（无 nil 引用）逐条目 `URL(resolvingBookmarkData:)` 解析（不 startAccessing），解析 URL 与 `item.url.standardized` 相同 → `mainSourceEntryID = source.id`。`resolveSourceURLs()` 加身份直供分支（Global Constraints）。
- [ ] **Step 4: 跑测试绿 + 全量绿**（旧路径测试——空池 + nil 片段文档——不受影响：直连播放器路径在测试里仍可达）。
- [ ] **Step 5: Commit** `feat: 主源升格接线模型边界（init/loadMediaInfo + 解析身份直供）`

### Task 3: `EditDocument.removingSourceWithClips` 池删除涟漪纯函数

**Files:**
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（`removingMediaSource` 之后）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`

**Interfaces:**
- Consumes: `removingOutputRange(lower:upper:)`（EditDocument.swift:1043，转场重定位/关键帧平移/validate 收敛内建）、`compositionPlacements(_:)`
- Produces: `func removingSourceWithClips(id: String) -> EditDocument`——按 `compositionPlacements` **倒序**对引用片段逐一 `removingOutputRange`（倒序保证未删片段的输出坐标仍有效），最后移除池条目 + `validate`；id 不在池 → `self`。

- [ ] **Step 1: 写失败测试**——夹具：主源 1s + 池源 2 段（0–1、0–1）+ 两段间接缝转场 + 越新时长的关键帧；断言：池源两片段消失、主源片段保留、转场缝按移除后收敛（相交窗丢弃/其余重算下标——复用 removingOutputRange 既有钉测口径）、`mediaSources` 无 pool-b、输出时长 = 1s、**撤销回放**：对 promoted 文档连续 `removingSourceWithClips` 后用 applyEdit 前值可还原（模型侧在 Task 4 验证，此处纯函数断言文档态）。
- [ ] **Step 2: 跑测试确认红**。
- [ ] **Step 3: 实现**（签名如上；复用 removingOutputRange，不另写转场/关键帧逻辑）。
- [ ] **Step 4: 跑测试绿 + 全量绿**。
- [ ] **Step 5: Commit** `feat: 池来源删除涟漪纯函数（复用 removingOutputRange）`

### Task 4: 池 UI 平权（主源卡退役 + 删除确认流）

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`——主源卡视图块（~3810–3830，「打开编辑器时的录屏 · 不可从媒体池移除」）删除；池卡删除按钮（~3904）改造；`removeMediaSource(id:)`（~1191）重写
- Test: `ScreenRecorderTests/MultiSourceCompositionTests.swift`（模型层）

**Interfaces:**
- Consumes: Task 3 `removingSourceWithClips(id:)`、既有 `clipsReferencing(id:)`
- Produces: `func removeMediaSource(id: String) -> Int`——返回将被移除的片段数；**被引用时不弹确认（弹窗在 UI 层）**，直接 applyClipEdit 涟漪移除；未引用 → applyClipEdit 移除条目。UI 层删除按钮：`clipsReferencing(id:) > 0` → `NSAlert`（informativeText「将同时移除 N 个相关片段」）确认后调用；取消 → 无操作。

- [ ] **Step 1: 写失败测试**（模型层）：被引用来源经 `removeMediaSource` → 片段涟漪消失 + 条目移除 + `clipsDocument` 已落草稿；撤销（undo 栈）可还原。
- [ ] **Step 2: 跑测试确认红**（现 removeMediaSource 对被引用条目是 no-op——removingMediaSource 拒绝）。
- [ ] **Step 3: 实现**——`removeMediaSource` 改 `applyClipEdit { $0 = $0.removingSourceWithClips(id: id) }`（未引用时 removingSourceWithClips 只删条目——Task 3 语义已含）；主源卡视图块整块删除（升格后主源在池列表自然渲染）；池卡删除按钮接确认流。
- [ ] **Step 4: 跑测试绿 + 全量绿 + 快照测试绿**（素材页快照：主源徽章消失属预期视觉变更——如快照钉了徽章，更新基准图并在 commit message 注明）。
- [ ] **Step 5: Commit** `feat: 媒体池平权——主源卡退役 + 删除确认涟漪流`

### Task 5: 缩放导出门 R2（mainSourceID 线程）+ Part 1 真机验证

**Files:**
- Modify: `ScreenRecorder/Sources/Core/OfflineZoomRenderer.swift:1162`（`render(sourceURL:segments:clips:...)` 增参）、`zoomTransform` 门（~1559）、`contextCache[nil]`（~1316）；导出请求构造处（ExportCore 调用方，grep `OfflineZoomRenderer.render(`）
- Test: `ScreenRecorderTests/OfflineZoomRendererTests.swift`

**Interfaces:**
- Consumes: Task 2 `mainSourceEntryID`
- Produces: `render(..., mainSourceID: String? = nil, ...)`——默认 nil = 旧行为（测试零改动）；门 `guard sourceID == mainSourceID, let mainContext = contextCache[mainSourceID]`；导出请求构造方传入 `model.mainSourceEntryID`。

- [ ] **Step 1: 写失败测试**——升格后文档（clips 全有 id）+ 缩放段：`render(..., mainSourceID: id)` 断言缩放生效（帧变换非恒等）；不传 mainSourceID（默认 nil）断言无缩放（旧行为兼容）。
- [ ] **Step 2: 跑测试确认红**（升格文档现无任何缩放——门锁 nil）。
- [ ] **Step 3: 实现**（增参 + 门改 + `contextCache[mainSourceID]`；导出调用方穿线）。
- [ ] **Step 4: 跑测试绿 + 全量绿**。
- [ ] **Step 5: 真机验证清单（手动，逐项记录结果）**——普通单片段录屏打开编辑器：①自动出现主源池卡（无徽章）②播放走合成预览且画面/声音正常③定格/倒放段预览正常④导出成片画面/音质/时长对齐（音频归一路径恒真）⑤删除主源卡 → 确认弹窗 → 片段消失 → ⌘Z 还原。
- [ ] **Step 6: Commit** `feat: 缩放导出门按升格 id 判定（mainSourceID 线程）`

## Part 2：时间线拖动换位

### Task 6: `EditDocument.movingClip` 换位纯函数 + 转场重映射

**Files:**
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（剪映式编辑操作区，`removingOutputRange` 旁）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`

**Interfaces:**
- Produces: `func movingClip(from: Int, to: Int) -> EditDocument`——移除下标 `from` 后按插入位 `to`（0...clips.count-1，移除后坐标系）重排；**转场重映射**：旧缝 s 两端 clip（按原下标追踪身份）换位后仍相邻 → 转场映射到新缝 `max(newX, newY)`；断裂 → 丢弃；两个旧缝不得映射到同一新缝（按原下标对唯一性保证）。越界/`from == to`（换位后坐标）→ `self`。末过 `validate`。

- [ ] **Step 1: 写失败测试**——四片段 A B C D + 缝 1/2/3 转场各一：①`movingClip(from: 2, to: 0)`（C→首位）→ 顺序 C A B D；缝 2（B|C）断裂丢弃；缝 1（A|B）与缝 3（C|D）重映射到新相邻位（断言精确新缝下标）；②同源相邻换位不动转场（A B 互换 → 缝 1 保留）；③越界 → 原文档；④撤销回放（值相等）。
- [ ] **Step 2: 跑测试确认红**。
- [ ] **Step 3: 实现**（原下标→新下标映射表驱动；重映射规则如上）。
- [ ] **Step 4: 跑测试绿 + 全量绿**。
- [ ] **Step 5: Commit** `feat: 片段换位纯函数（转场按相邻重映射）`

### Task 7: 视频带逐片段块布局 + 命中优先级 + ⌥ 拖选迁移

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomTimelineStrip.swift`（`ZoomTimelineGeometry` 扩展 + mouseDown 命中分类 ~1129–1208）、`ZoomTimelineGeometryTests.swift`
- Test: `ScreenRecorderTests/ZoomTimelineGeometryTests.swift`

**Interfaces:**
- Produces: `ZoomTimelineGeometry.clipBlocks(clips: [EditClip], scale: CGFloat, offset: TimeInterval, band: CGRect) -> [(index: Int, rect: CGRect)]`（成品轴逐片段矩形；钉测面）；mouseDown 命中分类新增 `.clipBlock(index: Int)`，优先级：缩放段块/手柄 > 接缝手柄 > clipBlock > 音频车道 > 空白（空白仅剩刻度/无 clip 覆盖区）；**框选删除手势改 ⌥ 武装**（`event.modifierFlags.contains(.option)` 且空白或块上按下均允许起选——与块拖拽以修饰键区分）；块单击（释放时位移 <6px）= `selectedClipIndex = index` + `seek(to: 点击点成品时间)`。

- [ ] **Step 1: 写失败测试**——clipBlocks 矩形钉测（两片段 + 缝隙为 0：矩形首尾相接；变速片段宽度按 displayDuration）；命中分类：块上按下 → `.clipBlock`；⌥+块上按下 → 框选起选。
- [ ] **Step 2: 跑测试确认红**。
- [ ] **Step 3: 实现**（布局纯函数 + mouseDown 分类改造 + 框选迁移；**接缝手柄命中优先于块**——缝 ±4pt 内按下仍走接缝路径）。
- [ ] **Step 4: 跑测试绿 + 全量绿 + 快照绿**。
- [ ] **Step 5: Commit** `feat: 视频带逐片段块布局 + 命中优先级 + ⌥ 拖选迁移`

### Task 8: 换位 DragSession（预览/磁吸/提交/取消）

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomTimelineStrip.swift`（DragSession 结构扩展 ~466、mouseDragged/mouseUp、绘制区）
- Test: 模型层已由 Task 6 覆盖；本任务为交互薄壳 + 手动验收

**Interfaces:**
- Consumes: Task 6 `movingClip(from:to:)`、Task 7 `.clipBlock` 命中
- Produces: DragSession 新 case `reorder(fromIndex: Int, currentTarget: Int)`；拖拽 ≥6px 进入换位态（源块半透明 + 目标接缝高亮线，磁吸 = 指针 x 最近接缝）；mouseUp → `applyEdit { $0 = $0.movingClip(from:to:) }` + `clampSelections`；Esc 取消还原；拖拽期间播放头/ticker 不受影响。

- [ ] **Step 1: 实现**（DragSession case + mouseDragged 磁吸计算 + mouseUp 提交 + Esc/取消路径；绘制薄壳）。
- [ ] **Step 2: 全量测试绿**（含快照——拖拽态无快照钉测，静态画面不变）。
- [ ] **Step 3: 手动验收**：拖块换位（正向/跨多缝/拖回原位=无操作）、⌥+拖选删除、块单击选中+播放头、Esc 中途取消、⌘Z 撤销换位、转场随相邻保留/断裂消失。
- [ ] **Step 4: Commit** `feat: 时间线片段块拖动换位（磁吸 + 统一闸提交）`

### Task 9: 收尾——全量验证 + 汇报

- [ ] **Step 1: 全量测试**（952+ 全绿）。
- [ ] **Step 2: 真机验收清单复查**（Task 5 清单 + Task 8 手动项）。
- [ ] **Step 3: 汇报推送**（仓库惯例：推送前单独确认）。
