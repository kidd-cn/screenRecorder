# Phase A-1：多源模型与草稿 v6

设计：docs/superpowers/specs/2026-12-05-multisource-design.md（先读）。本段**只做模型层**，不碰渲染、不做 UI。

## 要交付

### 1. 媒体池模型（EditDocument.swift）
```swift
/// 素材池条目（security-scoped bookmark；与配乐同模式）。
struct EditMediaSource: Codable, Equatable {
    var id: String          // 稳定标识（UUID 字符串）
    var bookmark: Data      // 沙盒访问凭证
    var name: String        // 展示名（文件名）
}
```
- `EditDocument.mediaSources: [EditMediaSource]`（默认 `[]`）；
- `EditClip.sourceID: String?`（**nil = 隐式主源**——打开编辑器的那条录屏；非 nil = 池中 id）；
- 手写 Codable 延续既有纪律：`decodeIfPresent ?? []` / `?? nil`；旧草稿（v1–v5）零迁移全部 nil；
- `validate`：**引用悬空 sourceID 的片段丢弃**（mediaSources 里找不到该 id）——先丢片段再走既有排序/重叠/转场过滤；片段字段全部透传（含新字段）；
- `EditDocument` 的**全部内部构造点与 ZoomEditorModel 的七处携带面**补两个新字段（本仓库两次「漏携带=编辑互相抹空」前科）。

### 2. 文档级拼接操作（纯函数）
- `func appendingClip(sourceID: String?, sourceStart: TimeInterval, sourceEnd: TimeInterval, speed: Double = 1) -> EditDocument`：
  在**时间线末尾**追加一个普通片段（设计决定 3：只追加末尾）；源区间钳 ≥0、源长 ≥ `minimumClipSourceDuration` 否则原文档返回；结果经 `validate`（并 `insertingClip` 的 keyframes/transitions 语义不适用——末尾追加不移动既有帧与缝，直接 append + validate）；
  若 `sourceID != nil` 且池中无该 id → 原文档返回（防悬空）。
- `func addingMediaSource(_ source: EditMediaSource) -> EditDocument`（同 id 已存在 → 原文档）；
- `func removingMediaSource(id: String) -> EditDocument`：**仍被任何片段引用 → 原文档**（设计：无引用才可移除）；
- `func isSourceInUse(id: String) -> Bool`；
- `func clipsReferencing(sourceID: String) -> Int`（池 UI 用，纯函数）。

### 3. 合成时间线**时序计划**（供 A-2 构造 AVMutableComposition，本段只出纯函数）
```swift
/// 一个片段在合成时间线上的落位（成品时间 = 合成时间）。
struct CompositionPlacement: Equatable {
    let clipIndex: Int
    let sourceID: String?      // nil = 主源
    let outputStart: TimeInterval
    let outputDuration: TimeInterval
    let sourceStart: TimeInterval
    let sourceEnd: TimeInterval
    let speed: Double
    let isFrozen: Bool
    let isReversed: Bool
}
static func compositionPlacements(_ document: EditDocument) -> [CompositionPlacement]
```
口径：按 clips 顺序累加 `displayDuration`（与 `outputDuration` 同真源）；定格段 `isFrozen=true`、`outputDuration=frozenDuration`；倒放段 `isReversed=true`。**纯函数、无 AVFoundation 依赖**。

## 测试（新文件 `ScreenRecorderTests/MultiSourceDocumentTests.swift`；新增测试文件先 `xcodegen generate`）

1. 旧草稿 decode：无 `mediaSources` / 无 `sourceID` 的 JSON → `[]` / nil，其余字段不变；roundtrip 保留；
2. 悬空 sourceID：片段引用不存在的 id → validate 丢弃该片段，其余保留；引用存在的 id → 保留；
3. `appendingClip`：主源（nil）追加 → clips 末尾、outputDuration += 源长；池源追加；源长过短 → 原文档；sourceID 悬空 → 原文档；追加后既有 keyframes/transitions 不变（末尾追加不动它们）；
4. `addingMediaSource` / `removingMediaSource`：重复 id 不重复加；被引用时移除被拒；解除引用后可移除；`isSourceInUse` / `clipsReferencing` 正确；
5. `compositionPlacements`：单源两段 + 跨源一段（池源）+ 定格 + 倒放 + 变速段的落位与时长逐项断言；`last.outputStart + last.outputDuration == outputDuration`；
6. 携带面：模型级——设 mediaSources 与带 sourceID 的 clip → 一次无关编辑 → 全存活；草稿回读一致。

## 约束

- 分支 feat/multisource-phase-a（已创建）；基线以当前 master 为准（832+ 全绿，最近一次格线批后 832；如有新提交见报告）。
- 只动 `EditDocument.swift`、`ZoomEditorWindow.swift`（携带面）、新测试文件；不碰渲染/UI/预览。
- 既有钉测不改期望值；变红即停报告。
- 中文注释/提交信息；构建成功、零新增警告、全量无回归。**先提交再写报告**。
- 报告写到 `docs/superpowers/reviews/2026-12-05-multisource-a1-report.md`。
- 回报（15 行内）：Status / 提交 SHA / 测试总结 / 顾虑 / 报告路径。