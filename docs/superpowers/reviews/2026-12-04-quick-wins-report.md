# Task 19 快赢批报告 — 合成帧叠 zoom / fps 作用合成帧 / 对齐 ±2 / 时间线缩放块成品轴

> **Round 2 追记（2026-12-04，提交 `45cff3a`）**：控制者复跑 808 中 1 红
> （`testTickerEntersAdvancesSwitchesAndExitsSynthWindows`「退出合成窗后恢复播放」），
> 即本报告顾虑 2 的 flake，修复见文末「Round 2：合成窗端到端去脆与恢复竞态」一节。
> 顾虑 1（钉测期望变更）已裁定接受；顾虑 3（Q4 残余）按 brief 允许的最小实现记账。

日期：2026-12-04。分支 `feat/quick-wins`（自 `a40ef51` 切出），基线 **800 全绿**（控制者独立复跑）。
提交：Q2 `2d7dcc2` → Q1 `d9db2aa` → Q3 `5eb1658` → Q4 `cabc9d9`（brief 指定顺序执行，逐 Q 全量+定向绿后提交）。
最终全量 **808/808 绿**（800 基线 + 8 新增）。

命令（全量与定向同款）：

```
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test \
  -project Hummingbird.xcodeproj -scheme Hummingbird -destination 'platform=macOS' \
  -derivedDataPath .build [-only-testing:HummingbirdTests/<Class>/<test>]
```

## Q2：导出 fps 档位作用于合成帧（提交 2d7dcc2）

**改了什么**：`OfflineZoomRenderer.render` 的合成帧计划 fps 从恒用源
`nominalFrameRate`（回退 30）改为 `options.fps ?? 源 nominal`（`fps ≤ 0` 视同沿用源，
与 fps 丢帧档同一收敛口径）。纯函数 `synthesizedFramePlan(clips:framesPerSecond:)`
不动，只改调用点取值。

**测试**（先 RED 后 GREEN）：`OfflineZoomRendererTests.testRenderFpsOptionPacesSynthesizedFramePlan`
——2s@30fps 夹具 + 文档 [normal [0,0.5) + frozen@0.5 (1.0s)]、`options.fps = 15`：
解码读输出视频轨逐帧收 PTS（**透传读是解码序含 B 帧乱序与重复，不可断言——探针结论**），
断言全片 23 帧（普通段 15fps 等隔 8 帧 + 定格窗 15 帧）、定格窗相邻差 1/15、首帧 0.5、
时长 1.5 不变。
- RED 实测：38 帧 / 窗内 30 帧 / 差 1/30（6 断言红）；
- GREEN：40/40（套件）。

**变异**（必做）：计划 fps 恒用 `sourceFPS`（nominal）→ 定向跑
`Executed 1 test, with 31 failures`（含 38≠23、1/30≠1/15）→ 还原后绿。

## Q1：合成帧叠加 zoom 段（提交 d9db2aa）

**改了什么**：`flushSynthFrames` 的 CI 链在裁到源可视尺寸后、canvasScale 前按计划帧
`sourceTime` 同序叠加 zoom（oriented → **zoom** → canvasScale，与 reader 帧的
concat 顺序一致）。zoom 查表提为 render 内局部函数 `zoomTransform(atSourceTime:)`，
appendVideo 与 flushSynthFrames **复用同一函数**（零第二份拷贝）——zoom 段锚在源
时间轴、内容锚定：源某处有缩放段，正向或倒放经过画面都缩放。

