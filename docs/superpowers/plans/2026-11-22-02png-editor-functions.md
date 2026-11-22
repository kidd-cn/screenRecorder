# 02.png 编辑器功能复刻 A+B 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把 02.png 里正在使用的剪辑功能做活——检查器画面面板逐行到剪映手感（步进器/等比分轴/变换关键帧/混合），时间线工具栏 10 个占位图标做活（镜像/旋转90°/变速/定格/倒放/复制/导出片段/配音/缩放±/⋮菜单）。

**Architecture:** 先纯模型层（EditDocument/EditClip/EditKeyframe/EditTransform 扩展 + 波纹统一助手，全部钉测），再渲染两路径（导出 CI + 离线音频；预览走 SwiftUI 近似 + 倒放/定格段帧驱动时钟），最后 UI（检查器行重构、工具栏激活、时间线倒放/定格可视）。预览口径：所见即所得的近似（导出 CI 权威）。

**Tech Stack:** Swift / SwiftUI / AppKit（手建窗族）、AVFoundation（AVAssetReader/Writer、AVAudioEngine 离线渲染、AVAssetImageGenerator）、CoreImage。无新依赖。

**Spec:** `docs/superpowers/specs/2026-11-22-02png-editor-functions-design.md`（随计划同行，executor 须先读）。

## Global Constraints

- **逐字段携带（两次前科）**：`ZoomEditorModel` 五处面必须携带全部文档字段——`clipsDocument`（ZoomEditorWindow.swift:362）、`currentDocument()`（:825）、`applyEdit` 落库 unpack（:795-802）、`applyDocument`（:832-846）、`loadMediaInfo` unpack（:296-301）。EditDocument 内部三个构造点同理：`validate`（EditDocument.swift:271）、`removingOutputRange`（:376）、`movingSeam`（:463）。新增字段漏一处 = 该字段编辑互相抹除。
- **向后兼容**：旧草稿 decode 不得失败——新字段一律 `decodeIfPresent` + 默认值（EditTransform/EditClip/EditKeyframe 因此改手写 Codable 或可选属性；EditDocument 沿用既有手写 Codable）。
- **clips 数量变化后 `clampSelections()`**（ZoomEditorWindow.swift:320）；Binding get 防御。
- 时间线钳制基准 = `timelineDuration`（成品轴），不得用源时长。
- 测试基线 625 全绿；每项引擎工作带钉测；测试模块 `HummingbirdTests`，`@testable import Hummingbird`。
- 构建/测试命令：`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Hummingbird.xcodeproj -scheme Hummingbird -configuration Debug -derivedDataPath .build build`；单测加 `-only-testing:HummingbirdTests/<Class>/<method>`。**新增文件后先 `xcodegen generate`**（xcodeproj gitignored，project.yml 目录 glob 供源）。
- 反目标：不搞假活——每个图标要么真功能、要么置灰 + 悬停注明；UI 文案中文，悬停 `.help()` 全覆盖。
- 渲染纪律：裁掉区间样本逐个跳过（firstKeptSample 模式）；离线渲染无丢帧（waitForInputReady）；坐标非翻转（y=0 底部）。

## Review Focus（规格暗示但无任务测试覆盖、最易咬人的五类输入）

1. **字段携带漏点**——新增 blendMode/voiceover/scaleY/flipH/frozen/reversed/关键帧新属性在任一携带点缺席 → 下一次无关编辑静默抹空。钉测：Task 4 `testModelRoundtripCarriesAllNewFieldsThroughUnrelatedEdit`。
2. **旧草稿（v5，无新键）decode**——加载既有草稿不得失败、默认值正确。钉测：Task 1/2/3/4 各自的 `test...DraftDecodesWithout...`。
3. **边界空转**——空 clips 上 freeze/倒放/复制/导出片段、播放头 0 处 freeze、删除全部片段后 outputDuration=0：必须无操作不崩。钉测：Task 10 `testEditOpsNoOpOnEmptyDocument`。
4. **自动落帧去重**——拖滑杆连续 tick 在同一播放头 upsert 同一帧（不逐 tick 造帧）。钉测：Task 9 `testAutoKeyframeUpsertsSameFrameAtSamePlayhead`。
5. **静音窗口音频时长**——含 frozen/reversed 段时导出音频总帧数必须恰等于成片 outputDuration（不得塌缩空洞）。钉测：Task 8 `testPitchAudioSilenceWindowsPreserveOutputDuration`。

---

### Task 1: EditTransform——scaleY + flipH + 手写 Codable

**Files:**
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（EditTransform，:37-64）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`

**Interfaces:**
- Produces: `EditTransform.scaleY: Double?`（nil = 等比）、`EditTransform.flipH: Bool`；`validated` 携带两新字段（scaleY 钳 0.1…4）；`isIdentity` 含 scaleY/flipH。后续任务（6/9/13）依赖。

- [ ] **Step 1: 写失败测试**（加到 EditDocumentTests）

```swift
func testTransformScaleYFlipValidateAndCodable() throws {
    var t = EditTransform(); t.scale = 2; t.scaleY = 0.5; t.flipH = true
    let v = t.validated
    XCTAssertEqual(v.scaleY ?? 0, 0.5, accuracy: 1e-9)
    XCTAssertTrue(v.flipH)
    XCTAssertFalse(v.isIdentity)
    // 旧草稿（无 scaleY/flipH 键）decode 不失败
    let legacy = #"{"scale":1.5,"offsetX":0.1,"offsetY":0,"rotationDegrees":0,"cornerRadius":0}"#
    let decoded = try JSONDecoder().decode(EditTransform.self, from: Data(legacy.utf8))
    XCTAssertNil(decoded.scaleY); XCTAssertFalse(decoded.flipH)
    // roundtrip 保留
    let data = try JSONEncoder().encode(v)
    let back = try JSONDecoder().decode(EditTransform.self, from: data)
    XCTAssertEqual(back, v)
    // scaleY 钳 0.1…4
    var wild = EditTransform(); wild.scaleY = 99
    XCTAssertEqual(wild.validated.scaleY ?? 0, 4, accuracy: 1e-9)
}
```

- [ ] **Step 2: 跑测确认失败**：`... -only-testing:HummingbirdTests/EditDocumentTests/testTransformScaleYFlipValidateAndCodable` → FAIL（属性不存在）
- [ ] **Step 3: 实现**——EditTransform 加 `var scaleY: Double?`、`var flipH: Bool = false`；改**手写 Codable**（`decodeIfPresent` —— synthesized 会因旧草稿缺键解码失败）；`validated` 用成员逐一构造携带 scaleY（钳 0.1…4）/flipH；`isIdentity` 追加 `scaleY == nil && !flipH` 口径（scaleY 非 nil 即视为非 identity）。
- [ ] **Step 4: 跑测通过**（同命令 → PASS），并跑全类确认无回归
- [ ] **Step 5: Commit** `git commit -m "feat: EditTransform 增 scaleY 非等比缩放 + flipH 水平翻转（手写 Codable 向后兼容）"`

### Task 2: EditKeyframe——多属性泛化

**Files:**
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（EditKeyframe，:109-153）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`

