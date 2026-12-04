# Task 18b 补充说明：音频混音与消除原声（原声音量接线 + 预览配乐）

计划外追加的小批（用户确认：消除原音 = 原声静音/音量调节，非 AI 人声分离）。先读整分支评审的 I5 相关记录：/Users/adder.chia/programs/github/screenRecorder/docs/superpowers/reviews/2026-12-03-final-review.md

## 现状与缺口

- **导出**：配乐+配音混音已生效（muxAudioTracks 按轨音量）；但**原声滑杆不接进导出**——`render()` 签名没有 `sourceVolume`，内部 `editDocument` 恒按默认 1 构造（整分支评审既有缺陷确认）。
- **预览**：源声按 100% 播（不受滑杆控制）、配乐完全不播（只在录配音时播）。
- 两条音频路径的消费面：pitch 离线路径**已消费** `editDocument.sourceVolume`（OfflineZoomRenderer.swift:1565-1569）；reader PCM 路径需核实（`scaledAudioSample` :334 存在，是否已在主渲染循环中以 sourceVolume 调用）。

## 要求

### 1. 原声音量接进导出（既有缺陷修复）
- `OfflineZoomRenderer.render` 加 `sourceVolume: Double = 1` 参数（带默认，既有调用零改动）→ 构造 `editDocument` 时传入 → 两条音频路径按各自现有机制消费：
  - pitch 离线路径：已消费 `editDocument.sourceVolume`，参数穿透即生效；
  - reader PCM 路径：**先核实**现有代码是否已应用 sourceVolume（`scaledAudioSample` 的调用点）；未接则接入（逐样本乘 `sourceVolume`），已接则确认乘的是 `editDocument.sourceVolume`（参数穿透即可）。
- `renderZoom`（RecordingListViewModel）与 `ZoomRendering` 缝：按 Task 6/10c 的既定模式加参数（协议要求 + extension 缺省转发 + 生产覆写；三个测试假件零改动）。
- `ZoomEditorModel.export()` 传 `document.sourceVolume`。

### 2. 预览原声音量
`ZoomEditorModel.setSourceVolume` 与初始装载时同步 `player.volume = sourceVolume`（0…1；合成窗内 player 暂停不受影响）。原声拉到 0% = 消除原声。

### 3. 预览配乐（把 Task 11 的录制期配乐扩展为常态）
- 有 `backgroundMusic` 时：播放中播配乐（循环、音量 = `music.volume`、入点 = `musicStartOffset(playhead:duration:)`——与导出 loop-from-0 口径一致）。
- 生命周期与既有播放状态同步：暂停 → 配乐 pause；seek → 按 `musicStartOffset` 重定位；进入合成窗 → **配乐继续播**（导出语义：合成窗只静源声，配乐铺满全程——这是与源声的关键区别）；停播/关窗/删配乐 → 停。
- 与配音录制的关系：录制时播配乐是既有行为（I5），**复用同一个播放器**，不叠加第二个；改配乐音量时同步。
- 既有 `testVoiceoverMusicFollowsSeekPauseAndStop` 等测试的语义保持在录制态成立；本任务把跟随范围扩展到非录制态。

### 4. UI 文案
- 原声行 `.help` 更新：「0% = 消除原声，导出与预览一致」；
- 配乐行说明改为「预览与导出均生效，循环铺满成片」。

## 测试

1. pitch 路径振幅随 sourceVolume：复用静音窗测试的探针模式（`testPitchAudio…` 同款夹具），断言 sourceVolume 0.5 时正常段幅值 ≈ 半振幅（对照 1.0）。
2. reader PCM 路径若接入了 sourceVolume：同探针断言；若核实后确认既有代码已消费（只需参数穿透），说明即可。
3. `renderZoom` 透传：假件/参数断言（参照 destinationURL 透传的既有测法）。
4. 预览原声：模型级——`setSourceVolume(0.3)` 后 `player.volume == 0.3`；`loadMediaInfo`/草稿装载后同步。
5. 配乐跟随扩展：非录制态——播放中配乐播、暂停配乐停、seek 重定位、合成窗内继续播（与源声相反）、删配乐停。沿用 `testVoiceoverMusicFollowsSeekPauseAndStop` 的真实 AVAudioPlayer 模式。
6. 变异验证：`renderZoom` 去掉 sourceVolume 透传 → 振幅/透传测试红。

## 约束

- 基线 794 全绿（最后提交 1f06f4b）；提交前全量 + 定向。
- 中文注释/提交信息；只动 `OfflineZoomRenderer.swift`、`RecordingListViewModel.swift`、`ZoomEditorWindow.swift` 与两个测试文件。
- 既有钉测不改期望值（I5 配音配乐测试的语义保持）。
- 分支：直接在 **master** 上做（本批已合并，这是后续小批），或从 master 切 `feat/audio-mix` 小分支——选后者，完成后走 finishing 流程。
- 不碰录音器语义（I5 保留）、不做 AI 人声分离（用户已裁定排除）、不碰视频轨。
- 先提交再写报告。报告：`.superpowers/sdd/` 目录已删，写到 `docs/superpowers/reviews/2026-12-04-audio-mix-report.md`。

## 回报（15 行内）

Status / 提交 SHA / 一行测试总结（含全量次数）/ 变异验证结果 / 顾虑 / 报告路径。