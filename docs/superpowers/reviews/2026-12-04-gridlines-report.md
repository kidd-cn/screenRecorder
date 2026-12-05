# Task 19b 报告 — 时间线格线像素复刻（jy.png + 02.png 双参照）

日期：2026-12-05。提交 `f8cb014`。基线 **812 全绿**（控制者独立复跑两次）；完成后全量 **823/823 绿**（+11 新增）。
分支注记：brief 指定 `feat/quick-wins`，该分支已 round 2/3 时 fast-forward 并入 master 并删除（reflog 实证
`merge feat/quick-wins: Fast-forward`），此后快赢批各 fix 提交（`45cff3a`/`18dd2f6`/`4d7c8a3` 等）均直接落
master——本任务沿用该既成约定，提交落 master。

## 实现了什么

三项（`ZoomTimelineStrip.swift` 为主，fps 取数在 `ZoomEditorWindow.swift`）：

1. **秒级格线穿透轨道区**（jy.png，用户明确要求）：轨道区在每个**细分刻度**位置画竖向格线——
   ruler 底 → 视图底（非翻转坐标 `[0, rulerTop]`）、1px（x − 0.5 落像素缝，与细分刻度严格同位）、
   `secondaryLabelColor` alpha **0.10**；画在**最底层**（背景填充之后、标尺/缩略图/波形/红块/一切内容之前）
   ——被片段内容覆盖，只在空白轨道区可见。
2. **帧格线（行为级，无参照）**：`pxPerFrame = pxPerSec / fps ≥ 6` 启用——标尺细分**切换为逐帧刻度**
   （每帧一条 1px × 4pt，替代 0.2s 细分——帧级下 0.2s 已过密无意义），轨道区出现逐帧格线
   （alpha **0.06**，比秒级更淡）。fps 取 `ZoomEditorModel.effectiveFPS`（新增计算属性）：`fpsChoice.fps`
   改档按档，`.source`（nil）按源 **30**——`RecordingFileMetadata` 无源帧率字段（已核），与 timecode
   缺省帧率同口径（brief 裁定）。主刻度与标签逻辑帧级不变。**帧级样式为行为级实现，待帧级参照图校准**。
3. **标尺像素微调**（jy.png 对照）：主刻度 10 → **14pt**、细分 5 → **7pt**；帧级细分 4pt。主刻度阶梯
   与选档规则**零改动**（`rulerInterval` 及候选档数组逐字节原样，既有 `RulerTests` 钉测不动）。

随附一处为让格线特性成立的最小修正（非 brief 明示，报告申明）：旧标尺循环枚举上界漏乘 `offset`
（`tick <= visibleSpan + major`），zoom > 1 平移后右侧大半 ruler 无刻度——格线共用同一枚举会继承
同款「平移后右半空白」。`tickTimes` 纯函数上界改为 `offset + visibleSpan + major`，起点取可见窗
（±40pt 出血）内第一个步进格；**offset = 0 时输出序列与旧循环逐条相同**（平移态为 bug 修复，
无既有钉测覆盖该面）。

## 未决裁定落地

- **细分密度**：维持 major/5（jy.png major/5 vs 02.png major/15-16 两缩放档两口径，brief 裁定维持现状）。
  02.png 的密细分差异记账——后续拿到更多缩放档的剪映截图再建自适应密度表。
- **帧级无参照**：阈值 6pt 与样式（4pt 刻度 / alpha 0.06）均为行为级推断，面板/报告注明，待帧级参照图校准。

## TDD 证据

**RED**（桩实现：`isFrameGridActive` 恒 false、`rulerMinorStep` 恒 major/5、`tickTimes`/`gridlineRects`
空数组、高度常量保持旧值 10/5、`effectiveFPS` 恒 30；draw 未改）——定向跑：

```
Test Suite 'TimelineGridlineTests' failed: Executed 6 tests, with 8 failures
Failing tests: EditorSnapshotTests.testTimelineGridlinesSnapshot（快照像素断言红）
  + testEffectiveFPSResolvesChoiceWithSourceFallback30 / testFrameGridThresholdOn(3 断言)
  + testGridlineRectsAlignWithMinorTicks(2) / testMinorStepFrameModeSwitchesToPerFrame(2)
  + testRulerTickHeights(2) / testTickTimesCoversPannedRightEdge / testTickTimesEnumeratesSpanPlusMajorBleed(3)
```

