# 修复轮报告 — 整分支评审 3600572..b286194（feat/02png-editor-functions）

日期：2026-12-03。执行顺序：C1 → C2 → M2/M3 → I1 → I2 → I3 → I4 → I5 → I6。
测试命令（全轮统一）：
```
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test \
  -project Hummingbird.xcodeproj -scheme Hummingbird \
  -destination 'platform=macOS' -derivedDataPath .build [-only-testing:<Target/Class/test>]
```

基线报告：769 测试。最终全量：**780 tests, 0 failures**（新增 11 条；I1 为扩展现有测试）。

---

## C1 — 波纹删除部分覆盖定格段：整段被删 / 删多 / 关键帧错位
提交：`1c0746b`

改动（`ScreenRecorder/Sources/Core/EditDocument.swift` `removingOutputRange`）：
- 相交的定格段不再 `continue` 整段丢弃；按选区切前/后两段，各自以窗口外长度作
  `frozenDuration`（保留 `sourceStart/reversed`，`validate` 收口 speed=1、退化源区间）。
- 关键帧平移改为**实际输出时长变化** `旧 outputDuration − 新 outputDuration`（不再
  `hi − lo`），删除窗口内帧丢弃、右侧按实际缩短量平移；整帧保留只改 `outputTime`。

新增测试（`ScreenRecorderTests/EditDocumentTests.swift`）：
- `testRippleDeleteInsideFrozenSegmentSplitsIt`：定格段内删 [2.5,3) → 0.5s+2s 两段、
  7→6.5s、右侧帧 6→5.5、`sourceTime` 仍映射源 3。
- `testRippleDeleteAcrossNormalFrozenBoundary`：跨 A|定格边界删 [1.5,2.5) → 6.0s、帧→5.0。
- `testRippleDeleteFullyCoversFrozenSegment`：跨定格双侧裁切 [1.5,5.5) → 3.0s、帧→2.0。
命令/输出：`-only-testing:HummingbirdTests/EditDocumentTests` → 33 tests, 0 failures。

---

## C2 — movingSeam 关键帧波纹与画面不自洽（丢帧 + 来回拖左漂）
提交：`cc9f70c`

改动（`EditDocument.swift`）：
- 新增 `reanchoredKeyframes(_:from:to:)` 内容锚定助手：每帧取旧文档
  `sourceTime(forOutputTime:)`，再用新文档 `outputTime(forSourceTime:)` 求新位置；
  源内容不可见 → 丢弃。等速相接内缝（⌘B 分割后常态）画面不变 → 帧不动。
- 定格段帧：源时间常量、`outputTime(forSourceTime:)` 无法寻址定格段 → 按片段内偏移
  重锚到同一冻结点（同 `sourceStart`）的前/后定格段；落在被删静帧窗口 → 丢弃。
  倒放段帧：镜像映射段首（源=sourceEnd）可能给错位置 → 保守保持原 `outputTime`
  钳到新时长，注释说明。
- `removingOutputRange` / `insertingClip` / `trimmedClip` / `movingSeam` 统一改用该助手：
  改为「先建空关键帧文档 → validate → 重锚 → 赋值」。`rippledKeyframes` 删除（无调用）。
- 同步改计划 Task 5 的接口/测试/算法表述（`docs/superpowers/plans/2026-11-22-02png-editor-functions.md`）。

测试（`EditDocumentTests.swift`）：
- `testMovingSeamShiftsKeyframes`（**既有期望本身错误，按评审推翻**）：相接内缝拖到源 3 →
  两帧 [4,7] 原位；再往返 3→5→7 仍 [4,7]（旧实现变 [3]）。
- 新增 `testMovingSeamWithSourceGapReanchorsKeyframes`：旧文档 `源[0,4)+[6,10)`（8s），
  接缝左移到源 5 → 10s，旧 @5（源 7）→ 新 @7，内容自检 `sourceTime(@7)=7`。

