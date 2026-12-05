# Phase B-2 实施报告：素材库 UI（媒体池）

日期：2026-12-05
分支：`feat/multisource-phase-b`
基线：875 测试全绿（控制者独立复跑）；本期结束：**885 测试全绿**（+10 钉测；
  含评审 round 1 的 3 条追加钉测）。

## 一、交付四条

### 1. 模型（`ZoomEditorWindow.swift` · ZoomEditorModel）✅

- `importVideoSource(from:) async -> String?`：`url.startAccessingSecurityScopedResource()` 内
  创建 bookmark（与 `importMusic` 同模式）→ `addingMediaSource` 落池（经 `applyClipEdit`，
  草稿即时保存、撤销可恢复）→ 解析时长/自然尺寸/首帧缩略图。任一元信息失败只是该项为
  nil，导入照常成功；书签失败 → nil + `sourceImportFailure`。缩略图走
  `AVAssetImageGenerator` 首帧（`appliesPreferredTrackTransform`、maximumSize 320×180），
  进程级缓存 `mediaSourceThumbnailCache: [URL: NSImage]`（filmstrip 同模式）。
- `mediaSourceInfos: [String: MediaSourceInfo]`（`duration/size/thumbnail`）+ 重开草稿时
  `loadMediaSourceInfos()` 按书签异步补齐（避免「池在、卡片空」）。
- `insertSourceToTimeline(id:)`：时长取已解析元信息（未就绪则按书签异步解析后再建）；
  `appendingClip(sourceID:sourceStart: 0, sourceEnd: duration)` 整段追加 →
  `selectedClipIndex = 末尾` + `clampSelections` + `timelineOffset` 钳到末端可见。
  追加被 validate 丢弃（同源同区间）→ `sourceImportFailure` 兜底提示。
- `removeMediaSource(id:)`：`clipsDocument.isSourceInUse` 为真 → 拒绝 + 「该素材仍在使用，
  无法删除」；成功 → 移除条目并清 `mediaSourceInfos` 缓存。
- `sourceImportFailure: String?`：导入书签失败 / 插入解析失败 / 被引用不可删除，素材页红字。

### 2. 素材页 UI（`materialContent`）✅

- 顶部「导入视频…」：`NSOpenPanel`，`canChooseFiles`、`allowsMultipleSelection = true`、
  `allowedContentTypes = [.movie, .video, .quickTimeMovie]`；每个选中文件一个导入任务。
- 主源固定首卡（不在 `mediaSources` 中）：缩略图（filmstrip 首帧）/名称/「主源」胶囊/
  时长/分辨率 + 「主素材始终在时间线中，无法删除」，无删除按钮。
- 池卡片（每来源一张，横向紧凑布局：96×54 缩略图 + 右侧信息）：
  - 缩略图 16:9 aspect-fill（无缩略图 → 胶片占位）；
  - 名称、`mm:ss` 时长、`宽×高` 分辨率；
  - 「插入末尾」（`plus.rectangle.on.rectangle`）：来源已在时间线任意片段被引用 → 置灰 +
    `.help("该素材已整段插入；重复插入需先裁剪（后续批次支持）")`；
  - 删除（垃圾桶）：被引用 → 置灰 + `.help("该素材仍在使用，无法删除")`；
  - 元信息未就绪 → 卡片位显示 `ProgressView`；空池 → 「媒体池为空」说明 + 导入按钮
    始终在顶部；失败提示红字显示在列表末尾。
- 无拖拽/手势/上下文菜单，仅 Button/ProgressView。

### 3. 时间线来源区分 ✅

- 池来源普通片段：块内左上叠「来源文件名 + 时长」黑底标签（`poolSourceLabel`；
  `ZoomTimelineStrip.drawPoolSourceClipLabels`），窄块放不下则省略、绘制裁进块矩形；
  定格/倒放块已有自身 caption，不叠加。主源片段沿用片头标签。
