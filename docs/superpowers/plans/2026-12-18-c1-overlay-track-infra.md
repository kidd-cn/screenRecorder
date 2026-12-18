# C 批 C-1 · 覆盖轨基建 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 落地覆盖轨基建——叠层元素模型 + 草稿格式、预览叠层（AVPlayerView 上层视图）、导出逐帧叠层合成、时间线叠层车道（绘制/选择/拖动/删除），解锁 C-2 文本起的后 5 个子批。

**Architecture:** 一次基建两条渲染路径：预览走 `PlayerPreviewContainerView` 顶层的叠层 NSView（模型订阅驱动重绘，坐 AVPlayerView 之上）；导出走 `OfflineZoomRenderer` 帧管线收尾处 CIImage 合成。两条路径共用唯一真源 `OverlayCanvasRenderer`（纯函数 CG 绘制）。元素几何**归一化 0…1**（相对输出画布，左上原点），多源不同分辨率同一几何。时间轴语义：元素区间恒在**成品轴**。C-1 只带一个管线证明用元素种类 `.box`（标注框），用户可见的创建入口随 C-2 文本页签来——本批验证靠钉测 + 快照探针。

**Tech Stack:** Swift / CoreGraphics / AVFoundation（CIImage 合成）/ AppKit NSView / XCTest。

**Spec:** `docs/superpowers/specs/2026-12-17-roadmap-design.md`（P1 · C 批 C-1 项）。

## Global Constraints

- 测试命令（全程用这个；测试 bundle 名是 `HummingbirdTests`，不是目录名）：
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Hummingbird.xcodeproj -scheme Hummingbird -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" test`
  定向跑加 `-only-testing:HummingbirdTests/<类名>/<方法名>`。
- macOS 13+（deploymentTarget 13.0）；新增 API 不得越过。
- 文案一律中英双语（`NSLocalizedString` + Localizable 补英文）。
- 不改既有钉测期望——除非任务内明确标注「有意行为变更」（本计划仅 Task 5 车道几何挪移一处）。
- 逐任务提交；Task 5 完成后全量连续两次全绿才算批完。
- 播放时序断言用推进性轮询 + 截止时间，不写固定睡眠；落点断言避开精确边界值。
- 坐标系钉定：`EditOverlay.rect` 归一化 **左上原点**（y 向下，剪映/视频叠加语义）；
  CoreGraphics 绘制在 `OverlayCanvasRenderer` 内统一翻转到 CG 坐标，翻转只写一次。
- 元素时间恒为**成品轴**秒（与播放头/时间线同一轴），映射归 `EditDocument` 既有函数管。

## Review Focus

1. **导出直通路径漏叠层**：`appendVideoFrame` 零变换时走 `outputBuffer = sourceBuffer`
   直通支，不经过渲染——叠层会被静默吞掉。→ 期望：有叠层时强制走渲染支。
   钉测：恒等变换文档 + 叠层 → 帧像素探针见叠层色（Task 4）。
2. **预览信箱映射**：`AVPlayerView.videoGravity = .resizeAspect` 下视频内容矩形 ≠
   视图矩形（宽高比不符时有黑边）。归一化 rect 若按视图矩形映射会错位。
   → 期望：按视频内容矩形（aspectFit 居中）映射。钉测：`overlayContentRect` 纯函数
   （Task 3）。
3. **成品轴时间语义**：定格/倒放占位改变输出轴；元素若被误按源轴解释会错位。
   → 期望：元素窗口按输出轴落位，与定格窗共存正确。钉测：含定格段文档 + 叠层
   → 导出帧探针在定格输出窗内见叠层（Task 4）。
4. **旧草稿/未知种类兼容**：旧草稿无 `overlays` 键 → 空（零迁移）；新草稿含
   未知 kind（未来版本写的）→ **只丢该元素**，不炸整文档。
   钉测：decode 兜底 + 逐元素跳过（Task 1）。
5. **车道几何挪移波及既有命中/绘制**：叠层车道占走视频带上缘 16pt，缩放块/接缝
   把手/关键帧的命中区与绘制区全部下移——既有几何钉测可能按旧坐标断言。
   → 有意行为变更：失败几何钉测在本任务内逐条更新并注明；非几何失败必须查明。

---

### Task 1: EditOverlay 模型 + 草稿格式 + validate + 模型镜像

**Files:**
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（`EditOverlay` 结构 + `EditDocument.overlays` 字段 + Codable + validate）
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（`ZoomEditorModel` 镜像字段 + 闸）
- Test: `ScreenRecorderTests/`（新建 `OverlayModelTests.swift`）