变异验证：临时把 `movingSeam` 改回「被裁窗长」逻辑：
```
testMovingSeamShiftsKeyframes failed: ("[5.0]") != ("[4.0, 7.0]")
往返后 ("[3.0]") != ("[4.0, 7.0]")   ← 复现持续左漂
TEST FAILED
```
恢复后 `EditDocumentTests` 34 tests, 0 failures。

---

## M2 — seek 不清合成窗退出闸
提交：`3100e04`

`ZoomEditorWindow.seek(to:)` 现在**任何情况**都清 `synthExitResumePlayhead/Source`
（此前仅 `synthWindow != nil` 时 `resetSynthPlaybackState()`）。
无独立自动化测试：闸状态为 `private`，构造「闸持有期间 seek」需要暴露内部状态且强时序；
I4 新增的 ticker 端到端测试覆盖闸的正常保持/解除路径。改动为评审指定的一行修复。

## M3 — ⇧⌘T 命中与定格/倒放相邻的接缝
提交：`3100e04`

`nearestSeam` 循环内跳过 `EditDocument.isSeamAdjacentToSynthesized(seam, clips:)`（与 UI
把手同口径）。新增 `TransitionCycleTests.testNearestSeamSkipsSeamsAdjacentToSynthesized`
（4 段文档中缝 1/2 邻接定格 → 返回缝 3，循环转场落到缝 3）。
`-only-testing:HummingbirdTests/TransitionCycleTests` → 2 tests, 0 failures。

---

## I1 — 镜像（flipH）在预览零效果
提交：`ba46359`

`ZoomEditorWindow.centerPane`：`.scaleEffect(x: t.scale * (t.flipH ? -1 : 1), y: t.scaleY ?? t.scale)`
（与导出 `applyingFrameTransform` 的 `scaledBy(x: scale * (flipH ? -1 : 1))` 同口径）。

扩展 `EditorSnapshotTests.testPreviewMatchesExportCompositionOrder`：新增 flipH 分支，
期望矩阵按导出实现现算（`translation → rotated → scaledBy(x:-1.5,y:0.6)`），断言
a/b/c/d 与导出同形且 a<0、d>0。
变异验证：临时把预览改回 `x: t.scale` →
```
镜像 a (1.477) != (-1.477)；镜像 b (0.260) != (-0.260)；a 符号翻转失败
TEST FAILED
```
恢复后通过。

---

## I2 — 变换关键帧污染音频车道（画/拖/删/同刻吞帧）
提交：`b7a4904`

- `ZoomTimelineStrip`：新增 `nonisolated static volumeKeyframeEntries(_:)`（只返回
  `volume != nil` 的帧 + 原数组下标）；绘制与 `nearestKeyframeIndex` 均改用它。
- `ZoomEditorWindow`：
  - `addKeyframe(at:volume:)` 改走 `upsertingKeyframe(.volume, ...)`：同刻已有帧（含纯变换帧）
    → 并入 `volume`；无帧才新建。
  - `moveKeyframe` 查找条件加 `$0.volume != nil`；`removeKeyframe` 先判 `keyframes[index].volume != nil`。

测试：
- `EditDocumentTests.KeyframeModelTests.testAudioLaneOnlyTouchesVolumeFramesAndMergesAtSameTime`：
  0.4s 纯 scale 帧 → 同刻加 volume 并入同帧（scale+volume 共存）；0.7s 纯 rotation 帧拖动/删除
  均无操作；`volumeKeyframeEntries` 仅返回音量帧且下标为原数组下标。
- `ZoomTimelineGeometryTests.testAudioLaneKeyframeEntriesExcludeTransformOnlyFrames`：
  纯变换帧不进入音频车道过滤结果。
`KeyframeModelTests` 2/0、`ZoomTimelineGeometryTests` 17/0。

---

## I3 — 纯视频（无音轨）源上定格/倒放/变速导出必败
提交：`204d4d8`

`OfflineZoomRenderer.render`：
- `needsPitchPreservedAudio = !audioTracks.isEmpty && clips.contains{...}`：无音轨完全不进
  离线音频渲染器（不 `AVAudioFile(forReading:)`、不建 audio input）。