**Interfaces:**
- Produces: `EditKeyframe.Property`（enum: volume/scale/scaleY/offsetX/offsetY/rotationDegrees/cornerRadius）、七个 `Double?` 属性、`EditKeyframe.value(of:atOutputTime:keyframes:) -> Double?`、`EditKeyframe.clamp(_:for:) -> Double`；既有 `volume(atOutputTime:keyframes:)` 委托保留（sourceGain/renderPitchPreservedAudio 调用方不动）。

- [ ] **Step 1: 写失败测试**

```swift
func testKeyframeMultiPropertyValidateAndInterpolation() {
    let frames = EditKeyframe.validate([
        EditKeyframe(outputTime: 2),                          // 全 nil → 丢
        EditKeyframe(outputTime: 1, scale: 9),                // 钳 4
        EditKeyframe(outputTime: 0, volume: 0.2),
        EditKeyframe(outputTime: 0.5, rotationDegrees: 200),  // 钳 180
    ])
    XCTAssertEqual(frames.count, 3)
    XCTAssertEqual(frames[1].rotationDegrees ?? 0, 180, accuracy: 1e-9) // validate 升序——[t0 音量帧, t0.5 旋转帧, t1 scale 帧]
    // volume 仅 0 处一帧 → 首帧前/后取首帧值
    XCTAssertEqual(EditKeyframe.value(of: .volume, atOutputTime: 0.5, keyframes: frames) ?? 0,
                   0.2, accuracy: 1e-9)
    // scale 仅 1s 处一帧 → t=2 取末帧
    XCTAssertEqual(EditKeyframe.value(of: .scale, atOutputTime: 2, keyframes: frames) ?? 0,
                   4, accuracy: 1e-9)
    // 无 scaleY 帧 → nil
    XCTAssertNil(EditKeyframe.value(of: .scaleY, atOutputTime: 0.5, keyframes: frames))
}
func testKeyframeLegacyVolumeJSONDecodes() throws {
    let legacy = #"[{"outputTime":1.0,"volume":0.5}]"#
    let frames = try JSONDecoder().decode([EditKeyframe].self, from: Data(legacy.utf8))
    XCTAssertEqual(frames.first?.volume ?? 0, 0.5, accuracy: 1e-9)
    XCTAssertNil(frames.first?.scale)
}
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**——`volume: Double` → `Double?`（可选属性 synthesized Codable 自动 decodeIfPresent/encodeIfPresent，成员逐一 init 现有调用点 `EditKeyframe(outputTime:volume:)` 兼容）；新增六属性；`validate`：逐属性钳（volume 0…1 / scale、scaleY 0.1…4 / offset ±1 / rotation ±180 / corner 0…0.5），**至少一属性非 nil 否则丢帧**，排序去重逻辑不变；`value(of:atOutputTime:keyframes:)` = 现插值算法按属性泛化（缺属性帧不参与该属性；空集/无该属性 → nil）。
- [ ] **Step 4: 跑测通过** + 全类回归（`sourceGain`/4c-2 既有音量钉测必须全绿）
- [ ] **Step 5: Commit** `feat: EditKeyframe 泛化多属性（变换关键帧地基），音量口径不变`

### Task 3: EditClip——frozenDuration + reversed + 映射扩展

**Files:**
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（EditClip :6-22；映射函数 :286-311；`validate` :250-275）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`

**Interfaces:**
- Produces: `EditClip.frozenDuration: TimeInterval?`（非 nil = 定格段：sourceStart = 冻结源时刻，sourceEnd == sourceStart）、`EditClip.reversed: Bool`、`displayDuration` 含定格、`EditDocument.mutedOutputWindows() -> [(start: TimeInterval, end: TimeInterval)]`（frozen ∪ reversed 的输出区间，音频静音口径）、`EditDocument.sourceOwner(_ s: TimeInterval) -> EditClip?`（首个认领该源时间的 clip；frozen 不认领任何区间）。映射真源扩展：`sourceTime(forOutputTime:)` 在 reversed 段返回镜像源时间、frozen 段返回 clip.sourceStart；`outputTime(forSourceTime:)` 对应反演。

- [ ] **Step 1: 写失败测试**

```swift
func testFrozenAndReversedClipsMappingAndValidate() {
    // clips: [0,1) 原速 + frozen@1 (0.5s) + [1,2) reversed 原速 → 成片 2.5s
    let document = EditDocument.validate(EditDocument(
        clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5),
                EditClip(sourceStart: 1, sourceEnd: 2, reversed: true)],
        zoomSegments: []))
    XCTAssertEqual(document.outputDuration, 2.5, accuracy: 1e-9)
    // frozen 段：输出 [1, 1.5) → 源恒 1
    XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 1.2)), 1, accuracy: 1e-9)
    // reversed 段：输出 1.5 → 源 2；输出 2.0 → 源 1.5（镜像）
    XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 1.5)), 2, accuracy: 1e-9)
    XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 2.0)), 1.5, accuracy: 1e-9)
    // 反演：源 1.75（reversed 段中点）→ 输出 1.75
    XCTAssertEqual(try XCTUnwrap(document.outputTime(forSourceTime: 1.75)), 1.75, accuracy: 1e-9)
    // 静音窗口 = [1, 1.5) ∪ [1.5, 2.5)
    XCTAssertEqual(document.mutedOutputWindows().count, 2)
    XCTAssertEqual(document.mutedOutputWindows().first?.start ?? 0, 1, accuracy: 1e-9)
    XCTAssertEqual(document.mutedOutputWindows().last?.end ?? 0, 2.5, accuracy: 1e-9)
    // validate：定格时长过小丢弃；frozen 段速度强制 1
    let dropped = EditDocument.validate(EditDocument(
        clips: [EditClip(sourceStart: 3, sourceEnd: 3, frozenDuration: 0.01)], zoomSegments: []))
    XCTAssertTrue(dropped.clips.isEmpty)
}
func testEditClipLegacyJSONDecodes() throws {
    let legacy = #"[{"sourceStart":0,"sourceEnd":5,"speed":1}]"#
    let clips = try JSONDecoder().decode([EditClip].self, from: Data(legacy.utf8))
    XCTAssertNil(clips[0].frozenDuration); XCTAssertFalse(clips[0].reversed)
}
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**——EditClip 加两字段 + `init(sourceStart:sourceEnd:speed:frozenDuration:reversed:)`（后两默认）；**手写 Codable**（decodeIfPresent）；`displayDuration = frozenDuration ?? (sourceEnd−sourceStart)/speed`；`validate`：frozen 段豁免源长下限闸、改验 `frozenDuration` 有限 ≥ `minimumClipSourceDuration`（否则丢弃）、强制 speed=1；三处映射按 Interfaces 口径改（frozen/reversed 分支）；`mutedOutputWindows()`、`sourceOwner(_:)` 纯函数。注意 `removingOutputRange`/`movingSeam` 内部构造 EditClip 的三处（:358/363/…）携带新字段（拆分保留段不可能是 frozen——frozen 段被删除区间命中时整体消亡，前/后段继承原 speed/reversed）。
- [ ] **Step 4: 跑测通过** + 全类回归
- [ ] **Step 5: Commit** `feat: EditClip 定格/倒放字段 + 成品↔源映射镜像/恒帧分支 + 静音窗口`

### Task 4: EditDocument——blendMode/voiceover 字段 + 携带面大清点 + 波纹删除保帧修复

**Files:**
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（EditDocument :162-235、validate、removingOutputRange、movingSeam）
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（五处携带面 + loadMediaInfo unpack）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`