**Interfaces:**
- Produces:
  - `struct EditOverlay: Codable, Equatable, Identifiable`：
    `var id: String`（UUID 字符串，validate 不改）、`var kind: Kind`（`enum Kind: String, Codable { case box }`——C-2 起增 case）、
    `var start: TimeInterval`、`var end: TimeInterval`（成品轴，半开 [start, end)）、
    `var rect: CGRect`（归一化 0…1，左上原点）、`var fillHex: String`（#RRGGBB）、`var opacity: Double`（0…1）；
    `init(id: String = UUID().uuidString, kind: .box, start:, end:, rect:, fillHex: "#FF3B30", opacity: 0.5)`；
    `static func validate(_ overlays: [EditOverlay], duration: TimeInterval) -> [EditOverlay]`
  - `EditDocument.overlays: [EditOverlay]`（Codable 键 `overlays`；缺省 `[]`；validate 内经 outputDuration 校验）
  - `ZoomEditorModel.overlays: [EditOverlay]`、`ZoomEditorModel.selectedOverlayID: String?`（均 @Published）
  - `func setOverlayTimeRange(id: String, start: TimeInterval, end: TimeInterval)`（闸内 validate + 钳制）
  - `func removeOverlay(id: String)`（顺带清 selectedOverlayID）
  - `func addOverlayForTesting(_ overlay: EditOverlay)`（闸入口；C-2 换真创建 API 时删除）

- [ ] **Step 1: 写失败测试**（`OverlayModelTests.swift`）

```swift
// testValidateClampsTimesAndRect: duration=10；元素 [8, 20) → 钳 [8,10)；
// rect 分量越界钳 0…1；width/height ≤ 0 丢弃；opacity 越界钳 0…1。
// testValidateDropsTooShortAndDedupesIDs: 时长 < 0.05 丢弃；重复 id 保留先者。
// testDecodeOldDraftWithoutOverlaysKey: 旧文档 JSON 无 overlays 键 → overlays == []（整文档可解码）。
// testDecodeSkipsUnknownKindKeepsRest: 手写 JSON 数组含一个 kind:"text"（未知）+ 一个 kind:"box"
//   → 解码后仅剩 box 元素，文档不抛错。
// testSetOverlayTimeRangeClampsAndValidate（@MainActor）: 两片段文档；
//   setOverlayTimeRange(id:, start: 999, end: 1005) → 被钳到输出时长内经 validate。
// testRemoveOverlayClearsSelection（@MainActor）: selectedOverlayID 指向被删元素 → 置 nil。
```

- [ ] **Step 2: 跑定向确认失败**（`EditOverlay` 不存在编译失败即预期）

- [ ] **Step 3: 实现模型 + Codable + validate**

- `EditOverlay` 放 `EditTransition`（:246 附近）后；手写 Codable，逐字段 `decodeIfPresent`
  兜默认（init 缺省值）——**kind 未知字符串让 init(from:) 抛错**，跳元素逻辑在
  `EditDocument.init(from:)` 侧：`nestedUnkeyedContainer` 逐元素 `try? decode` 跳过失败项。
- `EditDocument` 加字段/CodingKeys/init/encode（镜像 `voiceover` 字段的既有写法；
  validate 在 `EditDocument.validate` 尾部加
  `document.overlays = EditOverlay.validate(document.overlays, duration: document.outputDuration)`）。
- 模型镜像三处赋值点（`grep -n "mediaSources = document.mediaSources" ZoomEditorWindow.swift`
  定位 load :719/:758、undo/redo 恢复 :2362 附近；applyEdit 模式镜像 :2208-2217）各自补
  `overlays = validated.overlays` / `document.overlays`；`currentDocument()`（:2241）补字段；
  新 `applyOverlayEdit(_ edit: (inout [EditOverlay]) -> Void)` 完整复刻 applyEdit 纪律
  （快照 → 修改 → validate → 去重闸 → 落库 → 草稿存盘）。
- `hasEdits` **不含** overlays（导出命名/行为不变；有意，注明注释）。

- [ ] **Step 4: 定向绿 + 全量绿**

- [ ] **Step 5: Commit**

```bash
git add -A ScreenRecorder ScreenRecorderTests
git commit -m "feat: EditOverlay 叠层元素模型 + 草稿格式扩展 + validate + 编辑器镜像字段（C-1 基建）"
```

---

### Task 2: OverlayCanvasRenderer 纯函数画布渲染器

**Files:**
- Create: `ScreenRecorder/Sources/Core/OverlayCanvasRenderer.swift`
- Test: `ScreenRecorderTests/OverlayCanvasRendererTests.swift`（新建）