- 会话锚点：`(nil,nil)` 且 `stretchAudioAppender == nil` 先置 `.invalid`，随后用合成帧计划
  首帧兜底（`synthPlan.first`）；计划为空且无候选锚点才抛 `noRenderableSamples`。原「计划首帧
  min」逻辑并入同一处，前导定格/倒放路径不变。

新增测试 `OfflineZoomRendererTests.testPureVideoSourceWithSynthesizedClipsExports`：
`EditorMovieFixture` 纯视频 fixture（断言无音轨）+ 全倒放 → 导出成功、时长 1.0s、无音轨；
前导定格 + 普通段 → 1.0s、视频轨自 0 起。
`-only-testing:HummingbirdTests/OfflineZoomRendererTests` → 36 tests, 0 failures。

---

## I4 — 合成窗播放缺端到端 ticker 接线测试
提交：`adaf2b0`

新增（`InspectorPanelModelTests`，真实 AVPlayer + 手动 `playbackTick()`，真实 30Hz Timer 同跑）：
- `testTickerEntersAdvancesSwitchesAndExitsSynthWindows`：夹具 `[normal, frozen 0.5s,
  reversed [1,2), normal]`（定格窗尾紧邻倒放窗）。轮询 tick 断言：从窗首 1.0 进入 → 虚拟时钟
  推进 → 直接切到相邻倒放窗（仍在播）→ 窗尾退出到普通段且播放头不退回（恢复闸/钳制）→
  `isPlaying` 保持。
- `testTickerTreatsNativeDragAcrossSynthWindowAsSeek`：播放中直接 `player.seek` 越过定格窗
  （未跟踪跳变）→ 下一拍不得判穿越，播放头跟随拖动落点、不暂停、不回到窗首 1.0。

变异验证：删除未跟踪跳变分支的 `entrySuppressed = true`：
```
XCTAssertNil failed: "(start: 1.0, end: 1.5, reversed: false)" - 未跟踪跳变不得被误判为穿越合成窗
XCTAssertGreaterThan failed: ("1.0") is not greater than ("2.0")
TEST FAILED
```
恢复后 `InspectorPanelModelTests` 33 tests, 0 failures。

---

## I5 — 录配音时听不到配乐（规格 B8）
提交：`a681f8b`

`ZoomEditorWindow`：
- 新增 `voiceoverMusicPlayer` / `voiceoverMusicAccessStop`。
- `startVoiceoverMusicPlayback()`：经既有 `resolveMusicAccess()`（全程持有 security-scoped），
  `AVAudioPlayer(contentsOf:)`、`numberOfLoops = -1`、`volume = music.volume`、
  `currentTime = musicStartOffset(playhead:musicDuration:)`、`play()`。无配乐/解析失败 → 无操作。
- `stopVoiceoverRecording()` / `prepareForClose()` 停止并释放访问；`removeMusic()` 录制中停止；
  `setMusicVolume` 同步 `player.volume`。
- 纯函数 `ZoomEditorModel.musicStartOffset(playhead:musicDuration:)`（按配乐时长取模）。

测试 `InspectorPanelModelTests.testVoiceoverMusicStartOffsetWrapsByTrackDuration`：
0→0、3→3、15→3、12→0、负值/NaN→0、时长为 0/∞→0。播放本体留真机（报告已说明）。

---

## I6 — 新增 UI 文案未进英文表
提交：`ede51e8`

- `en.lproj` / `zh-Hans.lproj` 各新增 **76** 个键（新增行数 78 = 76 键 + 注释 + 空行，两表一致）；
  含 `_剪辑` = `_edited`、`_片段` = `_clip`（`_缩放` 已有）。覆盖本批新增的检查器标签/标题/
  工具栏 help/配音行/录屏限制说明/未实现占位等。