- **约束偏离（已记账）**：本条必须落在自绘时间线 `ZoomTimelineStrip.swift`（37 行加法），
  该文件原不在「只动」清单内；无其他绘制缝可达成。其余改动均在清单内。

### 4. 顺手三项 ✅

- `schedulePreviewRebuild` 单源清理条件与 `teardownMultiSourcePreview` 的 guard 均纳入
  `previewPreparation != .ready`——多源首次构建失败（无播放器/无任务/无访问）后降级单源时
  状态会复位。
- 辅助片段缓存键首段加版本号 `v2`（`HelperSegmentStore.cacheKeyVersion`），旧缓存不再命中。
- 合成插入抛错回滚：新增注入缝 `videoInsertFailureHook`（生产恒 nil）并补钉测。钉测还
  **暴露并修复了一个既有缺陷**：空视频轨的 `timeRange` 是 invalid CMTime（timescale 0），
  直接 `CMTimeCompare` 使回滚条件恒假——现在先归零再比较，残留清理真正生效。

## 二、测试

```
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test \
  -project Hummingbird.xcodeproj -scheme Hummingbird -configuration Debug \
  -derivedDataPath .build -destination 'platform=macOS'
```

结果（施工完成时）：**Executed 882 tests, with 0 failures (0 unexpected)**。全量共跑 **1 次**；
另 3 次定向跑（MultiSourceDocument/MultiSourceComposition/媒体池快照）用于施工期回归。
既有钉测期望值零改动；改动文件零新增编译警告（基线既有警告不变）。

| brief 测试组 | 钉测 | 结果 |
| --- | --- | --- |
| 1 导入 | `testImportVideoSourceAddsPoolEntryWithBookmarkAndMetadata`：池条目 id/文件名/非空书签、时长 3s、320×180、缩略图非 nil、草稿回读一致 | ✅ |
| 2 插入 | `testInsertSourceToTimelineAppendsSelectsAndScrolledToEnd`：末尾新增片段 `sourceID` 正确、`[0, duration)`、outputDuration +源时长、选中末尾、zoom 2 滚到末端、名称条 `池源.mp4  0:04`；第二次插入同源同区间 → clips 数不变（validate 丢弃的模型语义） | ✅ |
| 3 移除 | `testRemoveMediaSourceRejectedWhileReferencedThenAllowed`：未引用移除成功；被引用拒绝 + 「该素材仍在使用，无法删除」；删片段解除引用后移除成功 | ✅ |
| 4 快照 | `testMediaPoolSnapshot` → `docs/superpowers/reviews/2026-12-06-media-pool.png`（主源 + 两张池素材：一张已插入、一张未插入） | ✅ |
| 顺手项 | `testHelperCacheKeyStartsWithVersionSegment`（v2 首段）、`testVideoInsertFailureRollsBackPartialInsertBeforeBlackFallback`（先注入 1s 再抛错 → 回滚后黑场单段 1s，缺失回滚会变 2s）、`testDegradingToSingleSourceResetsFailedPreparationState`（.failed → 降级单源 → .ready） | ✅ |

## 三、快照（我看过的画面）

`docs/superpowers/reviews/2026-12-06-media-pool.png`（1440×900 离屏整窗）：

- 左栏「素材」：顶部「导入视频…」；「媒体池 3 条」；三张横向卡片依次为
  「主源录屏.mp4 / 0:04 · 320×180 / 主素材始终在时间线中，无法删除」（主源绿胶囊，
  无删除）；「片头素材.mp4 / 0:02 · 320×180」——「插入末尾」与垃圾桶均为灰色（已插入）；
  「片尾素材.mp4 / 0:03 · 320×180」——两按钮为正常白色（可用）。
- 底部时间线：主源块片头标签「主源录屏.mp4 00:00:06:00」；池来源块左上标签
  「片头素材.mp4 0:02」，与主源块可一眼区分；接缝/选中蓝框正常。