**Interfaces:**
- Consumes: `EditOverlay`（Task 1）
- Produces:
  - `enum OverlayCanvasRenderer`：
    - `static func cgImage(for overlays: [EditOverlay], at outputTime: TimeInterval,
      canvasSize: CGSize) -> CGImage?`（活跃元素 `start ≤ t < end` 按**数组顺序**绘制 =
      z 序；无活跃元素 → nil；透明底）
    - `nonisolated static func canvasRect(for normalized: CGRect,
      canvasSize: CGSize) -> CGRect`（归一化左上原点 → CG 左下原点翻转映射；纯函数）

- [ ] **Step 1: 写失败测试**（像素探针：读 CGImage buffer 逐像素断言）

```swift
// testCanvasRectFlipsYOrigin: normalized {0,0,0.5,0.5} → canvasRect.minY == canvasSize.height/2
//   （CG 坐标：归一化左上四分位 = CG 上部 → minY 在下半）。宽高按归一化比例缩放。
// testRendererDrawsActiveElementAtNormalizedPosition: 画布 100×100；
//   元素 rect {0.5,0,0.5,1}（右半）[0,10]，t=5 → 像素 (75,50) 不透明且 RGB == fillHex 色；
//   像素 (25,50) alpha == 0。
// testRendererReturnsNilOutsideTimeWindow: 同元素 t=11 → nil。
// testRendererZOrderIsArrayOrder: 两个重叠元素不同色 → 重叠中心像素 = 数组后者颜色。
```

- [ ] **Step 2: 确认失败 → Step 3: 实现**

CGContext（sRGB，透明底）逐元素：`canvasRect` 映射 → setFill(hex 转 RGB，opacity) → fill；
hex 解析失败回退不画该元素（记 NSLog，不炸）。字体/描边等扩展位留给 C-2，本批不做。

- [ ] **Step 4: 定向绿 → Step 5: Commit**

```bash
git add ScreenRecorder/Sources/Core/OverlayCanvasRenderer.swift ScreenRecorderTests/OverlayCanvasRendererTests.swift
git commit -m "feat: OverlayCanvasRenderer 纯函数画布渲染器（预览/导出共用真源；归一化左上原点）"
```

---

### Task 3: 预览叠层视图（内容矩形映射 + 模型订阅重绘）

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（`PlayerPreviewContainerView` 加顶层叠层视图；新 `PreviewOverlayView`；`overlayContentRect` 纯函数）
- Test: `ScreenRecorderTests/`（叠层几何归入 `OverlayModelTests.swift` 或既有预览测试类，grep `PlayerPreview\|previewComposition` 定位既有 @MainActor 模型测试类）

**Interfaces:**
- Consumes: `OverlayCanvasRenderer`（Task 2）、`ZoomEditorModel.overlays/playhead`（Task 1）
- Produces:
  - `nonisolated static func overlayContentRect(viewSize: CGSize, videoSize: CGSize) -> CGRect`
    （aspectFit 居中于视图；videoSize 零/无效 → 返回视图全幅）——放 `PreviewOverlayView` 上
  - `PreviewOverlayView: NSView`（`hitTest` 返回 nil 鼠标穿透；weak model + objectWillChange
    订阅重绘，镜像 `ZoomTimelineCanvas.observeModel` 既有纪律）；
    `PlayerPreviewContainerView` 第三层子视图（playerView → 倒放帧 overlayView → 本视图）

- [ ] **Step 1: 写失败测试**

```swift
// testOverlayContentRectLetterboxesPillarbox: viewSize 200×100、videoSize 100×100
//   → contentRect {{50, 0}, {100, 100}}（左右黑边）。
// testOverlayContentRectFallsBackToViewBounds: videoSize .zero → == viewBounds。
// testOverlayContentRectInvalidVideoSizeIgnores: videoSize 宽或高 ≤ 0 → 回退全幅。
```

- [ ] **Step 2: 确认失败 → Step 3: 实现**

- `overlayContentRect`：aspectFit 公式（镜像 `ZoomTimelineGeometry.aspectFitRect` 语义，
  但输入输出为 CGSize/CGRect——不改动既有函数）。
- `PreviewOverlayView.draw(_:)`：contentRect = provider() 闭包（容器注入
  `{ [weak container] in container?.playerView.player?.currentItem?.presentationSize ?? .zero }`，
  返回零时回退视图全幅）→ `OverlayCanvasRenderer.cgImage(for: model.overlays,
  at: model.playhead, canvasSize: contentRect 尺寸)` → 非空则 `NSImage.draw(in: contentRect)`。