**Interfaces:**
- Produces: `enum EditBlendMode: String, Codable, CaseIterable`（normal/screen/multiply/overlay/darken/lighten + `var label: String` 中文）、`struct EditVoiceover: Codable, Equatable { var fileName: String; var volume: Double }`（init 默认 volume 1，clamp 0…1 由 model 闸做）、`EditDocument.blendMode`、`EditDocument.voiceover: EditVoiceover?`。
- 修复既有 bug：`removingOutputRange` 关键帧平移处（EditDocument.swift:374）`EditKeyframe(outputTime:volume:)` 丢帧上其它属性——改为整帧保留只改 `outputTime`。

- [ ] **Step 1: 写失败测试**

```swift
func testModelRoundtripCarriesAllNewFieldsThroughUnrelatedEdit() {
    // model 级（ZoomEditorLogicTests 同款装配或 EditDocumentTests 既有 model 测试模式）：
    // 设 blendMode=.screen、voiceover、transform.scaleY、flipH、frozen clip、多属性关键帧
    // → 执行一次无关编辑（addSegment）→ 全部字段原样存活
}
func testRippleDeletePreservesKeyframePropertiesAndNewFields() {
    // 关键帧带 scale+offsetX；波纹删除中段 → 帧平移后 scale/offsetX 仍在（Task 2 修复口径）
    // 文档带 blendMode/voiceover → 删除后仍在
}
func testDraftV5DecodesWithoutNewFields() throws {
    // v5 草稿 JSON（无 blendMode/voiceover）→ decode 成功，blendMode == .normal，voiceover == nil
}
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**——EditDocument：CodingKeys + 手写 Codable decodeIfPresent + encode + init 参数（默认 .normal / nil）+ validate 透传 + **三处内部构造点携带**；removingOutputRange 关键帧平移改整帧保留；ZoomEditorWindow.swift：`clipsDocument`/`currentDocument()`/`applyEdit` unpack/`applyDocument`/`loadMediaInfo` 五处补 `blendMode`/`voiceover`（⚠️ 逐处 grep 核对，勿凭记忆）。
- [ ] **Step 4: 跑测通过** + EditDocumentTests + ZoomEditorLogicTests + OfflineZoomRendererTests 全类回归
- [ ] **Step 5: Commit** `feat: EditDocument 增混合模式/配音槽 + 携带面清点 + 波纹删除关键帧保帧修复`

### Task 5: 波纹统一——插入平移 + 裁剪/接缝平移助手

**Files:**
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（trimLeftAtPlayhead/trimRightAtPlayhead :631-654 改走统一面）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`

**Interfaces:**
- Produces:
  - `EditDocument.insertingClip(_ clip: EditClip, at index: Int) -> EditDocument`：插入 clip；插入点（新 clip 输出起点）右侧 keyframes `outputTime += clip.displayDuration`；transitions 接缝下标 ≥ index → +1（validate 收口越界）；validate 全文。
  - `EditDocument.keyframesShifted(after anchor: TimeInterval, by delta: TimeInterval) -> [EditKeyframe]`：`outputTime >= anchor` → `+delta` 后 validate（Task 4 整帧保留口径）。
  - `EditDocument.trimmedClip(at index: Int, sourceStart: TimeInterval, sourceEnd: TimeInterval) -> EditDocument`：裁剪统一面——旧输出区间 [outStart, outEnd)，新 [outStart, outStart + newDuration)；被裁掉的输出窗内关键帧丢弃、右侧 `−Δ` 平移；transitions 下标不变（clip 数不变）。
  - `movingSeam`（既有 :440-467）补关键帧语义：缝两侧源窗口变化的输出窗内关键帧丢弃、窗右侧按**被裁窗长**平移（同侧收缩/找回混合时以内容锚定为准——收缩窗长即右侧位移量；等速共享切点下「净 Δ」口径不成立）

- [ ] **Step 1: 写失败测试**