**测试**（先 RED 后 GREEN）：`OfflineZoomRendererTests.testRenderSynthFramesApplyZoomSegments`
——文档 [normal [0,0.5) + frozen@0.5 (1.0s) + reversed [0.5,1.5)]（成片 2.5s），
zoom 段 A [0.4,0.6) + B [0.6,1.5)（几何上均落在**满档位** 1.9：frozen 点 0.5 处
fromStart == effectiveIn、倒放探针源 1.0667 落段中段），与「无 zoom 段」对照渲染
逐探针判别（探针位按夹具标记几何推得，边距 ≥8px 免色度抽样沾边）：
- 定格帧（输出 1.0）：zoom 后 x32 标记 / x92 背景；对照 x32 背景 / x92 标记；
- 倒放帧（输出 1.9333 = 计划帧 k=13，源 frame 32）：zoom 后 x2 标记 / x78 背景；
  对照 x2 背景 / x78 标记；
- 普通段（输出 1/30，zoom 段未触及）：两渲染同位 x81 标记（不受影响）。
- RED 实测：恰 6 断言红（全部是 with-zoom 合成帧探针；4 条对照 + 3 条普通段断言全绿
  ——失败面精确落在缺失的 flush zoom 上）；GREEN：41/41（套件）。

**变异**（必做）：flush 链 `zoomTransform(atSourceTime:) ?? .identity` 改恒 `.identity`
→ `Executed 1 test, with 6 failures`（同 6 探针）→ 还原后绿。

## Q3：对齐偏移量程扩到 ±2（提交 5eb1658）

**改了什么**：
- `EditTransform.validated`：offsetX/offsetY 钳 ±1 → **±2**（scale/scaleY/rotation/
  cornerRadius 不变；字段与 validate 注释同步 −2…2 / ±2）；
- `EditKeyframe.clamp` 的 `.offsetX`/`.offsetY` 同步 ±2；
- `ZoomEditorWindow` 位置行两个 `CapcutNumberField` range −100…100 → **−200…200**
 （% 显示格式不变）；
- `alignTransform(_:)` 未动——带符号 margin = (1−scale)/2 在 scale 4 时 ±1.5，
  ±2 量程下自然合法（修复即在此）。

**测试**（三条全先 RED 后 GREEN）：
- `TransformSplitTests.testTransformOffsetRangeExtendsToTwo`：validated 对 ±1.5 保留、
  ±2.5 钳 ±2、其余属性不变（RED：1.0/−1.0）；
- `KeyframeTests.testKeyframeClampOffsetRangeExtendsToTwo`：clamp 同步（RED：1.5→1）；
- `InspectorPanelModelTests.testAlignTransformAtScaleFourUsesFullMargin`：scale 4 六向
  对齐全 margin ±1.5（RED：饱和 ±1.0——正是 brief 描述的故障形态）。
- GREEN：EditDocumentTests 44/44 + InspectorPanelModelTests 43/43。

**既有钉测处置（须评审注意）**：brief 预计「无 offset ±1 断言的钉测」，实际存在一处——
`TransformSplitTests.testTransformValidateAndCodable` 断言野值 `offsetX: -9 / offsetY: 9`
钳到 ±1。该断言是「钳到界」语义而非「1.5 被钳到 1」型（无新量程内合法值被判非法），
期望值随 Q3 明确要求的量程变更同步为 −2/+2（注释已注明）；语义未弱化。已按纪律在
本报告与回报中明示。

**变异**：brief 未要求；RED 证据已含（三测在改动前全红、改动后全绿，同一断言面）。

## Q4：时间线缩放块按成品轴 + 倒放镜像（提交 cabc9d9）

**改了什么**：
1. `EditDocument` 新增 `mappedOutputRanges(start:end:)`（源区间 → 成品区间铺排）：
   与每 clip 源区间求交 → 截断 → ÷速度 → 平移；**倒放段镜像**——段 [a,b) 映射为
   `[outStart + (e−b)/speed, outStart + (e−a)/speed)`，与 `outputTime(forSourceTime:)`
   镜像口径同一公式；定格段退化区间不认领（原语义）。`mappedZoomSegments()` 改为
   逐段过该助手再 validate——段级映射与块铺排共用一份算术。