- 变量字面量改为显式本地化（SwiftUI `Text(String)` / `.help(String)` 走 verbatim 不查表）：
  - `ZoomInspectorControls`：`Text(LocalizedStringKey(label))`、
    `InspectorIconButton`/`stepperButton`/`AlignButtonRow` 的 `.help(LocalizedStringKey(...))`。
  - `ZoomEditorWindow`：`disabledTool` 的 `.help(LocalizedStringKey(help))`、配音按钮三元
    help、圆角样式三元 help、`disabledInspectorTab` 的 `Text(LocalizedStringKey(title))`。
- 验收：
  - `plutil -lint` 两表均 OK；键数 480/480。
  - 新增键数 76 = 两表各新增 76 键；抽查 14 个键（位置大小/等比缩放/缩放 X/缩放 Y/圆角/
    混合/定格时长/配音/录制配音/重置画面变换/水平镜像/顺时针旋转 90°/_剪辑/_片段）在两表均存在。
- 说明：交错插值字符串（如「共 N 段 · 源裁切 Xs」）未拆格式键——其 LocalizedStringKey 需
  与运行时插值格式一致，单独处理价值低；非插值可见文案已全覆盖。范围限定在
  ZoomEditorWindow / ZoomInspectorControls（含两者复用的编辑器既有标签），未扫其它模块。

---

## 测试总览
```
Executed 780 tests, with 0 failures (0 unexpected)
```
基线 769 → 780（+11 新增；C2 改一条既有错误期望；I1 扩展现有测试）。

变异验证已完成：C2（movingSeam 改回窗长 → 红）、I1（去 flipH → 红）、I4（删
`entrySuppressed` 未跟踪跳变赋值 → 红）。

---

# 补充修复：控制者复跑打回 — 原生暂停判定 vs 进行中的 seek（提交 `323bbcf`）

## 现象与根因
控制者复跑：779 过 / 1 失败——`testTickerTreatsNativeDragAcrossSynthWindowAsSeek`
（旧第 747 `XCTAssertTrue(model.isPlaying)` 等）。根因为**生产 bug**（不止测试时序）：
`playbackTick` 的原生暂停判定（`player.timeControlStatus == .paused`）未排除
「模型自己的 seek 还在飞」。`togglePlay()` → `settlePlayhead()` → `seek(to:)` →
`seekPlayer`（设 `pendingSeekSource`）→ `player.seek` → `player.play()`；seek 未落定的
一拍里播放器可能是 `.paused`，ticker 当拍就把 `isPlaying` 置 false 并停表——用户按播放
可能立刻自己停。

## 改动（`ZoomEditorWindow.swift`）
1. **pending seek 前置**：把 `if pendingSeekSource != nil { … return }` 分支移到
   `.paused` 判定**之前**（分支内 `playerPausedTickCount = 0`），并在注释中写明原因。
2. **两拍去抖**：新增 `playerPausedTickCount`；连续 2 拍 `.paused`（且无 pending seek）
   才接受为用户暂停；任一拍非 `.paused` 清零。清零点：`beginPlayback`（恢复播放）、
   `endPlayback`、`seek(to:)`、`enterSynthWindow`、pending 分支。
3. 测试：`testNativePauseIsAcceptedWithinOneTickAndRateNotRewritten` 改名/改为
   `testNativePauseIsAcceptedAfterTwoTicksAndRateNotRewritten`（先轮询到 `.paused`
   落定，再连拍接受；ticker 不得写回 rate）。
4. 脆测修复：`testTickerTreatsNativeDragAcrossSynthWindowAsSeek` 去掉固定
   `sleep(120ms)/sleep(80ms)`，改为轮询：seek 落定（currentTime≈0.5）→ 播放器真正开播
   （`timeControlStatus != .paused || rate > 0`，≤2s）→ 轮询播放头推进以建立
   `lastPlaybackSourceTime`；其余断言（进入/推进/窗尾退出/原生拖动按 seek）不变。
5. 新增确定性回归测试 `testModelSeekInFlightIsNotMistakenForNativePause`：播放器已
   `.paused` 时发起模型 seek（pending 同步置位、完成回调异步），同一轮同步连拍两拍 →
   `isPlaying` 必须保持；pending 落定后原生暂停仍须被接受（防「永远不停」）。