- `PlayerPreviewContainerView` init 加第三子视图（约束同既有两支）；`PlayerPreview`
  representable 的 makeNSView/updateNSView 把 model 挂到叠层视图（容器已重建即重挂，
  镜像 previewOverlayHandler 既有去重纪律）。

- [ ] **Step 4: 定向绿 + 全量绿 → Step 5: Commit**

```bash
git add -A ScreenRecorder ScreenRecorderTests
git commit -m "feat: 预览叠层视图（AVPlayerView 顶层 + 信箱内容矩形映射 + 模型订阅重绘）"
```

---

### Task 4: 导出逐帧叠层合成（三处收尾点 + 直通支闸）

**Files:**
- Modify: `ScreenRecorder/Sources/Core/OfflineZoomRenderer.swift`（`render` 加 `overlays` 参数；三处 `context.render(image, to:)` 前合成叠层；直通支条件加闸）
- Modify: `ScreenRecorder/Sources/Core/RecordingListViewModel.swift:590`（`renderZoom` 加参数透传）
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（`export()` :2148 传 `document.overlays`）
- Test: `ScreenRecorderTests/`（导出探针既有测试类，grep `renderZoom\|OfflineZoomRenderer.render` 所在测试文件找端到端夹具风格）

**Interfaces:**
- Consumes: `OverlayCanvasRenderer`（Task 2）、`EditOverlay`（Task 1）
- Produces: `OfflineZoomRenderer.render(..., overlays: [EditOverlay] = [], ...)`、
  `renderZoom(..., overlays: [EditOverlay] = [], ...)`——默认值保证既有调用零改动

- [ ] **Step 1: 写失败端到端探针测试**

```swift
// testExportCompositesOverlayAtOutputWindow: 单源 10s 恒等变换文档 + 红色 box
//   rect {0.5,0,0.5,1} 窗口 [1,2) → render → 读 t=1.5 帧：右半中心像素红、左半不是。
// testExportOverlayOverFreezeWindowUsesOutputAxis: 文档 [0,1) + 定格[1,1.5) + [1,4)
//   （既有定格夹具风格）+ box 窗口 [1.1, 1.4) → t=1.25（定格输出窗内）帧见叠层。
// testExportDirectThroughPathCompositesOverlay: 恒等变换 + 无 adjust + normal 混合
//   + 叠层（直通支条件全真）→ 帧探针见叠层（Review Focus 1）。
// testExportOverlayOutsideWindowLeavesFrameUnchanged: box 窗口 [1,2)，探针 t=3 帧
//   无叠层色像素。
```

- [ ] **Step 2: 确认失败 → Step 3: 实现**

- `render` 签名加 `overlays: [EditOverlay] = []`；体内 `let overlaysToRender = EditOverlay.validate(overlays, duration: 输出时长)`（空数组零开销）。
- 帧级 helper `overlayImage(at outputTime:) -> CIImage?`：非空叠层 →
  `OverlayCanvasRenderer.cgImage(..., canvasSize: 输出画布尺寸)` → `CIImage(cgImage:)`。
- 三处 `context.render(image, to: rendered)`（合成静帧支 ~:1624、appendVideoFrame 渲染支
  ~:1675、转场合成支 ~:1750 附近）各自在 render 前
  `if let overlay = overlayImage(at: frame.outputTime) { image = overlay.composited(over: image) }`
  ——转场支在黑场/溶解合成**之后**（叠层压在转场上，与预览层级一致）。
- 直通支条件 `total == .identity && !hasFrameTransform && !hasAdjust && blendMode == .normal`
  追加 `&& overlaysToRender.isEmpty`。
- `renderZoom` / `export()` 各加一行透传。

- [ ] **Step 4: 定向绿 + 全量绿 → Step 5: Commit**

```bash
git add -A ScreenRecorder ScreenRecorderTests ScreenRecorder/Sources
git commit -m "feat: 导出逐帧叠层合成（三处收尾点 + 直通支闸；预览/导出同一渲染真源）"
```

---