2. `ZoomTimelineCanvas.zoomBlockRanges(displayed:document:)`（nonisolated static，
   钉测面）+ `currentRanges()` 改吃映射结果：缩放块画**成品轴**位置（比例尺/刻度/
   接缝/缩略图本就是成品轴），一个源段跨剪切产出多块、**块下标保留源段下标**
  （命中/选中/右键删除/拖拽仍按段下标寻址）。

**测试**：
- `EditDocumentTests.testMappedZoomSegmentsMirrorsReversedClip`（RED：正向公式给
  [0.5,1.5)/[0.5,1)，6 断言红）：纯倒放 [0,4) 内 zoom [0.5,1.5) → 输出 [2.5,3.5)、
  ÷速度档 [1,1.5)、与 `outputTime(forSourceTime:)` 逐点一致；
- `EditDocumentTests.testMappedZoomSegmentsSplitsAcrossCutWithMirror`：zoom [0.5,2)
  跨「正向 [0,1) + 倒放 [1,3)」拆两块 [0.5,1)+[2,3)；
- `ZoomTimelineGeometryTests.testZoomBlockRangesMapToOutputAxisWithReversedMirror`：
  zoomBlockRanges 块成品轴几何（scale 10 → 镜像块 rect 恰 `CGRect(x:20,y:4,w:10,h:56)`）
  + 块下标保留源段下标；
- 既有 `testMappedZoomSegments`（正向）不动、保持绿。

**残余（最小实现，brief 明示允许并要求写明）**：
- 拖拽端点的采集（`beginZoomDrag` 读源坐标）与提交（`commitDrag` 源坐标钳制落库）
  保持既有路径；拖拽位移 = 输出轴像素差 1:1 叠加到源坐标——速度 ≠ 1 的片段内块
  跟手速度 = 光标 ÷ speed；跨剪切拖拽各块按所在 clip 速度折算，松手提交的是源坐标
  提案（钳制语义不变）。
- 磁吸候选（`magnetCandidates`）仍按源坐标收集（既有行为）。
- 定格窗内不铺缩放块（源区间退化不认领），即使 zoom 段源区间覆盖冻结点——而渲染
  侧（Q1）冻结帧仍会缩放（Q1 钉测的 zoom 段 A 即覆盖冻结点）；块与画面在此形态下
  不一致，属铺排粒度残余。
- `mappedZoomSegments` 模型计算属性（ZoomEditorWindow:1606）保持不动（仍无人消费）。

**变异**：brief 未要求；模型镜像 RED 证据已含（正向公式下 6 断言红）。

## 测试总结

| 轮次 | 范围 | 结果 |
|---|---|---|
| Q2 RED / GREEN | 定向 / OfflineZoomRendererTests | 6 断言红 / 40 绿 |
| Q2 全量 | 全部 | **801 绿** |
| Q2 变异（fps 恒 nominal） | 定向 | 31 failures → 还原 |
| Q1 RED / GREEN | 定向 / 套件 | 6 断言红 / 41 绿 |
| Q1 变异（flush 去 zoom） | 定向 | 6 failures → 还原 |
| Q1 全量 | 全部 | **802 绿** |
| Q3 RED / GREEN | 定向 / 四套件 | 12 failures / 94 绿 |
| Q3 全量 | 全部 | **805 绿** |
| Q4 RED / GREEN | 定向 / 两套件 | 6 failures / 62 绿 |
| Q4 全量（×3） | 全部 | 1 次 **807+1 flake**（见下）、两次 **808 绿** |

全量共跑 8 次（含变异定向不算）：801 / 802 / 805 / 808(1 flake) / 808 / 808，
最终树 **808/808 绿**（≥ 800 基线 + 8 新增）。

## 顾虑与注记

1. **一次 flake**：Q4 后第一次全量 `InspectorPanelModelTests/testTickerEntersAdvances
   SwitchesAndExitsSynthWindows` 红（「退出合成窗后恢复播放」）——播放 ticker 的
   定时等待测试（该家族有负载 flake 前科，1f06f4b 同款修过）。与本批改动无符号交集；
   紧接两次全量 808 全绿 + 定向 3/3 绿。未改该测试（纪律：不动既有钉测）。