## 变异验证
- **去掉 pendingSeekSource 前置**（pending 条件加 `&& player.timeControlStatus != .paused`）：
  ```
  testModelSeekInFlightIsNotMistakenForNativePause failed:
  XCTAssertTrue failed - seek 在飞期间的 .paused 不得被当成原生暂停（否则按播放会自己停）
  TEST FAILED
  ```
  （旧脆弱测试在复跑机偶发、在本机单次变异可能仍绿；新确定性测试必红。）
- **去抖计数改为 1 拍**：`testModelSeekInFlight...` 与两拍暂停测试**仍绿**——说明本机上
  pending 前置已足够覆盖该竞态；去抖仍按裁定保留（`play()` 到真正开播之间偶发一拍
  `.paused` 的场景在慢机/真机仍需要）。

## 验收
- `-only-testing:HummingbirdTests/InspectorPanelModelTests` → **35 tests, 0 failures**。
- 全量连续两次：
  ```
  第 1 次：Executed 781 tests, with 0 failures (0 unexpected)  TEST SUCCEEDED
  第 2 次：Executed 781 tests, with 0 failures (0 unexpected)  TEST SUCCEEDED
  ```
- 提交：`323bbcf fix: 原生暂停判定忽略进行中的 seek 并加两拍去抖（按播放可能被自己的 seek 停掉）`
  （仅 `ZoomEditorWindow.swift` + `InspectorPanelModelTests.swift`）。

---

# 修复 round 3 — C2 复审 PARTIAL（A–E）

范围复审：C1 / M2 / M3 / I1–I6 ADDRESSED；C2 PARTIAL + 新发现同主题不一致。按 A→E 各自独立提交。

## A（Important）— 重锚助手在倒放片段上退步：改回内容锚定
提交：`f4b3f54`
- `reanchoredKeyframes` 删除「倒放段保持原位钳制」分支：所有非定格帧统一走
  旧 `sourceTime(forOutputTime:)` → 新 `outputTime(forSourceTime:)`。
- 边界特判：倒放段首帧源 == `sourceEnd`（半开区间不认领）→ `sourceEnd.nextDown`
  再映射（误差 1 ulp）。**正向段终点**额外优先**精确源映射**（源边界通常与下一段首帧
  相接，插入/删除后的新位置在下一段起点；无认领才退 nextDown）——此项由全量回归发现
  （`testFreezeInMiddleOfClipSplitsInsertsAndShiftsKeyframes` 期望 @5→8，nextDown 误落
  4.999…），后续提交 `fee1af1` 修正。
- 新测试 `testReversedKeyframesReanchorThroughContentBeforeIt`：倒放段前删除/插入/裁剪/
  接缝移动 4 例 + 倒放段首帧（源=sourceEnd）例；每例断言新 `sourceTime(帧.t)` 仍等于旧帧
  源时间（内容不变），旧实现会停原位。
- 变异验证：恢复「倒放段保持原位」→ 该测试 **5 处断言红**（3.0≠2.5、3.0≠4.0、
  3.0≠2.5、3.0≠2.5、0.0≠1.0），TEST FAILED。

## B（Important）— 恰在旧 outputDuration 的帧被丢弃
提交：`dfcb38c`
- `reanchoredKeyframes` 顶部：`frame.t >= 旧 outputDuration − 1e-9` → 新 `outputDuration`。
- 新测试 `testEndOfTimelineKeyframeIsKeptByAllRippleOperations`：删除/插入/裁剪/接缝移动
  四种操作，帧 @4（旧末尾）分别落 3 / 5 / 3 / 3.5（新末尾），均不再为空。