```swift
func testInsertingClipShiftsKeyframesAndReindexesTransitions() {
    // clips [0,1)+[2,3)；关键帧 @1.5、@0.5；缝 1 转场
    let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                                    EditClip(sourceStart: 2, sourceEnd: 3)],
                            zoomSegments: [], keyframes: [
        EditKeyframe(outputTime: 0.5, volume: 0.2), EditKeyframe(outputTime: 1.5, volume: 0.8)])
    let withTransition = base.insertingClip(EditClip(sourceStart: 1, sourceEnd: 2), at: 1)
    // 在缝 1（输出 1.0）后插入 1s：右侧帧 @1.5 → 2.5；@0.5 不动；转场缝 1 → 2
    XCTAssertEqual(withTransition.keyframes.last?.outputTime ?? 0, 2.5, accuracy: 1e-9)
    XCTAssertEqual(withTransition.keyframes.first?.outputTime ?? 0, 0.5, accuracy: 1e-9)
    XCTAssertEqual(withTransition.transitions[2]?.kind, .black)
}
func testTrimmedClipDropsAndShiftsKeyframes() {
    // 单 clip [0,10)；trim 到 [2,10)：被裁输出窗 [0,2) 内帧丢、右侧 −2
    let base = EditDocument.initial(duration: 10, keyframes: [
        EditKeyframe(outputTime: 1, volume: 0.1), EditKeyframe(outputTime: 5, volume: 0.9)])
    let trimmed = base.trimmedClip(at: 0, sourceStart: 2, sourceEnd: 10)
    XCTAssertEqual(trimmed.clips[0].sourceStart, 2, accuracy: 1e-9)
    XCTAssertEqual(trimmed.keyframes.count, 1)
    XCTAssertEqual(trimmed.keyframes[0].outputTime, 3, accuracy: 1e-9)
    XCTAssertEqual(trimmed.keyframes[0].volume ?? 0, 0.9, accuracy: 1e-9)
}
func testMovingSeamShiftsKeyframes() {
    // clips [0,5)+[5,10)，缝 1 左移到源 3（输出窗 [3,5) 被裁）→ 右侧帧 −2
    let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 5),
                                    EditClip(sourceStart: 5, sourceEnd: 10)],
                            zoomSegments: [], keyframes: [
        EditKeyframe(outputTime: 4, volume: 0.1), EditKeyframe(outputTime: 7, volume: 0.9)])
    let moved = try! XCTUnwrap(base.movingSeam(at: 1, toSourceTime: 3))
    XCTAssertEqual(moved.keyframes.count, 1)                       // @4 落入被裁窗 → 丢
    XCTAssertEqual(moved.keyframes[0].outputTime, 5, accuracy: 1e-9) // @7 → 5
}
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**（算法）：`insertingClip` = clips.insert + `keyframesShifted(after: 插入点输出时间, by: clip.displayDuration)` + transitions 重排 + validate；`trimmedClip` = 改 clip 源区间 + 删窗内帧 + `keyframesShifted(after: outStart + newDuration, by: −Δ)` + validate；`movingSeam` = 现逻辑后追加：净 `Δ = 新 outputDuration − 旧 outputDuration`，删除窗 = 缝两侧被裁输出窗（左 `[b−oldLeftTail/speed, b)`，右 `[b, b+oldRightHead/speed)`，只取实际收缩侧），窗内帧丢、窗右 `keyframesShifted`。model 的 trimLeft/trimRight 改调 `trimmedClip`。
- [ ] **Step 4: 跑测通过** + 全类回归
- [ ] **Step 5: Commit** `feat: 波纹统一——插入/裁剪/接缝移动关键帧平移助手，trim 不平移既有不一致收敛`

### Task 6: 导出渲染——scaleY/flipH/blend 进 applyingFrameTransform + effectiveTransform

**Files:**
- Modify: `ScreenRecorder/Sources/Core/OfflineZoomRenderer.swift`（applyingFrameTransform :522-553；render 签名 :778-784）
- Modify: `ScreenRecorder/Sources/Core/RecordingListViewModel.swift`（renderZoom 签名 :390-394）
- Modify: `ScreenRecorder/Sources/Core/EditDocument.swift`（加 `effectiveTransform(atOutputTime:)`）
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（export() :758-767 传 blendMode）
- Test: `ScreenRecorderTests/OfflineZoomRendererTests.swift`、`ScreenRecorderTests/EditDocumentTests.swift`

**Interfaces:**
- Produces: `EditDocument.effectiveTransform(atOutputTime:) -> EditTransform`（静态字段逐属性被关键帧插值覆盖；`validated` 收口）；`applyingFrameTransform(_ image: CIImage, transform: EditTransform, blend: EditBlendMode = .normal) -> CIImage`；`render(... blendMode: EditBlendMode = .normal ...)`；`renderZoom(... blendMode: EditBlendMode = .normal ...)`。

- [ ] **Step 1: 写失败测试**

```swift
// EditDocumentTests
func testEffectiveTransformOverridesPerProperty() { /* 静态 scale=1.5、关键帧 scale: 0→2；t=中点 → effective scale=1；offset 无帧 → 静态值 */ }
// OfflineZoomRendererTests（沿用该文件既有 CI 渲染/断言模式）
func testApplyingFrameTransformNonUniformFlipBlend() { /* scaleY 非 nil → 纵向独立缩放；flipH → 水平镜像（对非对称输入图断言像素/extent）；blend .multiply → 输出 != normal 输出 */ }
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**——applyingFrameTransform：`scaledBy(x: scale × (flipH ? −1 : 1), y: scaleY ?? scale)`；尾部合成按 blend 分派（normal = 现 `composited(over: black)` 不变；screen/multiply/overlay/darken/lighten → 对应 `CIBlendMode*` filter 对黑底）；render()/renderZoom() 签名与透传；render 逐帧处改 `applyingFrameTransform(image, transform: editDocument.effectiveTransform(atOutputTime: 输出PTS), blend: blendMode)`；export() 传 `document.blendMode`。
- [ ] **Step 4: 跑测通过** + 渲染测试类回归
- [ ] **Step 5: Commit** `feat: 导出渲染接入非等比/翻转/混合 + 变换关键帧逐属性覆盖`

### Task 7: 导出渲染——定格/倒放帧计划 + 渲染循环接入

**Files:**
- Modify: `ScreenRecorder/Sources/Core/OfflineZoomRenderer.swift`（render 循环 :953-1142）
- Test: `ScreenRecorderTests/OfflineZoomRendererTests.swift`

**Interfaces:**
- Produces:
  - `struct SynthFramePlanFrame: Equatable { let outputTime: TimeInterval; let sourceTime: TimeInterval }`
  - `static func synthesizedFramePlan(clips: [EditClip], framesPerSecond: Double) -> [SynthFramePlanFrame]`：纯函数——frozen 段（源恒 sourceStart）与 reversed 段（镜像映射）的输出区间按 `framesPerSecond` 节拍铺帧（`outputTime` 从段起点步进 1/fps 至段尾，含首不含尾），升序返回；无 frozen/reversed → 空。
  - `EditDocument.isSynthesizedSourceTime(_ s: TimeInterval) -> Bool`：`sourceOwner(s)` 是 reversed 段 → true（frozen 段退化区间不认领源时间，不在此列）。

- [ ] **Step 1: 写失败测试**

