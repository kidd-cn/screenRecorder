# Phase B-1：合成播放器 + 辅助片段生成（多源预览）

前置：Phase A 已合并（模型多源 + 导出多源，865 测试全绿）。本期让**多源文档的预览**用合成播放器播放，画面与成片时间轴一致。**单源文档的预览路径完全不动**（既有播放测试与行为零变化）——多源预览是本期新增的另一条路径。

## 策略：按文档分流，单源零风险

- `document.mediaSources.isEmpty && clips.allSatisfy { $0.sourceID == nil }` → 既有路径（AVPlayer 播源文件 + ticker/合成窗，完全不变）；
- 否则（多源文档）→ 合成路径（本期新增）：`AVPlayer(playerItem: AVPlayerItem(asset: composition))`，播放头 = 播放器时间 = 成品时间，无需源↔成品映射、无需合成窗墙钟（定格/倒放由辅助片段表达）。

## 要交付

### 1. 辅助片段生成器（新文件 `ScreenRecorder/Sources/Core/MultiSourceComposition.swift`）

```swift
enum HelpersegmentKind { case frozen /* 静帧 */, reversed /* 逆序 */ }
struct HelperSegmentRequest: Hashable {
    let sourceURL: URL          // 已解析
    let sourceStart: TimeInterval
    let sourceEnd: TimeInterval
    let speed: Double
    let kind: HelpersegmentKind
    let duration: TimeInterval  // frozen：frozenDuration；reversed：源区间长度
}
final class HelperSegmentStore {
    /// 缓存目录：`FileManager.temporaryDirectory/…/MultiSourceHelpers/<sha256(request)>.mp4`
    /// 命中直接返回；未命中离线生成（静帧：单帧视频；逆序：逆序解码重排，复用导出侧倒放解码
    /// 逻辑的思路，但输出为独立文件），生成后原子落盘。
    func segmentURL(for request: HelperSegmentRequest) async throws -> URL
}
```
- 静帧视频：目标尺寸按来源方向、时长 = `duration`、帧率 30；
- 逆序视频：源区间 `[sourceStart, sourceEnd)` 逆序、时长 = `(sourceEnd−sourceStart)/speed`、帧率 30；
- 生成失败 → 抛错（调用方回退：该片段在预览中按「不可用」处理，画面黑但在时间线上占位——**不阻塞播放**）。

### 2. 合成构造器（同文件，async）

```swift
/// 用 A-1 的 compositionPlacements 构造可预览/可播放的合成。
static func buildPreviewComposition(document: EditDocument,
                                     resolution: EditSourceResolution,
                                     helpers: HelperSegmentStore) async throws -> AVMutableComposition
```
- 按 placements 顺序：普通片段 → `insertTimeRange` 源区间到视频轨 + `scaleTimeRange`（speed≠1）；定格/倒放 → `helpers.segmentURL` 生成后插入整段；音轨：普通片段插入其来源音轨（speed≠1 同样 scaleTimeRange）；定格/倒放**不插音频**（静音窗语义）；
- 视频轨尺寸/帧率：首来源的自然尺寸（设计决定 1）；不同尺寸来源交给播放器 aspect-fit（预览近似，导出为权威）；
- 相邻 insert 的时间轴连续（`scaleTimeRange` / insert 后按 `placement.outputStart` 校验，误差 > 1e-6 → 报告）。

### 3. 模型预览切换（ZoomEditorWindow.swift）

- `ZoomEditorModel`：新增 `private var previewCompositionPlayer: AVPlayer?` 与 `isMultiSourceDocument` 判定；
- 多源文档激活时：构建合成（异步，带「正在准备预览…」状态）→ 用 `AVPlayer(playerItem:)` 替换预览播放器；`seek(to:)` 直接 seek 合成；播放/暂停直接控制；`playbackTick` 的合成窗逻辑在合成路径下**不启用**（`synthWindow` 恒 nil）；30Hz ticker 仍保留（关键帧动画平滑 + 变速预览 rate 逻辑复用）；
- 编辑导致文档变化 → 防抖（~300ms）重建合成；重建期间保持旧播放器可播（不黑屏）；重建完成后按当前播放头 seek 并保持播放状态；
- `prepareForClose` 停播并清理临时合成；
- **单源路径**：所有既有字段与调用保持原样（`isMultiSourceDocument == false` 时行为逐位不变）。

### 4. 预览音量
- 合成播放器：`player.volume = sourceVolume`；配乐预览沿用既有 `voiceoverMusicPlayer`（播放中播配乐，与 A 批的同步逻辑一致）。

## 测试

1. `buildPreviewComposition` 时序钉测：双源 + 变速 + 定格 + 倒放文档 → 合成时长 == `outputDuration`（±1e-3）、视频轨段数 == placements 数、定格段音频缺失；
2. `HelperSegmentStore`：静帧请求 → 文件存在且时长正确；逆序请求 → 文件存在且首帧 ≈ 源区间末帧（像素探针）；缓存命中不重生成（mtime 不变）；
3. 模型分流：单源文档 `isMultiSourceDocument == false`（既有播放测试全绿即证明零变化）；多源文档 → 合成播放器非 nil、`seek(to:)` 后播放器时间 == 目标（±0.05s）；
4. 重建防抖：连续两次编辑只重建一次（可用注入时钟/计数假件）；
5. 失败回退：辅助片段生成抛错 → 预览仍能播放（该段黑场）、不崩。

## 约束

- 分支 `feat/multisource-phase-b`（自 master 切出）；基线 865 全绿。
- 只动 `ZoomEditorWindow.swift`（预览分流与重建）、新文件 `MultiSourceComposition.swift`、测试文件；不碰导出（A 批已完成）、不碰素材库 UI（B-2）。
- 既有钉测不改期望值；单源路径若有任何既有测试变红 → **停下来报告**（本期的硬约束是单源零漂移）。
- 构建成功、零新增警告（grep 贴报告）、全量无回归。先提交再写报告 `docs/superpowers/reviews/2026-12-05-multisource-b1-report.md`。
- 报告列「待真机验证」：多源预览的音画同步、合成重建时的观感（是否黑屏/卡顿）、辅助片段生成耗时。

## 回报（15 行内）

Status / 交付四条各一行状态 / 提交 SHA / 测试总结（含全量次数与变异结果）/ 顾虑 / 报告路径。