## C（Minor）— 定格段两次部分删除错锚
提交：`06250a1`
- `reanchoredKeyframes` 新增参数 `frozenOutputRemap: ((TimeInterval) -> TimeInterval?)?`：
  定格帧按调用方提供的**成品时间真实波纹**映射（窗内 nil、右侧实际位移、左侧不变），
  不再用 `kept.first/last` 从前后时长反推。四个调用点各自传闭包：
  删除（lo/hi + 实际 shift）、插入（插入点 + 实际增量）、裁剪（真实裁剪窗列表，逆序
  逐窗）、接缝移动（旧边界 + 总时长 delta）。删除不再使用的 `frozenClipRanges`。
- 新测试 `testFrozenKeyframesSurviveTwoPartialDeletions`：同一冻结点先删 [1.5,2)、
  再删 [2.5,3)；断言两次后帧序列 [0.5,1.2,1.7,2.6]——@1.7 留原位（旧首/尾推断会错锚到
  1.2），删除窗内帧丢弃，剩 3 个同源定格段。

## D（Minor）— 录配音时暂停/拖时间线配乐不同步
提交：`4e318fc`
- 新增 internal 测试缝：`voiceoverMusicPlayerForTesting`；`startVoiceoverMusicPlayback`
  / `stopVoiceoverMusicPlayback` / `repositionVoiceoverMusic` / `pauseVoiceoverMusic` /
  `resumeVoiceoverMusic` 由 private 改 internal（录音本体需麦克风权限，测试不可达）。
- 接线：`endPlayback` 与 ticker 接受原生暂停 → `pauseVoiceoverMusic()`；
  `seek(to:)`（含 scrub/step/关键帧跳转）→ `repositionVoiceoverMusic()`（保持播放状态、
  `musicStartOffset(playhead, duration)` 口径、音量不变）；`enterSynthWindow` → pause；
  `beginPlayback` 普通分支 / `exitSynthWindow` 恢复分支 → resume（先重定位再 play）。
- 新测试 `testVoiceoverMusicFollowsSeekPauseAndStop`：真实 `AVAudioPlayer` + 3s 静音
  caf 夹具 + bookmark；断言起播/音量、seek 后 currentTime==1.0、暂停态 seek 不起播且
  重定位到 2.0、resume 续播、stop 后播放器释放。

## E（控制者裁定修）— 位置偏移复合顺序：导出与预览不一致
提交：`3e323ce`
- `OfflineZoomRenderer.applyingFrameTransform`：偏移平移移到构造序列**最前**
  （`T(offset)` → `T(mid)` → R → S → T(−mid)）；CG 后乘/点映射逆序下等于
  「居中/缩放/旋转/回中之后，最后在画布坐标系平移」，与预览最外层 `.offset` 同口径。
  这是**导出几何修正**（旧行为是偏移先被镜像/旋转/缩放带偏）；既有像素用例无 offset
  断言，未改任何既有期望。
- 新测试 `testFrameTransformOffsetAppliesInCanvasSpace`：200×100 画布中心白点求质心；
  offsetX=0.2 → x=140（旧实现同值）；flipH → 仍 140（旧实现 59.5≈−40px）；scale 1.8 +
  rotate 30° → 仍 140±1.5（旧实现 161.9）。
- 变异验证：恢复旧顺序 → flipH (59.5≠140) 与旋转缩放 (161.88≠140) 两断言红，TEST FAILED。

## 验收
- 定向：`EditDocumentTests` 37/0、`FreezeReverseDocumentTests` 10/0、
  `OfflineZoomRendererTests` 37/0、`InspectorPanelModelTests` 36/0（合并跑 110/0 与 47/0）。
- 全量**连续两次**（最终树）：
  ```
  第 1 次：Executed 786 tests, with 0 failures (0 unexpected)  TEST SUCCEEDED
  第 2 次：Executed 786 tests, with 0 failures (0 unexpected)  TEST SUCCEEDED
  ```
  中间曾出现 1 红（FreezeReverse 边界，A 的 nextDown 与正向段终点冲突）——已由
  `fee1af1` 修复并复跑两次全绿。
- 提交：`f4b3f54`(A) `dfcb38c`(B) `06250a1`(C) `4e318fc`(D) `3e323ce`(E)
  `fee1af1`(A 边界回归修复)。