```swift
func testSynthesizedFramePlanFrozenAndReversed() {
    let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                 EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 1),
                 EditClip(sourceStart: 1, sourceEnd: 2, reversed: true)]
    let plan = OfflineZoomRenderer.synthesizedFramePlan(clips: clips, framesPerSecond: 10)
    // frozen：输出 [1,2) 10 帧，源恒 1；reversed：输出 [2,3) 10 帧，源 2→1 递减
    XCTAssertEqual(plan.count, 20)
    XCTAssertEqual(plan[0].outputTime, 1, accuracy: 1e-9)
    XCTAssertEqual(plan[0].sourceTime, 1, accuracy: 1e-9)
    XCTAssertEqual(plan[10].outputTime, 2, accuracy: 1e-9)
    XCTAssertEqual(plan[10].sourceTime, 2, accuracy: 1e-9)          // reversed 首帧
    XCTAssertLessThan(plan[19].sourceTime, 2)                        // reversed 末帧 < 2
    // 纯正常 clips → 空计划
    let plain = OfflineZoomRenderer.synthesizedFramePlan(
        clips: [EditClip(sourceStart: 0, sourceEnd: 5)], framesPerSecond: 10)
    XCTAssertTrue(plain.isEmpty)
}
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**——render() 内：`needsPitchPreservedAudio` 条件扩展 `|| clips.contains { $0.frozenDuration != nil || $0.reversed }`（音频走 Task 8 的静音口径离线渲染器）；帧率取 `videoTrack.load(.nominalFrameRate)`（回退 30）；循环前 `let plan = synthesizedFramePlan(...)` + `planCursor`；写每个 reader 样本（输出 PTS o）前先 flush `plan` 中 `outputTime < o` 的帧——每帧经 `crossfadeGenerator` 同款 `AVAssetImageGenerator`（新增常驻 generator，容差 1/60）取 `sourceTime` 帧 → `makeOutputBuffer` + CI（`effectiveTransform(atOutputTime:)` + blend 同 reader 帧路径）+ adaptor 追加；reader 样本 `isSynthesizedSourceTime(s)` → 丢弃不写。flush 逻辑写成局部函数 `flushSynthFrames(before:)`。
- [ ] **Step 4: 跑测通过** + 渲染类回归（含真实影片钉测如有）
- [ ] **Step 5: Commit** `feat: 导出定格/倒放——合成帧计划纯函数 + 渲染循环 flush/skip 接入`

### Task 8: 导出音频——静音窗口 + 配音混音

**Files:**
- Modify: `ScreenRecorder/Sources/Core/OfflineZoomRenderer.swift`（renderPitchPreservedAudio :210-299；muxBackgroundMusic :399-465）
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（export() 混音编排 :768-783）
- Test: `ScreenRecorderTests/OfflineZoomRendererTests.swift`

**Interfaces:**
- Produces:
  - renderPitchPreservedAudio 扩展：循环内 frozen 段（跳过现 `guard clipSourceFrames > 0.05` 早退）→ 追加 `frozenDuration × targetRate` 帧零；reversed 段 → 追加 `displayDuration × targetRate` 帧零（音频静音口径）；`blackGain`/keyframes/fades 逻辑对其窗口同样生效（零 × 增益仍零，顺序无所谓）。
  - `static func muxAudioTracks(editedURL: URL, tracks: [(url: URL, volume: Float, loop: Bool)], outputURL: URL) async throws`：通用版（loop = 循环铺满 / 一次直插）；`muxBackgroundMusic` 改为薄壳（`muxAudioTracks(tracks: [(musicURL, volume, true)])`，签名不变保测试）。

- [ ] **Step 1: 写失败测试**

```swift
func testPitchAudioSilenceWindowsPreserveOutputDuration() async throws {
    // 沿用 OfflineZoomRendererTests 既有真实影片 fixture 模式
    let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                 EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5),
                 EditClip(sourceStart: 1, sourceEnd: 2, reversed: true)]
    let result = try await OfflineZoomRenderer.renderPitchPreservedAudio(
        sourceURL: fixture, clips: clips, sourceVolume: 1, fadeIn: 0, fadeOut: 0)
    // 总帧数恰等于成片时长（空洞不塌缩）
    XCTAssertEqual(Double(result.frameCount) / result.sampleRate, 2.5, accuracy: 2.0 / result.sampleRate)
    // frozen/reversed 窗口内静音
    let midFrame = Int(2.0 * result.sampleRate) // reversed 窗中点（输出 2.0s）
    let window = result.samples[(midFrame * 2)..<(midFrame * 2 + 4410)]
    XCTAssertTrue(window.allSatisfy { abs($0) < 1e-4 })
}
func testMuxAudioTracksVoiceoverOnceThrough() async throws {
    // 既有 mux 测试模式：voiceover（loop=false，比成片短）→ 输出音轨时长 == 成片时长
    try await OfflineZoomRenderer.muxAudioTracks(
        editedURL: fixtureOutput, tracks: [(url: voiceoverFixture, volume: 1.0, loop: false)],
        outputURL: out)
    let duration = try await AVURLAsset(url: out).load(.duration).seconds
    XCTAssertEqual(duration, editedDuration, accuracy: 0.05)
}
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**（按 Interfaces；render() 侧零改动——needsPitchPreservedAudio 条件已在 Task 7 扩展）；export() 编排：tracks 数组 = [配乐(loop, volume)] + [配音(不 loop, volume)]，有则合一次 muxAudioTracks。
- [ ] **Step 4: 跑测通过** + 渲染类回归
- [ ] **Step 5: Commit** `feat: 导出音频静音窗口（定格/倒放）+ 通用多轨混音（配音接入）`

### Task 9: 模型——变换关键帧操作（自动落帧手感）+ 混合/旋转90°/翻转

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（ZoomEditorModel，变换区 :557-586 附近追加）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`（model 链路钉测既有模式：`testRippleDeleteKeepsTransformAndAdjust` 同款装配）

**Interfaces:**
- Produces（ZoomEditorModel）:
  - `func setTransformValue(_ property: EditKeyframe.Property, _ value: Double)`——自动落帧语义：该属性无任何关键帧 → 改 `transform` 静态字段；已有关键帧 → 播放头 ±1e-6 内有帧则改该帧属性值，否则落新帧（属性=value）。
  - `func toggleTransformKeyframe(_ property: EditKeyframe.Property)`——播放头有该属性帧 → 从帧上摘除该属性（帧全 nil 则整帧删）；无 → 落帧（值取 `effectiveTransform` 当前值）。
  - `func transformKeyframeTimes(_ property: EditKeyframe.Property) -> [TimeInterval]`
  - `func hasTransformKeyframe(atPlayhead property: EditKeyframe.Property) -> Bool`
  - `func jumpTransformKeyframe(_ property: EditKeyframe.Property, direction: Int)`（±1 前后导航 → `seek(to:)`）
  - `func setBlendMode(_ mode: EditBlendMode)` / `func resetBlendMode()`
  - `func rotate90Clockwise()`——`(rotationDegrees + 90)` 归一到 (−180, 180]
  - `func toggleFlipH()`
  - `func effectiveTransform(atOutputTime:) -> EditTransform`（透传 document）
- 全部经 `applyClipEdit`（撤销栈/草稿自动）；UI 绑定依赖本任务签名。

- [ ] **Step 1: 写失败测试**

```swift
// 装配沿用 testRippleDeleteKeepsTransformAndAdjust 的 model 测试模式
func testAutoKeyframeUpsertsSameFrameAtSamePlayhead() {
    // 无帧时改值 → 静态字段变、keyframes 仍空
    model.setTransformValue(.scale, 1.5)
    XCTAssertTrue(model.keyframes.isEmpty)
    XCTAssertEqual(model.transform.scale, 1.5, accuracy: 1e-9)
    // 打一帧后同一播放头连改三次 → 帧数仍 1、值取最后
    model.toggleTransformKeyframe(.scale)
    model.setTransformValue(.scale, 2.0)
    model.setTransformValue(.scale, 2.5)
    model.setTransformValue(.scale, 3.0)
    XCTAssertEqual(model.keyframes.count, 1)
    XCTAssertEqual(model.keyframes[0].scale ?? 0, 3.0, accuracy: 1e-9)
}
func testToggleAndNavigateTransformKeyframes() {
    model.seek(to: 1); model.toggleTransformKeyframe(.offsetX)
    model.seek(to: 3); model.toggleTransformKeyframe(.offsetX)
    XCTAssertEqual(model.transformKeyframeTimes(.offsetX), [1, 3])
    model.seek(to: 2)
    model.jumpTransformKeyframe(.offsetX, direction: 1)
    XCTAssertEqual(model.playhead, 3, accuracy: 1e-6)
    model.toggleTransformKeyframe(.offsetX) // 播放头 @3 有帧 → 摘除
    XCTAssertEqual(model.transformKeyframeTimes(.offsetX), [1])
}
func testRotate90WrapsAndFlipToggles() {
    model.rotate90Clockwise()
    XCTAssertEqual(model.transform.rotationDegrees, 90, accuracy: 1e-9)
    model.rotate90Clockwise(); model.rotate90Clockwise()
    XCTAssertEqual(model.transform.rotationDegrees, -90, accuracy: 1e-9) // 270 归一
    model.toggleFlipH(); XCTAssertTrue(model.transform.flipH)
    model.toggleFlipH(); XCTAssertFalse(model.transform.flipH)
}
func testBlendModeSetResetCarriesThroughEdits() {
    model.setBlendMode(.screen)
    model.addSegment(at: 1) // 无关编辑
    XCTAssertEqual(model.blendMode, .screen)
    model.resetBlendMode()
    XCTAssertEqual(model.blendMode, .normal)
}
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**（签名即语义；属性↔transform 字段映射用 `WritableKeyPath<EditTransform, Double?>` 私有表驱动：`.scale → \.scale` 等，`scaleY` 属性写 `transform.scaleY`）。
- [ ] **Step 4: 跑测通过**
- [ ] **Step 5: Commit** `feat: 模型层变换关键帧（剪映自动落帧手感）/混合/旋转90°/翻转操作`