- 说明：夹具首帧为纯色灰阶，卡片缩略图呈平色块（真实素材会显示画面）；快照已确认卡片
  布局、三种按钮态（主源无删除 / 已插入双灰 / 未插入双可用）与名称条。

## 四、提交

| 阶段 | SHA | 内容 |
| --- | --- | --- |
| 顺手项（核心） | `efa78ee` | 缓存键 v2、回滚条件修复 + 注入缝 |
| 模型 + 素材页 UI | `e1d66a7` | 导入/插入/移除、卡片 UI、两处 previewPreparation guard、+6 钉测 |
| 来源区分 + 快照 | `c03381d` | 时间线名称条、媒体池快照 PNG、夹具亮度参数 |

## 五、待真机验证

1. **真实沙盒书签生命周期**：导入视频（面板授权）→ 插入时间线 → 导出 → 关闭/重开编辑器，
   确认书签可解析、security-scoped 访问在预览/导出期间保持、重开卡片元信息/缩略图能加载。
2. **缩略图生成速度**：大文件/4K/网络卷首帧抽帧耗时（当前导入会 await 元信息+缩略图，
   卡片先显示进度圈；若体感慢可改为「返回后再异步补缩略图」）。
3. **多来源大文件内存**：多个 4K 来源的预览合成与缩略图缓存占用（缩略图已限 320×180，
   但进程级缓存无上限，长会话需观察）。

## 六、顾虑 / 备注

- 时间线名称条落在 `ZoomTimelineStrip.swift`（偏离文件清单，必要）。
- `insertSourceToTimeline` 在元信息未就绪时异步补解析后再插入，因此 UI 上插入可能延后完成；
  测试走已解析的同步路径。真实重开草稿后立即点击需真机确认手感。
- 同一文件重复导入会生成两个池条目（brief 未禁止）；第二次整段插入会被 validate 丢弃并
  由 UI 置灰/兜底提示。
- 快照测试尝试直写仓库 docs 并同时挂 `XCTAttachment`（keepAlways）；沙盒下直写可能被拒，
  本次通过 `xcrun xcresulttool export attachments` 取出后落到 docs。

## 七、评审 round 1 修复（2026-12-05，提交 `de8b836`）

- **Important 1（主源可找回）**：采纳方案②——主源卡片文案改为「打开编辑器时的录屏 ·
  不可从媒体池移除」（不再断言在轨），新增 `insertMainSourceToTimeline()` /
  `isMainSourceInTimeline`：主素材片段被删光后点「插入末尾」以 `sourceID: nil` 重新插入
  （已在轨时按钮置灰 + 兜底提示「主素材已在时间线中」）。钉测
  `testInsertMainSourceToTimelineRestoresDeletedMainClip`。
- **Important 2（异步插入去重）**：新增 `@Published insertingSourceIDs: Set<String>`；
  异步解析期该卡「插入末尾」置灰 + 小进度圈，重复点击直接忽略（不再起第二个 Task、
  不产生「已整段插入」误导提示）；完成后集合清空。钉测
  `testConcurrentInsertWhileResolvingOnlyAppendsOnce`（连点两次 → 只 1 个片段、无错误）。
- **Minor（坏书签不再永久转圈）**：新增 `unavailableSourceIDs: Set<String>`；书签解析
  失败写入该集合，卡片显示「素材不可用（书签解析失败）」+ 警告图标，插入置灰、删除入口
  保留。钉测 `testUnresolvableBookmarkMarksSourceUnavailable`。
- 快照 `2026-12-06-media-pool.png` 已重出：主源卡片含置灰「插入末尾」按钮、新文案；
  其余卡片按钮态不变。
- 验证：定向 37 测试全绿；全量 **Executed 885 tests, with 0 failures**（1 次全量；
  882 基线 + 3 追加），改动文件零新增编译警告，既有钉测期望值未改。