2. **Q3 钉测期望变更**：`testTransformValidateAndCodable` 野值钳界 −1/+1 → −2/+2，
   见上文处置说明——brief 预测「预计没有」与实际不符，语义未弱化，请评审确认接受。
3. **Q4 残余**：拖拽/磁吸仍源坐标（跟手速度在变速片段内 ≠ 1:1）、定格窗内不铺块——
   详见上文；如需 1:1 跟手与定格块，建议另立小任务（涉及 commitDrag 输出↔源双向
   换算与预览坐标统一）。
4. Q1 对照渲染把测试时间拉长（该测试 ~1.6s），可接受。

## 改动文件

- `ScreenRecorder/Sources/Core/OfflineZoomRenderer.swift`（Q2 fps 取值 + Q1 zoomTransform
  提函数与 flush 接线）
- `ScreenRecorder/Sources/Core/EditDocument.swift`（Q3 ±2 + Q4 mappedOutputRanges/镜像）
- `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（Q3 位置行 range −200…200）
- `ScreenRecorder/Sources/UI/ZoomTimelineStrip.swift`（Q4 zoomBlockRanges + currentRanges 改吃映射）
- 测试：`OfflineZoomRendererTests.swift`（+2）、`EditDocumentTests.swift`（+3，1 处期望更新）、
  `InspectorPanelModelTests.swift`（+1）、`ZoomTimelineGeometryTests.swift`（+1）

未新增测试文件（无需 xcodegen）；未触碰 Task 17 配音面板与主批次外功能；根目录
`build/` 不入库。

## Round 2：合成窗端到端去脆与恢复竞态（提交 45cff3a）

控制者复跑全量 808 中 1 红：`InspectorPanelModelTests/testTickerEntersAdvances
SwitchesAndExitsSynthWindows`，断言「退出合成窗后恢复播放」。round 2 指示的根因
（150ms 固定睡眠 + `playhead < 1.5` 绝对上界）只是脆弱面之一；按指示修完后**本机
无负载仍红**，继续深挖出第二个、也是决定性的竞态（生产侧）。共三层：

### ① 指示内：绝对上界 → 推进性轮询（测试侧）

「固定睡 150ms → 一拍 → 断言 `playhead > before` 且 `< 1.5+ε`」改：
- 紧跟进入先拍一拍：断言 `playhead > 1.0`（窗首锚点生效）且 `≤ 1.5+ε`（此刻仍在
  窗内，紧跟进入不依赖睡眠时长）；
- 随后轮询（tick + 20ms 睡）直到退出窗（`> 1.5+ε`）：每拍断言**单调不减**（墙钟
  推进语义）+ 未退出前不越过窗尾；并要求至少一拍观察到**窗内渐进推进**（严格离开
  窗首、未到窗尾）——去掉固定睡眠后负载下只会「晚一点退出」。

### ② 深挖一：恢复落定窗被手动拍放大（测试侧）

退出检测原逐拍喂手动 tick。恢复 seek 落定 → 传输重启之间播放器有几十毫秒 `.paused`
瞬态，测试 20ms 额外手动拍让去抖以约 2 倍频率观察该瞬态——改**纯观察**（不喂手动
拍），退出由、节拍与生产一致（30Hz Timer 独走）。

### ③ 深挖二（生产侧，两处最小豁免——**超出「只改测试」指示，证据与理由如下**）

纯观察后本机 6 连跑仍 1 红；临时探针实测失败态：`isPlaying=false` 而
`timeControlStatus == .playing`（传输明明已重启）、playhead 恰停在窗尾 2.5。
追出**两个 isPlaying 写者**都会在恢复落定窗内把模型自己主动的恢复当成用户暂停：

| 写者 | 机制 | 修法 |
|---|---|---|
| `playbackTick` 原生暂停两拍去抖（≈66ms） | 恢复 seek 落定（`pendingSeekSource` 清）后、传输重启前的 `.paused` 瞬态被连拍两 counted | 恢复闸（`synthExitResumePlayhead`）未释放前不计数——语义同既有 pendingSeek 豁免 |
| `mountTimeObserver` 0.25s periodic 观察器 | `synthWindow == nil` 时无条件回写 `isPlaying = (status == .playing)`；瞬态窗内恰逢观察器触发 → 写成 false → ticker 被 `playbackTick` 的 guard 停表、播放头停在窗尾（0.25s 后才被下一次观察器扶正——用户可见 ≤0.25s 停顿抖动） | 恢复闸未释放前不回写（`else if synthWindow != nil` 分支原样保留） |

两处同用恢复闸作豁免条件：闸在 `exitSynthWindow` 设置、传输重启后首个非 `.paused`
拍释放——豁免窗恰为落定窗；用户此刻真按暂停，闸释放后下一拍即被接受（延迟一次
落定窗，不可感知）。**指示偏差说明**：round 2 指示「只改测试」；纯测试修法只剩
削弱「退出后恢复播放」断言一条路（等于把生产可见的恢复抖动钉成合法），与钉测
纪律相悖，故按「如果两次里再红，继续修」的验收条款做了最小生产豁免。请控制者
对这两处豁免做合入裁定；如不同意，还原 `ZoomEditorWindow.swift` 两处 hunk 即可
（测试侧改动独立成立，但验收「全量连续两次 808/0」无法达成）。

### 变异与验收

- 变异：`playbackTick` 合成窗分支改「退出立即触发」（`if true || advanced >= …`）→
  「窗内观察到渐进推进（不是立即跳到窗尾）」红（下游切换/恢复断言连带红——虚拟
  时钟塌缩成实时直通，播放头冲到 4.46）→ 还原后绿。
- 验收：单测 3+6 次（两轮各 3 次起步，第二轮 6 次）全绿；全量**连续两次**
  `808/0`（含录制态配乐、原生暂停去抖、seek 出窗恢复等既有钉测全绿）。
- 本轮全量总计 5 次：808(1 flake) → 修复后 808 / 808。

### 顾虑 1 裁定确认

`testTransformValidateAndCodable` 仍能区分「野值钳到界」：`offsetX: -9 → -2`、
`offsetY: 9 → 2`（远超新界的野值钳到界），另有 `testTransformOffsetRangeExtendsToTwo`
的 `2.5 → 2`（超界钳）与 `1.5` 保留（界内不钳）双向覆盖——无需动作，已确认。

## Round 3：恢复闸豁免加 0.5s 有限上界（提交 `18dd2f6`）

评审 g2（Important，控制者裁定采用「选项 b 廉价加固」）：round 2 的两处暂停豁免
（ticker 去抖分支 + 0.25s 观察器）以「恢复闸未释放」为豁免条件且**无上界**——用户
真暂停落在 `player.play()` 之后、传输真正起播之前的瞬态（或落在下一拍 30Hz 观察
之前）时，此后每拍都走豁免分支早退，闸释放检查（位于 `.paused` 早退分支之后的普通
路径里）永不可达 → 闸永不释放 → 暂停被无限期忽略（`isPlaying` 恒 true、播放头钉在
窗尾、ticker 空转），需任意 app 侧交互才恢复。

### 改了什么（`ZoomEditorWindow.swift`）

1. 新增纯函数判定 + 上界常量：`exemptsSynthExitResumePause(sinceWall:nowWall:pendingSeek:)`
   / `synthExitResumeExemptionLimit = 0.5`——豁免成立 = 闸持有中（锚点非 nil）且持有
   墙钟 < 0.5s 且无在飞 seek（pending 分支已前置，此条件为显式防御）；锚点缺失不豁免
   （保守）。超过 0.5s 后停止豁免，照常接受暂停（两拍去抖语义保持）。0.5s ≫ 实测
   落定窗（几十 ms），负载下复活 round 2「模型自己恢复被误判暂停」竞态的概率可忽略。
2. 两处豁免点都改走该判定（ticker 去抖分支 + 观察器回写分支）。
3. 墙钟锚点 `synthExitResumeSinceWall` 随闸设置（`exitSynthWindow`），并在四处清闸点
   同步清零：双轴追上释放 / `seek(to:)` 清闸 / `enterSynthWindow` 重入 / 未跟踪跳变
   （`resetSynthPlaybackState` 亦覆盖）。
4. 测试缝：`synthExitResumePlayheadForTesting` / `synthExitResumeSinceWallForTesting` /
   `pendingSeekSourceForTesting`（闸持有态的确定性构造、检查与回拨）。

### 测试（+4，全量 808 → 812）

- `PlaybackClockTests.testSynthExitResumePauseExemptionPredicateBoundToHalfSecond`：
  纯函数表钉——无锚点不豁免、在飞 seek 不豁免、界内豁免、恰 0.5s 与超界不豁免。
- `InspectorPanelModelTests.testSynthExitResumeGatePauseExemptionIsBoundedToHalfSecond`
  （核心钉测）：真实播放器构造闸持有态——夹具 `[0,1)+frozen@1(0.5)+[1,4)`，起播穿越
  进入窗首后**睡到窗尾前 60ms，再无让出紧拍**到退出（闸设置发生在测试自己的手动拍里，
  主 actor 全程不让出 → 真实 ticker/观察器无法穿插、闸不会被提前释放）；紧拍返回后
  同步段内立即 `player.pause()` 锁死源（双轴追不上，闸持有态稳定，正是 g2 卡死形态），
  等恢复 seek 落定（`pendingSeekSource` 清零）并把锚点前推回「刚设置」消除轮询耗时。
  断言：0.5s 内两拍 `.paused` 被豁免（`isPlaying` 保持 true）；回拨锚点 0.6s 后两拍
  去抖**接受**（`isPlaying == false`，ticker 由下一拍 guard 停表）。
- `testSynthExitResumeSeekClearsWallClockAnchor`：seek 清闸 → 闸与锚点同步 nil。
- `testSynthExitResumeReleaseClearsWallClockAnchor`：双轴追上释放 → 锚点同步 nil
  （不断言 isPlaying：异常负载下即使上界过期、暂停被接受，ticker guard 也清闸）。

### 变异验证

豁免判定去掉上界（`return true`，锚点非 nil 即豁免）：
```
InspectorPanelModelTests.swift:1274: error: ... testSynthExitResumeGatePause
ExemptionIsBoundedToHalfSecond : XCTAssertFalse failed - 闸持有 > 0.5s：豁免失效，
用户真暂停被接受（g2）
Executed 1 test, with 1 failure
PlaybackClockTests.swift:1725/1727: error: ... 恰在上界 → 不豁免 / 超界 → 不豁免（g2 上界）
Executed 1 test, with 2 failures
```
还原后复绿（46/0 + 24/0）。

### 命令与输出

```
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test \
  -project Hummingbird.xcodeproj -scheme Hummingbird -destination 'platform=macOS' \
  -derivedDataPath .build [-only-testing:...]