### Task 10: 模型——定格/复制/倒放/导出片段操作

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（ZoomEditorModel，片段流编辑区 :415-430 与分割区 :588-666 附近追加）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`

**Interfaces:**
- Produces（ZoomEditorModel）:
  - `func freezeAtPlayhead(duration: TimeInterval = 3)`：播放头处先按 `splitAtPlayhead` 同款逻辑定位（所在 clip 下标 + 源切点），`applyClipEdit` 内拆分后 `insertingClip(EditClip(sourceStart: s, sourceEnd: s, frozenDuration: duration), at: index+1)`；`selectedClipIndex = 新帧下标` + `clampSelections()`；播放头所在 clip 为空/播放头在段外 → 无操作。
  - `func setFrozenDuration(at index: Int, duration: TimeInterval)`——钳 0.5…10。
  - `func duplicateSelectedClip()`：选中 clip（nil → 播放头所在）整字段拷贝 `insertingClip(..., at: index+1)`，选中拷贝。
  - `func toggleReversedAtPlayhead()`：播放头所在（或选中）clip `reversed` 翻转。
  - `func exportSelectedClip()`：`subDocument(forClipAt:)` → `listViewModel.renderZoom(...)`（复用导出进度/入列；命名沿用渲染器分流）。
  - `EditDocument.subDocument(forClipAt index: Int) -> EditDocument`（纯函数，放 Task 5 同文件）：clips = [该 clip]、keyframes = 区间内帧 −段起点、zoomSegments = 与该 clip 源区间相交段 −sourceStart、transitions = [:]。
- 撤销栈/草稿/clampSelections 纪律全自动。

- [ ] **Step 1: 写失败测试**

```swift
func testSubDocumentReanchorsKeyframesAndZoom() {
    // clips [0,2)+[2,4)+[4,6)；关键帧 @3（中段内）；zoom 段源 [2.5,3.5]
    let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                                    EditClip(sourceStart: 2, sourceEnd: 4),
                                    EditClip(sourceStart: 4, sourceEnd: 6)],
                            zoomSegments: [ZoomSegment(start: 2.5, end: 3.5, level: 2, center: .zero)],
                            keyframes: [EditKeyframe(outputTime: 3, volume: 0.5)])
    let sub = base.subDocument(forClipAt: 1)
    XCTAssertEqual(sub.clips, [EditClip(sourceStart: 2, sourceEnd: 4)])
    XCTAssertEqual(sub.keyframes[0].outputTime, 1, accuracy: 1e-9)       // 3 − 段输出起点 2
    XCTAssertEqual(sub.zoomSegments.first?.start ?? 0, 0.5, accuracy: 1e-9) // 2.5 − sourceStart 2
    XCTAssertTrue(sub.transitions.isEmpty)
}
func testFreezeAtPlayheadSplitsInsertsAndGrowsTimeline() async throws {
    // 装配沿用 model 测试模式：单 clip [0,10)，播放头 @5 定格 3s
    model.seek(to: 5); model.freezeAtPlayhead()
    XCTAssertEqual(model.clips.count, 3)                                  // [0,5) + frozen + [5,10)
    XCTAssertNotNil(model.clips[1].frozenDuration)
    XCTAssertEqual(model.outputDuration, 13, accuracy: 1e-9)
    XCTAssertEqual(try XCTUnwrap(model.clipsDocument.sourceTime(forOutputTime: 6)), 5, accuracy: 1e-9)
    XCTAssertEqual(model.selectedClipIndex, 1)
}
func testDuplicateAndToggleReversed() {
    model.seek(to: 5); model.duplicateSelectedClip()
    XCTAssertEqual(model.clips.count, 2)
    XCTAssertEqual(model.clips[0], model.clips[1])
    model.toggleReversedAtPlayhead()
    XCTAssertEqual(model.clips.last?.reversed, true)
}
func testEditOpsNoOpOnEmptyDocument() {
    model.clips = [] // 直置空（绕过闸，模拟全删后）
    model.freezeAtPlayhead()
    model.duplicateSelectedClip()
    model.toggleReversedAtPlayhead()
    model.exportSelectedClip() // guard 早退，不崩不渲染
    XCTAssertTrue(model.clips.isEmpty)
}
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**（签名即语义；freeze 的拆分复用 splitAtPlayhead 的循环定位代码，抽私有 `clipAddress(atOutputTime:)` 已有 :616 直接用）。
- [ ] **Step 4: 跑测通过** + 全类回归
- [ ] **Step 5: Commit** `feat: 模型层定格/复制片段/倒放/导出片段（波纹插入 + 子文档重锚）`

### Task 11: 配音录制器（Core）+ 模型接线

**Files:**
- Create: `ScreenRecorder/Sources/Core/VoiceoverRecorder.swift`
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（ZoomEditorModel 音轨区追加）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`（模型接线部分）；录制本体真机手验（麦克风硬件不入自动化）

**Interfaces:**
- Produces:
  - `final class VoiceoverRecorder: ObservableObject`（@MainActor）：`@Published private(set) var isRecording = false`；`func requestPermission() async -> Bool`（AVCaptureDevice .audio）；`func start(into directory: URL, baseName: String) throws -> URL`（AVAudioEngine input tap → AVAudioFile AAC `.m4a`，文件名 `"<baseName>_配音.m4a"`，已存在先删）；`func stop() -> URL?`（finalize，返回文件 URL）。输入**不监听**（不连 outputNode——防回灌）。
  - ZoomEditorModel：`@Published private(set) var isRecordingVoiceover = false`；`func startVoiceoverRecording()`（权限 → 起播（`player.play()`）→ recorder.start(into: item.url.deletingLastPathComponent(), baseName: item 名) → 观察播放头 ≥ `outputDuration − 0.05` 自动 stop）；`func stopVoiceoverRecording()`（stop → `applyClipEdit { $0.voiceover = EditVoiceover(fileName: url.lastPathComponent, volume: 1) }`）；`func removeVoiceover()`（置 nil，文件保留）；`func setVoiceoverVolume(_ v: Double)`（钳 0…1）。

- [ ] **Step 1: 写失败测试**（模型接线可测部分）

```swift
func testVoiceoverModelSetRemoveCarriesThroughEdits() { /* 直接经 applyClipEdit 设 voiceover → 无关编辑存活（Task 4 已钉大面，此处钉 set/remove/音量钳） */ }
func testVoiceoverFileNameConvention() { /* recorder 文件名纯函数（抽 `static func fileName(baseName:) -> String`）→ "<base>_配音.m4a" */ }
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**（recorder 按 Interfaces；**新文件后跑 `xcodegen generate`**）；模型侧录制结束的落库走 applyClipEdit（撤销栈快照含引用；媒体文件在栈外——设计既定）。
- [ ] **Step 4: 跑测通过** + 手验：真机授权后录 5s 停止，文件落盘可播
- [ ] **Step 5: Commit** `feat: 配音录制器（AAC/防回灌/成片尾自动停）+ 模型接线`