**GREEN**（实现落齐）：

```
Test Suite 'TimelineGridlineTests' passed: Executed 10 tests, with 0 failures
```

**变异**（brief 要求：轨道区格线绘制去掉 → 快照像素差异红）：格线 fill 循环包 `if false` → 定向跑：

```
GRIDLINE_SNAPSHOT seconds: detected=0 maxDelta=0.00
GRIDLINE_SNAPSHOT frame:   detected=0 maxDelta=0.00
error: XCTAssertGreaterThanOrEqual failed: ("0") is less than ("40") - 秒级格线 … 检出 ≥40 列
error: XCTAssertGreaterThanOrEqual failed: ("0") is less than ("80") - 帧级格线 … 检出 ≥80 列
Executed 1 test, with 2 failures
```
还原复绿（158/238 检出，见下）。

## 测试与结果

- `TimelineGridlineTests`（`ZoomTimelineGeometryTests.swift`，10 条）：
  - 帧格线阈值纯函数 on/off 两条（180/30=6 on、300/30 on、150/24 on；60/30 off、179.9 off、
    fps ≤ 0 退化 off）——brief 点名两条，实测各方向多断言；
  - 细分步长两条：秒级 = major/5（维持现状钉测）、帧级 = 1/fps（切换钉测）；
  - `tickTimes` 枚举三条：offset=0 与旧循环同口径（0…span+major 23 条）、平移补齐（上界含 offset）、
    零/非有限步长退化空（不无限循环）；
  - `gridlineRects` 几何钉测（x−0.5、1px、全高 rulerTop）；
  - 高度常量钉测（14/7/4/阈值 6）；
  - `effectiveFPS` 取数（.source→30、.fps60→60、.fps24→24、回 .source→30）。
- `testTimelineGridlinesSnapshot`（`EditorSnapshotTests.swift`）：两张快照 + 像素断言 + 附件 keepAlways。

**可测性边界**（报告注明）：格线在自绘 `NSView.draw(_:)` 内，无法直接单测绘制调用——可测面 =
（a）纯几何函数（阈值/步长/枚举/矩形）直接钉测；（b）绘制结果经快照 PNG 逐列亮度断言（见下）
像素级验证 + 变异靶；（c）控制者看图核对观感。(a)(b) 之间由「标尺刻度与格线共用同一 tickTimes x 源」
保证一致性。

### 快照构造与断言

- 时间线画布**独立离屏渲染**（不经整窗——缩放量级须精确可控）：1000×160 画布、darkAqua appearance、
  2x 位图；12s 色带夹具、故意不 loadFilmstrip（空白轨道区最能看格线）；位图**平铺到
  controlBackgroundColor 暗底**再编码（画布自身是半透明白系墨，透明位图直看发白——生产观感 =
  叠在暗卡面上；另实测 `NSGraphicsContext(bitmapImageRep:)` 在本测试进程恒 nil，改走裸 `CGContext`）。
- 秒级张：zoom 1 → 83.3pt/s（断言 `rulerInterval == 1` 恰 major=1s 档；`isFrameGridActive == false`，
  pxPerFrame=2.8）；帧级张：zoom 3 → 250pt/s（断言 major=0.5s 档选档不变、`isFrameGridActive == true`，
  pxPerFrame=8.33）。
- 断言：音频子行带（底部 16pt，避播放头/竖边/分界线）逐设备列平均亮度，偏离列中位数（=背景基线）
  >4/255 计检出列。实测秒级 **158 列**（maxDelta 19.7/255）、帧级 **238 列**（maxDelta 12.0/255）——
  帧级 Δ ≈ 秒级 × 0.6，恰为 alpha 0.06/0.10 之比（墨量自洽）。两次全量跑 PNG 字节数逐字节一致
  （31570→平铺后 26598 / 23003），渲染确定。

## 两张快照（路径 + 我看到的画面）

- `docs/superpowers/reviews/2026-12-04-gridlines.png`（秒级穿透，major=1s 档）：
  顶部标尺主刻度每 1s（00:00…00:11，标签在主刻度右侧灰色）、主刻度明显比细分高约一倍
  （14pt vs 7pt）；轨道区每 0.2s（16.7pt）一条极淡竖线贯穿 ruler 底 → 视图底，暗底上恰可辨、
  不喧宾；音频子行带同样被格线穿透（全高）；teal 轨道描边、左上文件名+总时间码黑标、播放头
  teal 圆点均正常。
