# Task 18b 报告 — 音频混音与消除原声（原声音量接线 + 预览配乐）

日期：2026-12-04。分支 `feat/audio-mix`，提交 `05e39cc`（基线 `1f06f4b` 794 全绿）。

## 结论

- **导出**：`OfflineZoomRenderer.render` 加 `sourceVolume: Double = 1`（默认参数，既有调用零改动），
  两处 `EditDocument` 构造（`validatedDocument` / `editDocument`）传入；**先核实**：reader PCM 路径
  此前已消费 `editDocument.sourceVolume`（`appendAudio` :1565 → `scaledAudioSample` 逐包缩放），
  pitch 离线路径已消费（:1231 → 逐帧增益）——本次只需参数穿透即两条路径全接通（0 = 消除原声）。
  `ZoomRendering` 缝按 Task 6/10c 三件套加第四重载（协议要求 + extension 缺省转发丢 `sourceVolume`
  落 destinationURL 变体 + `OfflineZoomRendererService` 覆写真转发）；全部既有测试假件零改动。
  `renderZoom` 加参透传（缺省 1）；`export()` 传 `document.sourceVolume`。
- **预览原声**：`sourceVolume` 加 `didSet` 统一同步 `player.volume`（滑杆/草稿装载/undo/redo/
  编辑闸回填一切写路径都接）；init 直赋不触发 didSet → init 尾部显式同步。0% 即预览静音。
- **预览配乐**：录制期配乐（规格 B8/I5）扩为常态——`beginPlayback` 经 `ensurePreviewMusicPlayer()`
  缺位补建并起播（循环、音量 = music.volume、入点 `musicStartOffset`）；seek 重定位、暂停停、
  播放中导入即起播、删配乐/关窗/片尾停；**合成窗内继续播**（`enterSynthWindow` 按新增
  `voiceoverMusicOwned` 标记分派：录制态保持 round 4「窗内静音」钉测语义，常态预览跨窗续播——
  导出语义合成窗只静源声）。复用同一播放器实例，不叠加第二个。
- **UI**：原声行 `.help("0% = 消除原声，导出与预览一致")`；配乐行说明改「预览与导出均生效，
  循环铺满成片」。

## 测试（+6，全量 800/0）

命令：`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test -project
Hummingbird.xcodeproj -scheme Hummingbird -destination 'platform=macOS' -derivedDataPath .build`

| # | 测试 | 钉什么 |
|---|---|---|
| 1 | `OfflineZoomRendererTests.testRenderSourceVolumeScalesAudioAmplitudeOnBothPaths` | pitch 路径（speed 2 clips）与 reader PCM 路径（无 clips）各渲染 1.0 / 0.5 / 0 三档：0.5 ≈ 半振幅（同位对比消 AAC 噪声，容差 0.06）、0 = 探针全静音；探针取中段（≥0.2s 离端、0.5s 淡入淡出窗外） |
| 2 | `OfflineZoomRendererTests.testProductionSeamForwardsSourceVolume` | existential → 生产实现真转发（destinationURL 同款覆盖缺口缝）：sourceVolume 0 → 成片 0.3/1.0/1.7s 三探针全静音 |
| 3 | `RecordingListViewModelTests.testRenderZoomForwardsSourceVolumeToSeam` | 假件参数断言：透传 0.3、缺省 1、destinationURL 恒 nil |
| 4 | `InspectorPanelModelTests.testSetSourceVolumeSyncsPreviewPlayerVolume` | 滑杆同步 + 越界钳制 |
| 5 | `InspectorPanelModelTests.testDraftLoadSyncsPreviewPlayerVolume` | init 全字段装载 + `loadMediaInfo` 迁移装载两分支 |
| 6 | `InspectorPanelModelTests.testPreviewMusicFollowsPlaybackOutsideRecording` | 非录制态全生命周期：起播/音量、seek 重定位、暂停停（实例保留复用）、暂停态 seek 只重定位、合成窗内继续播、拖出窗续播、删配乐停 |

全量跑三次均 `Executed 800 tests, with 0 failures`（含 stash 往返后的最终树一次）；四条录制态
配乐钉测（`testVoiceoverMusicFollowsSeekPauseAndStop` / `…ResumesWhenSeekLeavesSynthWindow…` /
`…InsideSynthWindowKeepsItPaused` / `testNativePauseDuringRecordingPausesVoiceoverMusic`）原期望
不动、全绿。

## 变异验证（TDD：模型侧三条先 RED 后 GREEN；GREEN 后五处反向变异全红）

| 变异 | 结果 |
|---|---|
| `renderZoom` 去掉 sourceVolume 透传（回落 destinationURL 变体） | 透传钉测 2 断言红 |
| `render` 的 `editDocument` 构造丢 sourceVolume | 两路径振幅 + 生产缝共 7 断言红（0.49 ≠ 0.24 等） |
| `beginPlayback` 去掉 `ensurePreviewMusicPlayer()` | 预览配乐 XCTUnwrap 红（播放器缺位） |
| `enterSynthWindow` 回 unconditional pause | 仅新断言「合成窗内配乐继续播」红，四条录制态钉测保持绿 |
| `sourceVolume` 去 didSet | 滑杆/装载 4 断言红（init 显式同步仍在，正确分离） |

## 零新增警告（改动文件 grep，与基线 build 逐类对比）

基线（stash 后）与改后（pop 后）同 kinds 同 counts：
```
   1 OfflineZoomRenderer.swift: warning: consider using asynchronous alternative function
   1 OfflineZoomRenderer.swift: warning: initialization of immutable value 'fileChannels' was never used
   1 OfflineZoomRenderer.swift: warning: no calls to throwing functions occur within 'try' expression
   1 ZoomEditorWindow.swift:   warning: 'allowedFileTypes' was deprecated in macOS 12.0
   2 ZoomEditorWindow.swift:   warning: reference to captured var 'self' in concurrently-executing code
   1 ZoomEditorWindow.swift:   warning: variable 'self' was written to, but never read
```
（全部位于本次未触碰的函数：`renderPitchPreservedAudio` / `importMusic` 兼容分支 /
`loadFilmstrip` / `loadWaveform` / `saveCoverFrame`；`RecordingListViewModel.swift` 两轮均零警告。）

## 顾虑 / 范围注记

1. **录制态 vs 常态的合成窗配乐行为刻意二分**（`voiceoverMusicOwned`）：brief 要求「合成窗内
   继续播」与四条 round 4 钉测「窗内静音」直接冲突（钉测模拟录制态但 `isRecordingVoiceover`
   为 false，二者共享同一播放器无法用现有状态区分），按「既有钉测不改期望值」约束以起播路径
   标记区分。真机听感上两种状态在定格/倒放段配乐表现不同；若产品上要统一为「继续播」，
   需裁掉两条 round 4 钉测（本轮约束禁止）。
2. **`renderClip`（导出片段）不透传 sourceVolume**：brief 只列 `renderZoom`/`export()`；片段导出
   既有文档语义为「该片段画面 + 其原声」，原声音量滑杆对其仍无效（既有口径未动）。如需一致，
   一行加参即可（缝重载已带 destinationURL + sourceVolume）。
3. 预览配乐的**听感**（混音主观质量、与源声叠加）按惯例留真机验收；自动化覆盖的是模型级
   接线与导出振幅。