### Task 12: UI 组件——剪映式检查器控件（新文件）

**Files:**
- Create: `ScreenRecorder/Sources/UI/ZoomInspectorControls.swift`
- Test: 无 UI 自动测（构建 + Task 13 手验覆盖）

**Interfaces:**
- Produces（Task 13 使用）:
  - `struct CapcutNumberField: View`——02.png 式步进器：深底圆角小域 + 数值文本（可点击变 `TextField` 键入，回车/失焦提交）+ 右缘上下双箭头步进；`init(value: Double, range: ClosedRange<Double>, step: Double, format: String, onCommit: (Double) -> Void)`（format 如 `"%.0f%%"` / `"%.1f°"`；步进越界钳 range）。
  - `struct PropertyRow<Content: View>: View`——行布局 = 定宽标签 + content + `↺`（`arrow.uturn.backward.circle`，`isDefault` 时 disabled）+ ◇◇ 两颗菱形钮；`init(label: String, isDefault: Bool, keyframeAtPlayhead: Bool, onReset: () -> Void, onToggleKeyframe: () -> Void, onPreviousKeyframe: () -> Void, onNextKeyframe: () -> Void, @ViewBuilder content: () -> Content)`；◇ 用 `SF "diamond"/"diamond.fill"`（有帧且播放头命中 → fill + accent 色）。
  - `struct AlignmentButtonRow: View`（六向对齐 + 右端两颗置灰分布钮的壳，按钮回调透传既有 `model.alignTransform`）。

- [ ] **Step 1: `xcodegen generate`（新文件入工程）**
- [ ] **Step 2: 实现**三组件（纯 SwiftUI；数值键入用 `TextField` + `onSubmit` + focus 态切换；无外部依赖）
- [ ] **Step 3: 构建**：`xcodebuild ... build` → BUILD SUCCEEDED
- [ ] **Step 4: Commit** `feat: 剪映式检查器控件（步进数值域/属性行/菱形钮/对齐行）`

### Task 13: UI——画面面板重构（A1/A2/A4/A5/A6）

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（transformPanel :1339-1413 重写；inspectorTab Picker :1302-1309 换自绘页签条；InspectorTab :997-1006 顺序调整）
- Test: 手验清单（Step 4）

**Interfaces:**
- Consumes: Task 9 全部模型方法、Task 12 三组件、既有 `model.transform`/`adjust`。
- 02.png 布局（对照 `~/Movies/Hummingbird/02.png` 施工，右栏「画面-基础」）：
  1. 顶页签条（替换 segmented Picker）：自绘 HStack 文本页签——AI编辑（置灰）/ 画面 / 音频 / 变速 / 动画 / 调整 / AI效果（置灰）；选中态青底；InspectorTab 枚举顺序改 `video, audio, speed, animation, adjust`（内容映射不动，switch :1322-1335 顺序无关）。
  2. 「位置大小」节标题行（◀ 折叠占位 + 右侧 ↺ 面板级重置）。
  3. 缩放行：`PropertyRow`（content = 横贯 `Slider`(10…400) + `CapcutNumberField`(%)）——slider 拖动实时 `setTransformValue(.scale,…)`（同播放头 upsert 不造帧），`onEditingChanged(ended)` 再 commit 一次确保落位。
  4. 等比缩放行：标签 + `Toggle`（开 = scale 单值；关 = 缩放行拆两行「缩放 X」「缩放 Y」（scale/scaleY 两 field，Y 无值时以 scale 初值落 `scaleY`））。
  5. 位置行：`PropertyRow` content = X、Y 两个 `CapcutNumberField`（±100%，画布比例）。
  6. 旋转行：`CapcutNumberField`(°, ±0.1 步) + `90°` 按钮（`model.rotate90Clockwise()`）。
  7. 圆角行：`CapcutNumberField`(%) + 样式下拉（Menu：圆角矩形/胶囊——胶囊=圆角钳 0.5 即成；此下拉仅切钳制上限，施工时对照 02.png 核图标）。
  8. 对齐行：`AlignmentButtonRow`（接既有 alignTransform 六向）。
  9. 混合行：`Toggle("混合")` + `Picker`（六个 `EditBlendMode`，`.normal` 显示「正常」）+ ↺（`resetBlendMode`）；toggle 关 = `.normal`。
  - 每行 ◇◇ 接 `toggleTransformKeyframe` / `jumpTransformKeyframe(±1)`；↺ 接行级重置（把该行属性写回默认：scale→1、offset→0、rotation→0、corner→0——走 `setTransformValue` 同语义）。
  - 预览联动：centerPane :1241-1250 的 `model.transform.*` 改 `model.effectiveTransform(atOutputTime: model.playhead)`（播放头 0.25s tick 驱动，近似实时）；`.blendMode` 近似：非 normal 时在 GeometryReader 内容外层加对应 SwiftUI `.blendMode(...)`（黑底 ZStack 承托；multiply/darken 对黑底会全黑——属设计明示的单轨约束，`.help` 注明「单轨下对黑底混合，覆盖轨批次后自然成立」）。

- [ ] **Step 1: 实现**（先页签条再逐行；复用 OmiStyle 既有色板/字号）
- [ ] **Step 2: 构建** → BUILD SUCCEEDED
- [ ] **Step 3: 手验**（启动 app 开编辑器）：改缩放 → 步进器/滑杆联动；打 ◇ → 播放头移动改值自动落帧、◇◇ 跳帧；等比关 → X/Y 两行；旋转 90° 按钮；混合切换预览变化；拖播放头缩放动画随 tick 插值
- [ ] **Step 4: 全量测试**（UI 改动不得碰引擎）→ 全绿
- [ ] **Step 5: Commit** `feat: 画面面板剪映手感重构——行式步进器/等比分轴/变换关键帧/混合/页签按 02.png 重排`

### Task 14: UI——工具栏做活 + ⋮ 菜单 + 缩放 ±

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（timelineToolbar :1520-1604）
- Test: 手验清单（Step 3）

**Interfaces:**
- Consumes: Task 9/10/11 模型方法。
- 施工前先 Read `~/Movies/Hummingbird/02.png` 核对图标顺序/字形，按图排布；语义映射（设计既定）：
  - 激活占位：`rotate.right`→`model.rotate90Clockwise()`（help「顺时针旋转 90°」）；`arrow.left.and.right.square`→`model.toggleFlipH()`（镜像）；`square.on.square`→`model.duplicateSelectedClip()`（复制片段）；`rectangle.portrait.and.arrow.right`→`model.exportSelectedClip()`（导出片段）。
  - 新增（按 02.png 位置插入）：变速（开速度面板：`selectedClipIndex = model.clipIndex(atOutputTime: playhead)` + `inspectorTab = .speed`）；定格（`model.freezeAtPlayhead()`）；倒放（`model.toggleReversedAtPlayhead()`）；🎤 配音（`isRecordingVoiceover` ? 红 `stop.circle` 停止 : `mic.circle` 开始——接 Task 11）。
  - 保持置灰（help 注明）：文本/遮挡马赛克/分割删除/特效/裁剪（用户已裁定不复刻）/选中工具/编辑/智能裁剪。
  - 右端：`−`/`＋` 钮（`timelineZoom ×/÷ 1.2`，钳 1…200）+ 既有 Slider + `⋮` Menu（「适应时间线」= zoom/offset 复位 + Divider + 「共 N 段 · 源裁切 Xs · 成片 ≈ Ys」disabled 统计项——统计文本从工具栏移除）。