- `docs/superpowers/reviews/2026-12-04-framegrid.png`（帧级放大，pxPerFrame=8.33）：major=0.5s 档
  （选档规则不变）；标尺细分明显变密——每帧一条 1px × 4pt 细线（两主刻度间 15 条）；轨道区逐帧
  格线 8.3pt 间距、alpha 0.06 比秒级张更淡但仍可辨；标签仍是 mm:ss 时间刻度（主刻度逻辑不变）。
  可见既有行为：major=0.5s 档 mm:ss 标签按秒取整出现重复（00:00/00:00/00:01…）——**既有
  `rulerLabel` 行为，非本次改动引入**（任何 ≥144pt/s 缩放早已如此），记账待后续任务定夺。

取图命令（沙盒容器直读不可行，走 xcresult 附件）：

```
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun xcresulttool export attachments \
  --path .build/Logs/Test/Test-Hummingbird-2026.12.05_12-10-47-+0800.xcresult --output-path <dir>
```

## 构建/警告 grep 输出

改动文件强制重编译后（`touch` 四文件 + `build-for-testing`）：

```
$ grep 'warning:' build.log | grep -E 'ZoomTimelineStrip|ZoomEditorWindow|EditorSnapshotTests|ZoomTimelineGeometryTests'
ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:484:21: warning: reference to captured var 'self' … [#SendableClosureCaptures]
ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:503:17: warning: reference to captured var 'self' … [#SendableClosureCaptures]
ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:808:19: warning: 'allowedFileTypes' was deprecated in macOS 12.0 …
ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:1638:51: warning: variable 'self' was written to, but never read
ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:2031:38: warning: main actor-isolated static property 'synthExitResumeExemptionLimit' …
```

**零新增**实证：stash 本任务在 `ZoomEditorWindow.swift` 的唯一 hunk（`effectiveFPS`，530-535 行）后
重编译，HEAD 基线输出同款警告于 484/503/803/1633（本任务 hunk +5 行的平移）+ 2031（round 3 既有
代码）——5 条全部既有。`ZoomTimelineStrip.swift` 与两个测试文件 **0 警告**。

## 全量回归

```
DEVELOPER_DIR=… xcodebuild test -project Hummingbird.xcodeproj -scheme Hummingbird \
  -destination 'platform=macOS' -derivedDataPath .build
Test Suite 'All tests' passed: Executed 823 tests, with 0 failures (0 unexpected)
** TEST SUCCEEDED **
```

812 基线 + 11 新增 = **823/823**（提交前最终态跑；中途跑一次 823/0 为中间测试版本，最终态复跑确认）。

## 改动文件