```
- 定向：`InspectorPanelModelTests` **46/0**、`PlaybackClockTests` **24/0**。
- 全量连续两次（最终树，提交 `18dd2f6`）：
```
第 1 次：Executed 812 tests, with 0 failures (0 unexpected)  TEST SUCCEEDED
第 2 次：Executed 812 tests, with 0 failures (0 unexpected)  TEST SUCCEEDED
```

### 顾虑与注记

1. **观察器豁免的 pending 子句**：裁定条件「闸持有墙钟 < 0.5s 且 `pendingSeekSource
   == nil`」在观察器处生效时，恢复 seek 在飞（pending 未清）的瞬态窗内观察器**不豁免**、
   会照常回写 `isPlaying`——若观察器恰逢落定窗内触发，会短暂把模型主动恢复写成「已停
   止」（round 2 原竞态的一个窄子窗，≤0.25s 后被下一次观察器扶正的抖动，非死锁）。
   实测落定窗几十 ms、观察器 0.25s 步进，概率与影响均小于被消除的 g2 死锁；ticker 侧
   因 pending 分支前置不受影响。如需彻底闭合，可让观察器豁免只带墙上界不带 pending
   子句（一行改动），由控制者裁定。
2. **紧拍循环的行为依赖**：核心钉测依赖「主线程被占满时 AVPlayer.currentTime 不推进」
   的实测行为（探针实证：紧拍期间 src 恒 0.800）——它保证闸设与锁源之间零空窗；同时
   紧拍期间任何 `.paused` 都不会误计数（闸持有豁免/pending 前置）。若未来 macOS 行为
   变化使紧拍期间时间照走，测试会以「闸未设置/提前释放」红（而非假绿），可发现。
3. 报告者曾误将新测试写进 `PlaybackClockTests` 后又在重写中整类误删——已从 HEAD
   逐字节恢复该类（diff 仅剩 +新增，无既有测试改动），最终 `git diff --stat`：
   两文件 +198/−2，其中 −2 为 `.paused` 豁免分支的条件替换行。

### Round 3 补记：观察器豁免只看墙上界（提交 `4d7c8a3`）

控制者裁定采纳 Round 3 顾虑 1 的「一行改动」：观察器豁免**去掉 pending 子句**、
只看墙上界（<0.5s，自闸设置起算）。理由：0.5s 已把豁免总时长封顶——挂起的 seek
超过 0.5s 落地属病态场景，届时接受暂停的可感知代价远小于 0.25s 的恢复抖动；而带
pending 子句的现实现会在「恢复 seek 在飞」瞬态窗内回写 `isPlaying = false`，随后
ticker 的 `guard isPlaying` 停表——用户可见的恢复抖动。

改动：
- `exemptsSynthExitResumePause` 去掉 `pendingSeek` 参数（ticker 侧语义不变——
  pending 前置分支本就先于 `.paused` 判定）；ticker 与观察器两处豁免点共用两参判定；
- 纯函数表钉同步：去掉 pending 用例，改钉「闸刚设置（含在飞 seek 期间）→ 豁免」；
- 核心钉测（>0.5s 接受）保持绿——墙上界语义不变；无既有测试变红。

变异验证：判定回到**无界豁免**（round 2 原态，`return true`）→
```
InspectorPanelModelTests.swift:1274: error: ... testSynthExitResumeGatePause
ExemptionIsBoundedToHalfSecond : XCTAssertFalse failed - 闸持有 > 0.5s：豁免失效，
用户真暂停被接受（g2）
Executed 1 test, with 1 failure
```
还原复绿。注：本钉测的接受由 ticker 两拍去抖驱动（33ms 必然先于 0.25s 观察器），
「仅观察器去界」的变异对 tick 驱动的钉测不可观测——观察器站点与本判定共用同一
上界，无界豁免即覆盖该站点；观察器与 ticker 的区分输入（pending）恰是本次删除项。

验收：定向 46/0 + 24/0；全量连续两次 **812/0** TEST SUCCEEDED。

## 格线复刻：时间线秒级穿透 + 帧级行为级 + 刻度高度微调（提交 `f8cb014`）

Task 19b（jy.png + 02.png 双参照，brief 见 `2026-12-04-gridlines-brief.md`，全文见
`2026-12-04-gridlines-report.md`）。三项：

1. **秒级格线穿透轨道区**（jy.png）：细分刻度位置竖向格线，ruler 底 → 视图底、1px、
   `secondaryLabelColor` alpha 0.10，画在最底层——被片段内容覆盖，只在空白轨道区可见。
2. **帧格线（行为级，无参照）**：`pxPerFrame ≥ 6` 启用（fps 取 `effectiveFPS`：`.source`→30、
   改档按档）——标尺细分切逐帧刻度（1px × 4pt）、轨道区逐帧格线 alpha 0.06；主刻度与标签
   不变。待帧级参照图校准。
3. **刻度高度微调**：主 10→14pt、细分 5→7pt；**主刻度阶梯与选档规则零改动**。

未决落地：细分密度维持 major/5（02.png 的 major/15-16 密细分差异记账）。随附最小修正申明：
`tickTimes` 枚举上界补 `offset`（旧循环 zoom>1 平移后右半 ruler/格线空白；offset=0 序列与旧
实现逐条相同）。

测试：`TimelineGridlineTests` 10 条（阈值 on/off、步长切换、枚举含平移补齐、格线几何、高度
常量、effectiveFPS）+ `testTimelineGridlinesSnapshot` 两张快照（`2026-12-04-gridlines.png`
major=1s 档 / `2026-12-04-framegrid.png` pxPerFrame=8.33；暗底平铺离屏渲染，音频子行逐列亮度
断言即变异靶：去格线绘制 0/0 红 → 还原 158/238）。RED 8 断言红 → GREEN → 变异 2 红。
全量 **823/823 绿**（基线 812 + 11）；改动文件零新增警告（5 条既有警告逐一对照基线实证）。
待真机验证：暗色下两种格线可辨度/观感密度、alpha 取值。

### 格线复刻补记：密度地板（格线批复审 Minor 1，提交 `2b11e36`）

超长素材全览（`rulerInterval` 回退 120s 档、minor=24s）细分像素间距无下界——3 小时
/1000pt ≈2.22pt，约 450 条全高 1px 线 alpha 0.10 叠成灰洗。修法：`gridlineMinSpacingPx
= 4` + `shouldDrawGridlines(minorSpacingPx:)` 纯函数，绘制侧 `minor × pxPerSec < 4pt`
时跳过**穿透轨道区**的格线；标尺短刻度保留（7pt 高仅占标尺带、密集时呈梳齿，不造成
满带灰洗）。帧级不受影响（pxPerFrame ≥ 6 > 地板恒画）。

钉测 4 条：阈值常量、正常缩放 16.7pt 画 + 边界 4、超长档 2.22/3.99 跳过 + 70min
5.71 画（实测值用例）、帧级 6pt 恒画。红证/变异：阈值恒 true → 2 断言红 → 还原绿。
定向 14/14；全量 **836/836 绿**（832 + 4）；零新增警告。注：70min/1000pt 实测 5.71pt
≥ 4pt 仍会画（约 175 条）——如需覆盖 70min 场景地板需提至 ~6pt，按复审建议取 4pt。

### 格线复刻补记（裁定修订）：密度地板 4pt → 6pt（提交 `8345b81`）

控制者裁定修订：4pt 地板下用户实际参照场景（70 分钟素材 / 1000pt 全览，细分
24s ≈5.71pt）仍会画 ≈175 条全高线，灰洗未消除 → 提至 **6pt**。

- 70min（5.71）不画 / 3h（2.22）不画 / 正常缩放（16.7pt）照画 / 帧级
  （pxPerFrame ≥ 6，细分间距 == pxPerFrame）恒画——覆盖全部举证边界；
- 钉测同步：常量 6、边界 6 画 / 5.99 不画、70min 改「不画」；正常缩放与帧级恒画保留；
- 变异：阈值恒 true → 3 断言红（2.22/5.99/5.71）→ 还原复绿。

定向 14/14；全量 **849/849 绿**（多源合入后基线 845 + 4）；零新增警告。