- [ ] **Step 1: 对照 02.png 核排图标序，实现接线**
- [ ] **Step 2: 构建** → BUILD SUCCEEDED
- [ ] **Step 3: 手验**：镜像/旋转/复制/定格/倒放/变速/导出片段/配音按钮逐一有效；未实现的仍置灰带说明；⋮ 菜单含适应+统计；缩放 ± 生效
- [ ] **Step 4: Commit** `feat: 工具栏 02.png 功能做活——镜像/旋转90/变速/定格/倒放/复制/导出片段/配音 + ⋮ 菜单收编统计`

### Task 15: UI——倒放/定格段播放时钟 + 预览覆盖层

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（ZoomEditorModel 播放控制区 :329-359 + mountTimeObserver :947-970；PlayerPreview :1852-1868 包一层容器）
- Test: `ScreenRecorderTests/EditDocumentTests.swift`（时钟纯结构）+ 手验

**Interfaces:**
- Produces:
  - `struct SynthPlaybackClock`（纯结构，放 ZoomEditorWindow.swift 模型区）：`let anchorWall: TimeInterval; let anchorOutput: TimeInterval; func advanced(nowWall: TimeInterval) -> TimeInterval`；`static func window(containing t: TimeInterval, document: EditDocument) -> (start: TimeInterval, end: TimeInterval, reversed: Bool)?`（frozen/reversed 输出区间命中）。
  - 播放语义：播放中播放头进入合成窗 → 记 anchor、`player.pause()`；**时钟活跃期间用独立 `CADisplayLink`（1/30s）推进 `playhead = clock.advanced(...)`**（不借 0.25s periodic 观察器——4Hz 会有可见顿挫），驱动 tick 同帧喂倒放覆盖层；越过窗尾 → `seek(to:)`（player 跳映射源时间）+ `player.play()` + 停 display link。倒放窗内预览帧：`AVAssetImageGenerator`（容差 1/30，`NSCache` 按 0.1s 源时间桶缓存 CGImage）取镜像源帧；定格窗内 player 已 seek 到冻结源时刻、暂停态即静帧（无需覆盖层）。
  - PlayerPreview 改容器：`NSView` 容器内 `AVPlayerView` + 顶层 `NSImageView`（默认 hidden）；模型经闭包 `var previewOverlayHandler: ((CGImage?) -> Void)?` 投帧，窗外传 nil → hidden。

- [ ] **Step 1: 写失败测试**

```swift
func testSynthPlaybackClockAdvancesAndWindowHit() { /* advanced 线性推进；window 命中 frozen/reversed、窗外 nil */ }
```

- [ ] **Step 2: 跑测确认失败**
- [ ] **Step 3: 实现**——时钟活跃期间挂 `CADisplayLink`（1/30s）推 playhead + 喂覆盖层；既有 periodic 观察器的映射校正在时钟活跃时自然跳过（player 暂停态 `timeControlStatus != .playing`）；窗尾退出恢复 player 播放并停 display link。
- [ ] **Step 4: 跑测通过**；手验：定格段播放时画面冻结 3s 后继续；倒放段播放画面倒走（无音频）；段外恢复正常
- [ ] **Step 5: Commit** `feat: 倒放/定格段播放时钟（墙钟虚拟推进）+ 倒放帧驱动预览覆盖层`

### Task 16: UI——时间线倒放/定格可视 + 定格时长面板

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomTimelineStrip.swift`（clip 块绘制处——施工时以 `Block`/draw 函数锚定）
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（speedPanel :1458-1482 增定格时长）
- Test: 手验（几何钉测既有类不动）

**Interfaces:**
- Consumes: `model.clips` 的 `reversed`/`frozenDuration`（Task 3）。
- 倒放段：filmstrip 槽位帧序镜像（按块内槽位 index 反转取源时间）、波形子行置灰（alpha 0.3 + 不再映射波形桶）；定格段：块内显示冻结帧缩略 + 右端时长角标（如「3.0s」）；两者块上叠小「倒放」/「定格」caption（02.png 无此图样，用最小可辨识标注）。

- [ ] **Step 1: 定位 strip 的块绘制/槽位映射函数（grep filmstrip 绘制点），实现三分支**
- [ ] **Step 2: 构建** → BUILD SUCCEEDED；**Step 3: 手验**：freeze 后时间线出现定格块 + 角标；倒放块帧序镜像、波形灰
- [ ] **Step 4: speedPanel：选中 frozen 段时显示「定格时长」`CapcutNumberField`(0.5…10s)（接 `setFrozenDuration`），速度 Picker 隐藏**
- [ ] **Step 5: 全量测试** → 全绿；**Step 6: Commit** `feat: 时间线定格/倒放可视 + 定格时长面板`

### Task 17: UI——音轨面板配音行

**Files:**
- Modify: `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（audioTracksSection :1740-1783）
- Test: 手验

**Interfaces:**
- Consumes: Task 11 模型方法/`isRecordingVoiceover`。
- 配乐行下加配音行（同布局）：无配音 → 「录制配音」钮（🎤，接 `startVoiceoverRecording`；录制中变红「停止」）+ 「与原声同录，导出时混音」说明；有配音 → 音量 Slider + 文件名 + 删除钮 + 「重录」钮（= stop 后重开）。录制中面板顶显示红点 + 「录制中…」。

- [ ] **Step 1: 实现**；**Step 2: 构建**；**Step 3: 手验**：录/停/音量/删除/重录全链路
- [ ] **Step 4: Commit** `feat: 音轨面板配音行——录制/音量/删除/重录`

### Task 18: 全量回归 + 手动验收

**Files:** 无新改动（回归闸）

- [ ] **Step 1: `xcodegen generate`**（兜底新文件入工程）
- [ ] **Step 2: 全量测试**：`xcodebuild -project Hummingbird.xcodeproj -scheme Hummingbird -configuration Debug -derivedDataPath .build test` → 0 失败（基线 625 + 本批新增）
- [ ] **Step 3: 手动验收清单**（启动 Debug 产物，导入任一录屏）：
  - 缩放滑杆+步进器联动、等比关→X/Y、旋转 90°、圆角+样式、六向对齐、混合六模式、行级 ↺
  - 变换关键帧：◇ 打帧 → 播放头移动改值自动落帧 → ◇◇ 跳帧 → 预览随播放头插值动画
  - 工具栏：镜像/旋转/复制/定格（时间线出块+角标、音频静音）/倒放（帧序镜像、预览倒走）/变速/导出片段/配音（录停混音）/缩放±/⋮
  - 撤销/重做覆盖全部新操作；草稿关窗重开字段全存活
- [ ] **Step 4: 收尾 Commit**（如有零星修补）`fix: 02.png 功能批次验收修补`
