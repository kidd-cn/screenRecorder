# Task 19 快赢批：四个小缺口的实现说明

来源：整分支评审（`docs/superpowers/reviews/2026-12-03-final-review.md`）的 Important/Minor 遗留中，四个改动面小、价值高的缺口。分支 `feat/quick-wins`（自 master 36c88e0 切出），基线 **800 测试全绿**。完成后走范围复审再合并。

## Q2（先做）：导出 fps 档位作用于合成帧

**现状**：`render()` 里帧计划 `synthesizedFramePlan(clips:framesPerSecond:)` 的 fps 取 `videoTrack.load(.nominalFrameRate)`（回退 30），不看 `options.fps`——定格/倒放占比高的成片在用户选了 24/60fps 档时是变帧率（VFR）。
**修**：`render` 内计划 fps = `options.fps ?? nominalFrameRate`（`ExportVideoOptions.fps` 是 `Int?`，nil=沿用源）。纯函数本身不改（它本来就吃 `framesPerSecond` 参数），只改调用点取值。既有计划钉测不动。
**测试**：`render` 带 `options.fps = 15` + 定格段 → 断言输出帧数符合 15fps 节奏（或用帧计划纯函数在 render 外的间接断言——按你判断选最能钉住行为的做法）。变异：fps 恒用 nominal → 测试红。

## Q1：合成帧叠加 zoom 段（自动缩放）

**现状**：`flushSynthFrames` 的 CI 链只做 oriented 补偿 + canvasScale + effectiveTransform + blend + adjust，**不查 zoom 段**——定格/倒放落在自动缩放段内时该段导出不缩放（评审 M5：此前「segments 恒 []」的前提不成立，编辑器导出会同时传 zoomSegments 与 clips）。
**修**：合成帧按其 `sourceTime` 用与 reader 帧完全相同的 zoom 查表/变换应用（zoom 段锚在**源时间轴**，内容锚定——源 2.5 处有缩放段，无论正向还是倒放经过，画面都应缩放）。先读 `render()` 内 reader 帧的 zoom 查表函数与 concat 顺序（`orientedTransform.concat(zoom).concat(canvasScale)` 一带），把同一 zoom 变换接到 flushSynthFrames 的 CI 链里。
**测试**：像素/质心断言——构造带 zoom 段（高档位放大）的文档，含定格帧/倒放帧各一：断言合成帧区域的质心/亮度与「无 zoom 段」对照**不同**（证明 zoom 确实作用到了合成帧），且普通段不受影响。变异：flush 链去掉 zoom 查表 → 红。

## Q3：对齐偏移量程扩到 ±2（修 >300% 对齐饱和）

**现状**：`EditTransform.validated` 与 `EditKeyframe.clamp` 把 offsetX/offsetY 钳在 ±1；`alignTransform` 的带符号 margin = (1−scale)/2 在 scale 4 时为 ±1.5，超出钳制 → 贴边失败（400% 档可达）。
**修**：
- `EditTransform.validated`：offsetX/offsetY 钳 ±1 → **±2**（scale/scaleY/rotation/corner 不变）；
- `EditKeyframe.clamp` 的 `.offsetX`/`.offsetY` 同步 ±2；
- `ZoomEditorWindow` 位置行的 `CapcutNumberField` range −100…100 → **−200…200**（% 显示同步）；
- `alignTransform(_:)` 不变（margin 公式已带符号，±2 量程下 scale 4 的 ±1.5 自然合法）。
**测试**：validated 对 1.5 保留、对 2.5 钳 2；关键帧 clamp 同步；scale 4 时 `.left` → offsetX = +1.5（带符号口径）；既有 ±1 断言的钉测若存在且断言「1.5 被钳到 1」→ **停下来报告**（预计没有，Task 3/13a 的钳测都是 0.1…4 的 scale 或别的属性）。

## Q4：时间线缩放块按成品轴 + 倒放镜像

**现状**：时间线的缩放段块直接用 `segments` 的源坐标画（有剪切点/倒放时错位）；`EditDocument.mappedZoomSegments()`（输出轴映射）对倒放段仍用正向公式，且规格 B5 的「时间线铺排同步」只做了一半。
**修**：
1. `mappedZoomSegments()` 补倒放镜像：倒放片段 `[s,e)` 内的 zoom 段 `[a,b]` 映射为输出 `[outStart + (e−b)/speed, outStart + (e−a)/speed)`（与 `sourceTime(forOutputTime:)` 的镜像口径一致）；
2. 时间线缩放块绘制改用 `mappedZoomSegments()` 的成品位置（strip 内取数点 grep `segments`/`zoomBlocks` 定位；若数据流改动面大，最小实现是 strip 改吃映射结果、保留拖拽端点的既有源坐标提交路径，并在报告写明残余）。
**测试**：`mappedZoomSegments` 镜像用例（倒放段内 zoom 段的输出位置镜像正确、跨段拆分正确）；strip 块位置的几何断言若既有钉测可扩展则补一条，不动既有期望。

## 约束

- 基线 800；每完成一个 Q 单独提交（中文信息）；全量 + 定向跑绿后再下一个。
- 只动 `OfflineZoomRenderer.swift`、`EditDocument.swift`、`ZoomEditorWindow.swift`、`ZoomTimelineStrip.swift` 与测试文件（`EditorSnapshotTests` / `OfflineZoomRendererTests` / `EditDocumentTests` / `ZoomTimelineGeometryTests` / `InspectorPanelModelTests` 按需）；新增测试文件先 `xcodegen generate`（xcodeproj 不入库）。
- 既有钉测不改期望值；变红且非本说明明确允许 → **停下来报告**。
- Q1/Q2 必须变异验证；Q3/Q4 有测试即可。
- 报告写到 `docs/superpowers/reviews/2026-12-04-quick-wins-report.md`（每条：改了什么/测试名/变异/命令与输出）。
- **先提交再写报告**。提交时只 add 你改动的文件（根目录 `build/` 不入库）。

## 回报（15 行内）

Status / 四条各一行状态 / 提交 SHA 列表 / 一行测试总结（含全量次数）/ 顾虑 / 报告路径。