### Task 5: 时间线叠层车道（几何挪移 + 绘制 + 选择/拖动/删除）

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomTimelineStrip.swift`（几何常量 + `overlayLaneRect`/`videoBandRect` + draw 车道与块 + mouseDown 命中/选择 + DragSession 新 kind + ⌫ 删除）
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（如删除走菜单/键盘路由所需的最小接线）
- Modify: `ScreenRecorder/Sources/**/*.strings`（双语）
- Test: `ScreenRecorderTests/`（几何/hit 纯函数 + @MainActor 模型闸测试）

**Interfaces:**
- Consumes: Task 1 全部（overlays/selectedOverlayID/setOverlayTimeRange/removeOverlay/
  addOverlayForTesting）、`ZoomTimelineGeometry.timeToX/xToTime/magnetSnap`、
  `ZoomTimelineCanvas.DragSession` 既有模式
- Produces（均在 `ZoomTimelineGeometry`）:
  - `static let overlayLaneHeight: CGFloat = 16`
  - `nonisolated static func overlayLaneRect(height: CGFloat, width: CGFloat) -> CGRect`
    （y 向上：`minY = height - rulerHeight - overlayLaneHeight`，紧贴 ruler 下缘）
  - `nonisolated static func videoBandRect(height: CGFloat, width: CGFloat) -> CGRect`
    （既有视频带让出叠层车道：top 下移 overlayLaneHeight，bottom 仍 audioLaneHeight）
  - `nonisolated static func overlayHit(x: CGFloat, laneRect: CGRect,
    overlays: [(id: String, start: TimeInterval, end: TimeInterval)],
    pxPerSec: CGFloat, offset: TimeInterval) -> String?`
    （x→时间→落窗元素；重叠取**数组后者** = z 顶；无 → nil）
- 有意行为变更：视频带几何整体下移 16pt——既有几何钉测按旧坐标失败者在本任务内
  逐条更新并在测试注释标明「叠层车道挪移」；非几何失败必须查明不得盲改。

- [ ] **Step 1: 写几何/hit 失败测试**

```swift
// testOverlayLaneRectSitsUnderRuler: height=100 → laneRect {0, 100-20-16, w, 16}；与 videoBandRect 不相交、并集 == 旧视频带 ∪ 车道。
// testVideoBandRectShrinksByLane: band.top 相比旧值（height - rulerHeight）下移 16。
// testOverlayHitInsideAndOutside: 块内 x → id；块外 → nil。
// testOverlayHitOverlappingTakesLaterArrayIndex: 两元素时间重叠 → 后者 id。
```

- [ ] **Step 2: 确认失败 → Step 3: 实现几何 + 绘制**

- draw：车道背景（比视频带再淡一档）+ 叠层块（元素 `timeToX` ×2 得块宽；选中 0.55 /
  未选 0.3，镜像既有段块透明度纪律）+ 块内 kind 本地名（「标注框」/"Box"——过窄截断）。
- 视频带/接缝/关键帧绘制区坐标从硬编码 `bounds.height - rulerHeight` 换
  `videoBandRect(...)`（逐处替换，逐项对齐既有视觉）。

- [ ] **Step 4: 写交互失败测试（@MainActor 模型闸 + 画布拖拽提交）**

```swift
// testSelectOverlayViaHitThenDelete（模型层）: selectedOverlayID 置位 → removeOverlay → overlays 空且选择清。
// testOverlayDragCommitPreservesLength: 画布拖拽会话提交（镜像既有 seam 拖拽测试风格）
//   → setOverlayTimeRange 收到等长新窗、经 validate。
```

- [ ] **Step 5: 实现交互**

- mouseDown：y ∈ overlayLaneRect → `overlayHit` → `model.selectedOverlayID = hit`
  （nil 命中 = 取消选择）；否则落既有视频带逻辑。
- DragSession.Kind 加 `case overlayMove(id: String, grabOffset: TimeInterval,
  originalStart: TimeInterval, originalEnd: TimeInterval)`；mouseDragged 算
  `cursorTime - grabOffset` 过 `magnetSnap`，draw 预览（未提交位移画在拖拽位）；
  mouseUp 经 `setOverlayTimeRange(id:start:end:)` 提交。
- ⌫（canvas `keyDown`，需 `acceptsFirstResponder` + becomeFirstResponder 路径——
  镜像既有键盘处理点，grep `keyDown` 定位；无既有路由则 `performKeyEquivalent` 最小接线）
  有选中叠层 → `removeOverlay`。

- [ ] **Step 6: 双语 → Step 7: 定向绿 + 全量连续两次绿 → Step 8: Commit**

```bash
git add -A ScreenRecorder ScreenRecorderTests
git commit -m "feat: 时间线叠层车道（几何挪移 + 绘制 + 选择/拖动/删除；有意行为变更：视频带下移 16pt）"
```

---

## 批次收尾（Task 5 之后）

- [ ] 全量连续两次 0 失败（记录数字）
- [ ] 快照自查：预览叠层（含定格窗共存）+ 时间线叠层车道各一张
- [ ] 派范围复审（重点：Review Focus 五项 + 车道几何挪移的既有钉测更新逐条清单）
- [ ] 复审通过后按既有授权合并/推送前向用户汇报
