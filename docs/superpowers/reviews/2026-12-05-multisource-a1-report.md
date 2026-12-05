# Phase A-1 实施报告：多源模型与草稿 v6

日期：2026-12-05
分支：feat/multisource-phase-a
实现提交：`fa506c5`（本报告随后单独提交）

## Status

DONE。只做模型层：媒体池、片段来源引用、拼接纯函数、合成时序计划；未触碰渲染 / UI / 预览。

## 改了什么

### ScreenRecorder/Sources/Core/EditDocument.swift

- **`EditMediaSource`**（新）：`id: String` / `bookmark: Data` / `name: String`，`Codable, Equatable`。
- **`EditClip.sourceID: String?`**（新）：nil = 隐式主源；手写 Codable 增键，
  解码用 `decodeIfPresent`（旧草稿缺键 → nil），编码用 `encodeIfPresent`。
- **`EditDocument.mediaSources: [EditMediaSource]`**（新，默认 `[]`）：手写 Codable 增键，
  解码 `decodeIfPresent ?? []`（v1–v5 旧草稿零迁移），编码恒写。
- **`validate`**：
  - 先按 `Set(mediaSources.map(\.id))` 丢弃引用悬空 `sourceID` 的片段（主源 nil 永不悬空），
    再走既有源长 / 重叠 / 转场过滤；
  - **重叠判定改为「同一来源内」**（`kept.sourceID == clip.sourceID && …`）。理由：不同来源
    各自从源 0 起，跨源源区间重叠是拼接的常态；现有全部钉测的片段均为 nil 主源
    （nil == nil），判定结果逐位不变，无回归。
  - 返回值透传 `mediaSources`。
- **拼接纯函数**（均返回新文档、不改入参）：
  - `appendingClip(sourceID:sourceStart:sourceEnd:speed:)`：只追加末尾；入出点钳 ≥ 0；
    源长 < `minimumClipSourceDuration` → 原文档；非 nil `sourceID` 不在池中 → 原文档；
    新片段经 `validate` 收口；keyframes / transitions 原样透传（末尾追加不动既有帧与缝）。
  - `addingMediaSource(_:)`：同 id 已存在 → 原文档（不覆盖）。
  - `removingMediaSource(id:)`：仍被任何片段引用 → 原文档。
  - `isSourceInUse(id:)` / `clipsReferencing(sourceID:)`。
- **`CompositionPlacement`**（新，`Equatable`）+ **`static compositionPlacements(_:)`**：
  按 clips 作者顺序累加 `displayDuration`，携带 clipIndex / sourceID / outputStart /
  outputDuration / sourceStart / sourceEnd / speed / isFrozen / isReversed；
  无 AVFoundation 依赖；末段终点恒等于 `outputDuration`。
- **全部内部构造点补 `mediaSources`**（防「漏携带 = 编辑互相抹空」）：
  `validate`(589)、`appendingClip`(647)、`removingOutputRange`(890)、`insertingClip`(1055)、
  `trimmedClip`(1096)、`splittingClip`(1155)、`settingFrozenDuration`(1240)、
  `togglingReversed`(1253)、`subDocument`(1276)、`movingSeam`(1363)。
  （`empty` / `initial` / `migrating` 为新建文档，默认 `[]` 正确，无需携带。）

### ScreenRecorder/Sources/UI/ZoomEditorWindow.swift（仅七处携带面）

新增存储属性 `@Published private(set) var mediaSources: [EditMediaSource] = []`（L363），
并在以下七处补携带 / 回填：

| # | 携带面 | 位置 | 形式 |
|---|--------|------|------|
| 1 | `clipsDocument` | L734 | `EditDocument(… mediaSources: mediaSources)` |
| 2 | `currentDocument()` | L1798 | `EditDocument(… mediaSources: mediaSources)` |
| 3 | `applyEdit` 落库 unpack | L1770 | `mediaSources = validated.mediaSources` |
| 4 | `applyClipEdit` unpack | L1923 | `mediaSources = validated.mediaSources` |
| 5 | `applyDocument` | L1812 | `mediaSources = document.mediaSources` |
| 6 | `loadMediaInfo` unpack | L608 | `mediaSources = document.mediaSources` |
| 7 | `init` 草稿装载 | L574 | `mediaSources = document.mediaSources` |

未改任何 UI / 渲染 / 预览逻辑（仅上述字段携带）。

### ScreenRecorderTests/MultiSourceDocumentTests.swift（新，13 项）

按 brief 六组的测试名：

1. 旧草稿 / roundtrip：`testLegacyDraftWithoutMultiSourceKeysDecodesWithDefaults`、
   `testMediaSourcesAndSourceIDRoundtrip`
2. 悬空引用：`testValidateDropsDanglingSourceIDClipsBeforeOverlap`
3. `appendingClip`：`testAppendingMainSourceClipAppendsToTimelineEnd`、
   `testAppendingPoolSourceClipAcrossSources`、`testAppendingClipRejectsInvalidInputs`、
   `testAppendingClipKeepsExistingKeyframesAndTransitions`
4. 池操作：`testAddingMediaSourceRejectsDuplicateID`、
   `testRemovingMediaSourceRejectedWhileReferencedThenAllowed`
5. 合成时序：`testCompositionPlacementsAcrossSourcesAndSynthesisModes`、
   `testCompositionPlacementsOnEmptyDocument`