- `ScreenRecorder/Sources/UI/ZoomTimelineStrip.swift`（几何纯函数 4 个 + 常量 4 个 + draw 标尺/格线段重写）
- `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（`ZoomEditorModel.effectiveFPS` 1 个计算属性，5 行）
- `ScreenRecorderTests/ZoomTimelineGeometryTests.swift`（`TimelineGridlineTests` 10 条）
- `ScreenRecorderTests/EditorSnapshotTests.swift`（`testTimelineGridlinesSnapshot` + 画布渲染/像素分析夹具）
- `docs/superpowers/reviews/2026-12-04-gridlines.png`、`…/2026-12-04-framegrid.png`（快照产物）

## Self-review 结论

- **Completeness**：三项全落地 + 两张快照 + 未决裁定（密度维持 major/5、帧级行为级注明）均入报告。✓
- **Quality**：格线画在最底层（背景后、一切内容前）；与细分刻度共用同一 x 源（同位不漂移）；
  1px 落像素缝；帧级下 tick 枚举量以视宽/6pt 封顶（≈170 条），无性能坑。✓
- **Discipline**：`rulerInterval` 与候选档逐字节未动；既有钉测期望值零改动（RulerTests 原样绿）；
  未碰 Task 17 范围；平移补齐修正属格线特性成立的必要最小面、已申明。✓
- **Testing**：RED→GREEN→变异三段证据齐；快照像素断言即变异靶（0/0 → 158/238）。✓

## 顾虑

1. **待真机验证**（brief 点名）：暗色主题下两种格线的可辨度与观感密度、alpha 取值（0.10/0.06）
   ——快照即暗色 appearance，但真机 Retina 屏观感（尤其帧级 alpha 0.06 在缩略图之下的表现）需人眼终审。
2. **帧级行为级**：阈值 6pt、4pt 刻度、alpha 0.06 均为推断，拿到剪映帧级参照图后需校准。
3. **平移补齐修正**：非 brief 明示项（旧循环平移后右半 ruler 空白的既有缺陷，格线会放大其可见性），
   offset=0 序列与旧实现逐条相同、无既有钉测波及；如裁定超出本任务范围可单独回退该上界（一行）。
4. **major=0.5s 档标签重复**（既有 `rulerLabel` 秒级取整）：帧级放大档暴露更明显，记账待后续。
5. **快照像素断言**依赖 macOS 渲染确定性（当前机器两跑逐字节一致）；跨 macOS 大版本若 AA 行为
   变化，阈值 4/255 与检出数余量充足（实测秒级 Δ19.7、帧级 Δ12.0 对阈值 4）。

## 追记：缩略图垂直居中修正（用户反馈，提交 `b2711db`）

**反馈**：时间线 filmstrip 帧「贴带顶」，应垂直居中视频带内。

**核查结论（重要）**：反馈症状在当前代码**不可复现**。证据：
1. 代码：槽位帧 `drawAspectFill` 入参 = 视频带全高矩形 `[16, h−20]`，aspect-fill
   数学上恒铺满带高（宽图水平裁剪、高图垂直裁剪）——不存在「贴上缘悬空」分支；
2. 快照像素扫描（task-16 整窗快照，帧亮度 116 vs 条带背景 52）：缩略图内容行
   1236…1404 = 带行 [view-pt 282→198] 恰 84pt 满铺，上无空隙下无越界（此前
   一次「满 strip 高」误测系蓝色选中描边横线干扰，已排除）。

**改动**（居中保证显式化，零可见变化）：`aspectFillRect(imageSize:in:)` 纯函数
（绘制唯一真源）+ `AspectFillCenteringTests` 3 条钉测（横屏满铺居中/竖拍居中裁剪/
零维退化）+ `testFilmstripVerticalCenterSnapshot` 快照（`2026-12-05-filmstrip-center.png`，
探针列内容行 = 带行 40…280 ± 2pt 像素级断言）。TDD：顶缘锚定桩 RED（1 红）→
GREEN；快照变异「贴上缘半带高」1 红 → 还原绿。全量 **827/827 绿**（+4）。

**待确认**：若用户真机仍见贴上缘，请提供截图与构建版本（疑旧构建）；若用户实指
「按槽宽缩放、带内居中留空」的 letterbox 形态（与剪映满铺观感不同），需裁定后
改 `aspectFillRect` 调用方（一行）。

## 再追记：letterbox 裁定落地（控制者裁定·用户确认，提交 `4c571f3`）

用户确认要 **letterbox 样式**：filmstrip 槽位帧按槽宽等比缩放、视频带 [16, h−20]
内垂直居中、上下留空——不再满铺裁切。

- `AspectScaleMode`（.fill/.fit）+ `aspectScaledRect` 单一真源；fill 保留给定格块
  叠帧（caption/暗罩铺块面），fit 为槽位帧新语义（tall 帧由 fit 钳到带高）。
- 钉测：`AspectFitLetterboxTests` 3 条（宽图 letterbox 居中留空 / tall 钳带高居中 /
  退化居中）；fill 3 条保留（钉定格叠帧路径）。
- 快照：`2026-12-05-filmstrip-letterbox.png`（探针列内容段 136…183 ≈ 理论帧高
  47px、居中于带中点 160、带顶/带底留空）；变异（改回 fill）3 断言红 → 还原绿。
- TDD：fill 语义桩 RED 6 断言红 → GREEN → 变异 RED → 还原。全量 **830/830 绿**。

**遗记**：定格块（caption + 时长角标 + 暗罩）仍满铺——是否随 letterbox 同步改，
待控制者裁定。`2026-12-05-filmstrip-center.png` 为满铺时期产物（b2711db），保留
作对照。
