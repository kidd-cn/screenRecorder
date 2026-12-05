# Phase B-2：素材库 UI（媒体池）

前置：Phase A（模型+导出多源）、B-1（合成预览）均已过审。本期让用户能在界面上导入视频、插入时间线，多源拼接因此可用。

## 要交付

### 1. 模型侧（ZoomEditorWindow.swift 的 ZoomEditorModel）
- `func importVideoSource(from url: URL) async -> String?`：创建 security-scoped bookmark（与配乐 `importMusic` 同模式）、`EditMediaSource(id: UUID 字符串, bookmark:, name: 文件名)`、`addingMediaSource` 落库（经 `applyClipEdit`，草稿自动保存）、解析时长与自然尺寸用于 UI（失败仍导入，元信息置 nil）；返回新来源 id；
- `func insertSourceToTimeline(id: String)`：解析该来源资产时长 → `appendingClip(sourceID: id, sourceStart: 0, sourceEnd: duration)` 落库（设计决定 3：只追加末尾）；成功后 `selectedClipIndex` 指向新片段 + `clampSelections` + 时间线滚到末尾（`timelineOffset` 钳制到末端可见）；来源解析失败 → `voiceoverStartFailure` 同款的可见错误状态（新建 `@Published var sourceImportFailure: String?`）；
- `func removeMediaSource(id: String)`：`removingMediaSource`（仍被引用则拒绝，并给可见提示「该素材仍在使用」）；不可移除的显式反馈；
- `@Published private(set) var mediaSourceInfos: [String: MediaSourceInfo]`（时长/尺寸/缩略图），导入后异步填充；`struct MediaSourceInfo { duration: TimeInterval; size: CGSize; thumbnail: NSImage? }`；缩略图经 `AVAssetImageGenerator` 取首帧（进程级缓存同 filmstrip 先例）。

### 2. 素材页 UI（`mediaMaterialContent`，左栏）
- 顶部「导入视频…」按钮（NSOpenPanel，`allowedContentTypes = [.movie, .video, .quickTimeMovie]`，多选允许）；
- 媒体池卡片列表（每来源一张）：
  - 缩略图（16:9 容器，aspect-fill）、名称、时长（mm:ss）、分辨率（如 1920×1080）；
  - 「插入末尾」按钮（`plus.rectangle.on.rectangle` 或 `arrow.down.to.line`）；来源正被使用时按钮仍可用（可重复插入同一来源——模型允许同源多片段，只要源区间不重叠？**注意**：`appendingClip` 用 `[0, duration)` 整段，第二次插入同一来源会与第一段同源同区间 → validate 判重叠丢弃。因此「已插入过的来源」再插入需要**截取尚未使用的源区间**或直接禁用并提示。最小实现：来源已在时间线任意片段被引用 → 按钮置灰 + `.help("该素材已整段插入；重复插入需先裁剪（后续批次支持）")`；未插入 → 可用）；
  - 删除按钮（垃圾桶，`removeMediaSource`）；被引用时置灰 + help「仍在使用」；
  - 主源卡片（打开编辑器的那条录屏）作为**第一张固定卡片**展示（缩略图/时长/分辨率，无删除按钮，已插入提示）——用户能看见自己的主素材在池中；
- 空池状态：说明文字 + 导入按钮；
- 导入中：卡片位显示进度圈（异步解析元信息/缩略图）。
- 拖拽导入不做（手建窗手势限制）；只走按钮 + NSOpenPanel。

### 3. 时间线来源区分（最小）
- 片段块名称条已显示文件名（主源）；**池来源片段**的名称条改显示其来源文件名 + 时长（从 `mediaSourceInfos` 或 bookmark 解析名取），让用户能分辨拼接段来自哪条素材。

### 4. 顺手三条（前序复审建议，量小）
- `previewPreparation` 的两处 guard（`schedulePreviewRebuild` 单源清理条件、`teardownMultiSourcePreview`）把 `previewPreparation != .ready` 纳入，确保降级单源后状态复位；
- 辅助片段缓存键首加版本段 `v2`（前序评审 observation）；
- 合成插入抛错的回滚分支补一条注入失败的错误构造器钉测。

## 测试

1. 模型级：`importVideoSource`（夹具文件）→ `mediaSources` 含新条目、书签非空、草稿回读一致；`insertSourceToTimeline` → clips 末尾新增片段、`sourceID` 正确、`outputDuration` 增加源时长；第二次插入同一来源（已整段用过）→ UI 禁用（模型层允许但会被 validate 丢——**测试钉住「模型层：同源同区间追加被丢弃」的既有语义**，UI 层禁用由快照/状态断言覆盖）；
2. `removeMediaSource`：被引用拒绝 + 可见提示状态；解除引用后移除成功、`mediaSources` 减少；
3. 快照：`EditorSnapshotTests` 加 `testMediaPoolSnapshot`——构造主源 + 导入两张夹具视频 → 渲染导出到 `docs/superpowers/reviews/2026-12-06-media-pool.png`，控制者看图核对卡片布局、缩略图、按钮态；
4. 顺手三条各自的钉测（状态复位、缓存键版本、回滚注入）。

## 约束

- 分支 `feat/multisource-phase-b`（继续）；基线 875 全绿（控制者已独立验证）。
- 只动 `ZoomEditorWindow.swift`、`MultiSourceComposition.swift`（缓存键版本）、测试文件与快照；不碰导出。
- 既有钉测不改期望值；构建成功、零新增警告、全量无回归；中文注释/提交信息；分阶段提交（模型 → UI → 快照/顺手项）；先提交再写报告 `docs/superpowers/reviews/2026-12-06-multisource-b2-report.md`。
- 报告列「待真机验证」：真实沙盒下导入视频的书签生命周期（导入→插入→导出→重开编辑器）、缩略图生成速度、多来源大文件的内存占用。

## 回报（15 行内）

Status / 交付四条各一行状态 / 提交 SHA / 测试总结（含全量次数）/ PNG 路径 / 顾虑 / 报告路径。