6. 携带面：`testModelCarriesMediaPoolAndSourceIDsThroughEdits`（init → applyEdit →
   applyClipEdit → undo/applyDocument → 草稿回读）、
   `testLoadMediaInfoUnpackCarriesMediaPool`（空 clips 的完整 unpack 分支 + currentDocument 落盘）

## TDD 过程与命令输出

新增测试文件后先 `xcodegen generate`（xcodeproj 为 gitignored 生成物，未提交）。

RED（实现前）：

```
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test \
  -project Hummingbird.xcodeproj -scheme Hummingbird -configuration Debug \
  -derivedDataPath .build -destination 'platform=macOS' \
  -only-testing:HummingbirdTests/MultiSourceDocumentTests
→ Cannot find 'CompositionPlacement' / 'EditMediaSource' in scope
  EditClip has no member 'sourceID'；EditDocument has no member 'mediaSources'
→ ** TEST FAILED **（编译失败，符合预期）
```

GREEN（实现后，定向）：

```
同一命令 → Executed 13 tests, with 0 failures (0 unexpected)
          ** TEST SUCCEEDED **
```

全量回归：

```
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test \
  -project Hummingbird.xcodeproj -scheme Hummingbird -configuration Debug \
  -derivedDataPath .build -destination 'platform=macOS'
→ Executed 849 tests, with 0 failures (0 unexpected) in 35.829s
  ** TEST SUCCEEDED **
```

- 849 = 当前工作树基线 836（含他人未提交的 ZoomTimeline 改动，未纳入本次提交）+ 本段新增 13。
- 既有钉测期望值零改动、零变红。

警告检查（`grep "warning:"` 全量日志）：

```
1 条，且为既有运行时提示，与本段无关：
<unknown>:0: warning: -[HummingbirdTests.AdjustModelTests testSetResetAdjustAndAlignment]
 : This method should not be called on the main thread...
→ 零新增编译警告。
```

## 设计口径确认

- 旧草稿（v1–v5）无 `mediaSources` / `sourceID` 键 → `[]` / nil，零迁移；
- `sourceID` 悬空在 `validate` 中**先丢片段**，再进入既有过滤链；
- 拼接操作全部纯函数（值语义返回新文档），符合「只追加末尾」设计决定 3；
- `compositionPlacements` 为纯数据时序计划，A-2 可直接用于 AVMutableComposition 构造。

## 顾虑 / 备注

- **重叠语义变更**（同来源判定）是本段唯一超出字面的模型语义调整，但为跨源拼接的必要前提；
  单源文档（全部既有钉测）行为逐位不变，已由全量回归证明。
- 现有 `sourceTime(forOutputTime:)` / `outputTime(forSourceTime:)` / `sourceOwner` 仍按单一
  源时间轴寻址；跨源映射归 A-2（本段明确不碰渲染/预览），未改。
- 工作树中 `ZoomTimelineStrip.swift` / `ZoomTimelineGeometryTests.swift` 的既有未提交改动
  与本次无关，未 add、未提交。
- 根目录 `build/` 未入库。

---

## 修复 round 1（评审 Needs fixes）

修复提交：`cdef0e4`

### Critical：三处「重写片段」漏携带 `sourceID`

`EditClip.sourceID` 默认 nil，漏携带 = 池来源片段被**静默重绑到主源**，重绑后还可能被
validate 当作与主源同源重叠而丢弃。均已修复：

1. **`trimmedClip`**：重建片段补 `sourceID: old.sourceID`；
2. **`removingOutputRange`**：四个残段构造全部补 `sourceID: clip.sourceID`——定格前/后段、
   普通前/后段（含倒放镜像分支）；
3. **`freezing` / `insertingFrozen`**：`insertingFrozen` 新增 `sourceID` 参数；
   四个插入点（成片末尾、片段首、片段尾、片段中 split 路径）均传入宿主片段 `sourceID`。

钉测：

- `testTrimmedClipKeepsSourceID`
- `testRippleDeleteResidualClipsKeepSourceID`（普通 / 倒放 / 定格三类残段）
- `testFreezingPreservesSourceIDOfHostingClip`（四个插入点逐一断言）

### Important：`movingSeam` 跨源内接缝守卫

内接缝两侧 `sourceID` 不同（含主源 ↔ 池源）→ 返回 `nil`——共享源切点假设不成立，
写进两条互不相干的源时间轴会同时损坏两段。钉测：`testMovingSeamRejectsCrossSourceSeam`
（跨源拒绝 + 同源对照仍可移动）。

### Minor

- `appendingClip` 增加 `speed > 0` 守卫（零/负速度 → 原文档，而非被 validate 静默钳到 0.25）；
  已并入 `testAppendingClipRejectsInvalidInputs`。
- **A-2 已知隐患（记录，不在本段修复）**：`OfflineZoomRenderer.render` 与
  `RecordingListViewModel` 会用**不带 mediaSources** 的文档 re-validate，带 sourceID 的
  片段会被当悬空丢弃——由 A-2 派单处理。

### 验证

- 定向：`MultiSourceDocumentTests` 17 项 + `EditDocumentTests` 44 项，共 61 项全绿；
- 全量：`Executed 853 tests, with 0 failures`（849 + 新增 4 项），`** TEST SUCCEEDED **`；
- 改动文件（`EditDocument.swift` / `MultiSourceDocumentTests.swift`）零编译警告。
