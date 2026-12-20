import AVFoundation
import AVKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 纯逻辑缝（无头钉测面：ZoomEditorLogicTests 消费）

/// 编辑器纯逻辑（P9/T18）：分段修改统一闸、拖端点邻居钳制、九宫格映射、预估大小。
/// 不持有任何 UI/IO 状态——SwiftUI 模型（ZoomEditorModel）与测试共用同一执行点。
enum ZoomEditorLogic {
    /// 新增段最短时长（秒）：拖端点/新增的 UI 级下限（validate 硬约束是 `start < end`，
    /// 此下限只为交互可用性——过短段不可拖拽操作）。
    static let minimumSegmentDuration: TimeInterval = 0.1

    /// 分段修改统一闸（T18 钉测 testSegmentEditGoesThroughValidate）：编辑器的**所有**
    /// 修改路径（增/调档/九宫格/拖端点/删）经此处 → `ZoomSegment.validate`（排序/钳制/
    /// 去重叠保留先者）后才允许落库/存草稿/进渲染——「先 validate 再存/再用」的单一
    /// 执行点（缩放渲染编排边界另有一道幂等闸）。
    static func applyEdit(_ current: [ZoomSegment],
                          edit: (inout [ZoomSegment]) -> Void) -> [ZoomSegment] {
        var next = current
        edit(&next)
        return ZoomSegment.validate(next)
    }

    /// 默认新增段跨度（半 span）：引用 `AutoZoomState.holdDuration`（保持时长 1.0s）
    /// 作交互缺省——不另造魔法数（编辑器 UX 缺省与实时缩放的保持段同尺度）。
    static func defaultSegmentSpan(around time: TimeInterval,
                                   sourceDuration: TimeInterval) -> (start: TimeInterval, end: TimeInterval) {
        var start = max(0, time - AutoZoomState.holdDuration)
        var end = time + AutoZoomState.holdDuration
        if sourceDuration.isFinite, sourceDuration > 0 {
            end = min(end, sourceDuration)
            start = min(start, max(0, end - minimumSegmentDuration))
        }
        return (start, end)
    }

    /// 拖端点提案钳制（UI 交互层；validate 是硬闸，本函数保证编辑段在去重叠后存活）：
    /// 入点 ≥ max(0, 前段 end)、出点 ≤ 后段 start（半开相邻合法——`validate` 首尾相接
    /// 不算重叠），再收敛最短段长；邻居间隙不足最短段长时占满间隙（间隙 ≤ 0 的退化
    /// 段由 validate 丢弃）。`validate` 去重叠保留先者——跨界拖拽若不钳会被当重叠丢弃
    ///（交互语义是钳制不是静默删除）。
    static func clampedDrag(proposedStart: TimeInterval, proposedEnd: TimeInterval,
                            previousEnd: TimeInterval?,
                            nextStart: TimeInterval?) -> (start: TimeInterval, end: TimeInterval) {
        let lower = max(0, previousEnd ?? 0)
        let upper = nextStart ?? .infinity
        var start = min(max(proposedStart, lower), upper)
        var end = min(max(proposedEnd, start), upper)
        if end - start < minimumSegmentDuration {
            if upper - lower >= minimumSegmentDuration {
                end = min(max(end, start + minimumSegmentDuration), upper)
                start = end - minimumSegmentDuration // 上限约束优先：出点贴界、入点回压
            } else {
                start = lower
                end = upper
            }
        }
        return (start, end)
    }

    /// 九宫格 → 归一化缩放中心。`row` 0 = **视觉顶行**；`column` 0 = 左列。`ZoomSegment.center`
    /// 为 CI 画布 y 向上口径（实时点击喂入同一翻转：y = 1 − 屏幕比例，y = 1 是画面顶，
    /// `CaptureController.feedZoomClick` 同款）——视觉顶行映射 y = 5/6，底行 y = 1/6。
    static func ninePatchCenter(row: Int, column: Int) -> CGPoint {
        let clampedRow = min(max(row, 0), 2)
        let clampedColumn = min(max(column, 0), 2)
        return CGPoint(
            x: (2 * CGFloat(clampedColumn) + 1) / 6,
            y: (2 * CGFloat(2 - clampedRow) + 1) / 6)
    }

    /// `ninePatchCenter` 逆映射（九宫格当前格高亮）：取 center 所属格（越界钳到角格）。
    static func ninePatchCell(for center: CGPoint) -> (row: Int, column: Int) {
        let column = min(2, max(0, Int((center.x * 3).rounded(.down))))
        let row = min(2, max(0, Int(((1 - center.y) * 3).rounded(.down))))
        return (row, column)
    }

    /// 预估导出大小（字节，近似值——UI 标注「预估」）：源码率 × 有效时长 × 编码系数。
    /// - 源码率 = sizeBytes / sourceDuration（brief 公式字面形态：size ÷ 源时长）；
    /// - 有效时长 = 源时长——缩放分段**不改时间线**（OfflineZoomRenderer 类注释
    ///   「音画时间线不动」：分段只改画面、输出时长与源逐帧一致，Task 17 真实渲染
    ///   夹具钉测时长一致），故无「分段裁剪后时长」可扣；
    /// - 编码系数：h264 = 1.0（同族重编码、同分辨率帧率，均值码率近似持平的基准档）；
    ///   hevc = 0.65（等观感质量下 HEVC 较 H.264 省 30–40% 码率的行业经验中值）。
    ///   fps/maxHeight 档的降尺寸效应不入模（预估面无源分辨率探针；输出恒标注「预估」）。
    /// 退化输入（size ≤ 0 / 时长非正或非有限）→ 0（UI 显示 —）。
    static func estimatedExportBytes(sourceSizeBytes: Int64,
                                     sourceDuration: TimeInterval,
                                     codec: VideoCodec) -> Int64 {
        guard sourceSizeBytes > 0, sourceDuration.isFinite, sourceDuration > 0 else { return 0 }
        let sourceBitrate = Double(sourceSizeBytes) / sourceDuration
        let codecFactor: Double = codec == .hevc ? 0.65 : 1.0
        return Int64((sourceBitrate * sourceDuration * codecFactor).rounded())
    }
}

// MARK: - 播放时钟纯逻辑（Task 15：无头钉测面）

/// 播放头单拍推导（Task 15 修复既有缺陷）：periodic 观察器/播放 ticker 拿到的是
/// **播放器源时间**，而播放头在**成品时间轴**——两者在有剪切点 / 变速 / 倒放时不等。
/// 本函数把源时间经文档映射成播放头，并给出必要的 seek（被剪掉区间跳过、接缝纠偏）。
enum PlayheadTick {
    /// 纠偏阈值（秒）：实际播放器位置与期望源位置偏差超过此值才 seek（沿用既有逻辑）。
    static let seekTolerance: TimeInterval = 0.15

    /// 未经模型跟踪的源时间跳变判定（纯函数）：播放器**原生传输控件**拖动不经过模型的
    /// `seek(to:)`（不设 `pendingSeekSource`），播放中拖过合成段时，下一拍源时间会大幅
    /// 跳变——不能当成「连续播放穿越了窗起点」，否则会把用户拖到的位置强行重播合成段。
    /// 正常 30Hz 推进每拍 ≈ 1/30s，远小于 `threshold`（默认 0.5s）；模型自己的 seek
    /// （`pendingSeek != nil`）恒不算跳变。
    static func isUntrackedJump(previousSource: TimeInterval?, currentSource: TimeInterval,
                                pendingSeek: TimeInterval?,
                                threshold: TimeInterval = 0.5) -> Bool {
        guard pendingSeek == nil, let previousSource,
              previousSource.isFinite, currentSource.isFinite else { return false }
        return abs(currentSource - previousSource) > threshold
    }

    static func update(sourceTime: TimeInterval, actualPlayerTime: TimeInterval,
                       document: EditDocument) -> (playhead: TimeInterval, seekToSource: TimeInterval?) {
        let outputDuration = max(document.outputDuration, 0)
        guard sourceTime.isFinite else { return (0, nil) }

        // 源时间被某个保留片段认领 → 成品播放头 = 文档映射（钳进成片时长）。
        if let mappedOutput = document.outputTime(forSourceTime: sourceTime) {
            let playhead = min(max(mappedOutput, 0), outputDuration)
            // 期望源位置由成品播放头反查（映射真源；正常片段上往返恒等）。
            let expectedSource = document.sourceTime(forOutputTime: playhead) ?? sourceTime
            let needsSeek = actualPlayerTime.isFinite
                && abs(actualPlayerTime - expectedSource) > seekTolerance
            return (playhead, needsSeek ? expectedSource : nil)
        }

        // 源落在被剪掉的区间：跳到「最近的后续保留片段」起点（含定格段的冻结点——
        // 定格段不认领源时间，但它的冻结点是下一个可播放的画面）。
        var outputCursor: TimeInterval = 0
        for clip in document.clips {
            let clipOutputStart = outputCursor
            outputCursor += clip.displayDuration
            if clip.sourceStart >= sourceTime {
                // 该片段的第一帧源时间：定格 = 冻结点；倒放 = 源区间**尾部**（倒放从
                // sourceEnd 往 sourceStart 播）；正向 = sourceStart。
                let firstSource: TimeInterval
                if clip.frozenDuration != nil {
                    firstSource = clip.sourceStart
                } else if clip.reversed {
                    firstSource = clip.sourceEnd
                } else {
                    firstSource = clip.sourceStart
                }
                return (min(max(clipOutputStart, 0), outputDuration), firstSource)
            }
        }
        // 源越过最后一个保留片段（尾部剪掉区 / 越界）→ 停在成片末尾，由调用方收播。
        return (outputDuration, nil)
    }
}

/// 预览播放速率（Task 16）：播放头（成品轴）经文档映射到源时间，取所在片段速度。
/// 播放器 `rate` 必须按当前片段速度设置，否则变速段预览以 1× 播放、与成片不一致。
/// 纯函数（无片段 / 播放头越界 → 1）。
enum PreviewPlaybackRate {
    static func desired(playhead: TimeInterval, document: EditDocument) -> Float {
        guard playhead.isFinite,
              let source = document.sourceTime(forOutputTime: playhead),
              let speed = document.speed(atSourceTime: source),
              speed.isFinite, speed > 0 else { return 1 }
        return Float(speed)
    }

    /// 是否应把 `player.rate` 写成目标速率（Task 16 评审 Important 修复）。
    /// **只在播放器确实在播时写**：对已暂停的 AVPlayer 赋非 0 rate 等于重新起播，
    /// 原生悬浮控件暂停后会立刻被 30Hz ticker 抢回。暂停态只更新模型侧缓存。
    static func shouldWrite(playerRate: Float, desired: Float,
                            isPlayerPlaying: Bool) -> Bool {
        guard isPlayerPlaying else { return false }
        return abs(playerRate - desired) > 1e-6
    }
}

/// 合成段（定格 / 倒放）播放时钟（Task 15）：进入合成窗后播放器暂停，播放头由墙钟
/// 虚拟推进；`window(containing:)` 判定成品时间是否落在合成窗内（半开区间）。
struct SynthPlaybackClock {
    /// 进入合成窗时的墙钟与成品时间锚点。
    let anchorWall: TimeInterval
    let anchorOutput: TimeInterval

    /// 墙钟 `nowWall` 对应的成品时间（自锚点线性推进，不回退）。
    func advanced(nowWall: TimeInterval) -> TimeInterval {
        anchorOutput + max(nowWall - anchorWall, 0)
    }

    /// 成品时间 `t` 所在的合成窗（定格段 → `reversed == false`——定格是静帧，即使旧草稿
    /// 残留 reversed 标记也按定格处理；倒放段 → 其 reversed 标记）；`[start, end)` 半开
    /// 口径（与 `mutedOutputWindows()` 同类区间），窗外 / 非合成段 → nil。
    static func window(containing t: TimeInterval, document: EditDocument)
        -> (start: TimeInterval, end: TimeInterval, reversed: Bool)? {
        guard t.isFinite, t >= 0 else { return nil }
        var outputCursor: TimeInterval = 0
        for clip in document.clips {
            let start = outputCursor
            let end = outputCursor + clip.displayDuration
            outputCursor = end
            let isFrozen = clip.frozenDuration != nil
            guard isFrozen || clip.reversed else { continue }
            if t >= start, t < end {
                return (start, end, isFrozen ? false : true)
            }
        }
        return nil
    }

    /// 连续播放的**成品轴穿越**检测（纯函数）：本次推进 `previousPlayhead → mappedPlayhead`
    /// 穿过了某个合成窗起点（`start > previous` 且 `start <= mapped + ε`）→ 返回最早的
    /// 窗起点；否则 nil。必须看区间而非只看 `mappedPlayhead` 所在的窗：定格段的零长源
    /// 区间不被源映射认领（源过冻结点后被下一段认领，映射直接跳到窗后）；倒放段的镜像
    /// 映射会让播放头从窗首跳到窗尾甚至窗前——单点 `window(containing:)` 都会漏窗。
    static func nextSynthEntry(previousPlayhead: TimeInterval, mappedPlayhead: TimeInterval,
                               document: EditDocument) -> TimeInterval? {
        guard previousPlayhead.isFinite, mappedPlayhead.isFinite else { return nil }
        let epsilon = 1e-6
        var outputCursor: TimeInterval = 0
        var entry: TimeInterval?
        for clip in document.clips {
            let start = outputCursor
            outputCursor += clip.displayDuration
            guard clip.frozenDuration != nil || clip.reversed else { continue }
            if start > previousPlayhead + epsilon, start <= mappedPlayhead + epsilon {
                if entry == nil || start < entry! { entry = start }
            }
        }
        return entry
    }

    /// 连续播放的**源区间穿越**检测（纯函数，镜像映射的兜底）：播放器源时间正向跨入某个
    /// 倒放片段的源区间（`clip.sourceStart ∈ (previousSource, source + ε]`）→ 返回该倒放
    /// 窗的成品起点；否则 nil。倒放段的源时间↔成品时间映射是镜像的，成品轴可能跳变/倒退
    /// （甚至「倒放段＋后接正向段」时成品轴穿越条件不成立），此规则保证倒放内容仍从窗首播。
    static func nextReversedSourceEntry(previousSourceTime: TimeInterval?,
                                        sourceTime: TimeInterval,
                                        document: EditDocument) -> TimeInterval? {
        guard let previousSourceTime, previousSourceTime.isFinite, sourceTime.isFinite,
              sourceTime > previousSourceTime else { return nil }
        let epsilon = 1e-6
        var outputCursor: TimeInterval = 0
        for clip in document.clips {
            let start = outputCursor
            outputCursor += clip.displayDuration
            guard clip.frozenDuration == nil, clip.reversed else { continue }
            if clip.sourceStart > previousSourceTime + epsilon,
               clip.sourceStart <= sourceTime + epsilon {
                return start
            }
        }
        return nil
    }

    /// 窗尾恢复闸（纯函数）：退出合成窗后，AVPlayer 默认容差 seek 可能落在窗尾边界**前**
    /// 的样本上（源映射回到窗内）。闸保持期间播放头钳在窗尾、**且源轴兜底穿越判定也暂停**
    ///（否则源轴 `nextReversedSourceEntry` 会绕过成品轴闸重新进入倒放窗）。
    /// 解除条件：成品播放头已到窗尾 **且** 源时间已追到恢复点（`resumeSource`；nil = 不校验源）。
    static func holdsSynthExitResume(resumePlayhead: TimeInterval?, resumeSource: TimeInterval?,
                                     playhead: TimeInterval, source: TimeInterval) -> Bool {
        guard let resumePlayhead else { return false }
        let playheadReached = playhead >= resumePlayhead - 1e-6
        let sourceReached: Bool
        if let resumeSource {
            sourceReached = source.isFinite && source >= resumeSource - 1e-6
        } else {
            sourceReached = true
        }
        return !(playheadReached && sourceReached)
    }
}

/// 倒放覆盖层帧缓存值（NSCache 只收 class；CGImage 为 CoreFoundation 类型）。
private final class OverlayFrame: NSObject {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

/// 多源预览准备状态（Phase B-1 评审 round 1）：显式三态，避免「合成未就绪/失败」
/// 静默死锁——未就绪期间播放按钮不启动、UI 明示原因，失败可重试。
enum PreviewPreparationState: Equatable {
    /// 合成播放器可用（首次构建成功 / 重建期间旧播放器仍可播）。
    case ready
    /// 首次合成构建中（暂无播放器可播）。
    case preparing
    /// 首次合成构建失败且自动重试一次仍失败（暂无播放器可播）。
    case failed(String)
}

/// 播放器画质档（E 批 Task 4）：原画 = 不设限（源分辨率解码）；流畅 = 解码分辨率
/// 上限 1080p（解码减负档）。注：brief 原文指定 `AVPlayerItem.preferredForwardVideoFrameDuration`
/// （iOS/tvOS 专属 API），macOS SDK 无此成员——以 macOS 10.13+ 的
/// `preferredMaximumResolution` 等价承接「解码减负」语义。
enum PlaybackQuality: String, CaseIterable {
    case full
    case smooth

    /// 下拉显示文案（中英双语经本地化表；字符串插值不查表，逐串包装——MenuBar 先例）。
    var displayName: String {
        switch self {
        case .full: return NSLocalizedString("原画", comment: "播放器画质档：原画")
        case .smooth: return NSLocalizedString("流畅", comment: "播放器画质档：流畅")
        }
    }

    /// 应用到 item 的解码分辨率上限：`.full` = .zero（不设限）；`.smooth` = 1080p。
    var preferredMaximumResolution: CGSize {
        switch self {
        case .full: return .zero
        case .smooth: return CGSize(width: 1920, height: 1080)
        }
    }
}

// MARK: - 编辑器模型（时间线窗状态真源）

/// 时间线窗状态（P9/T18）：源片 AVPlayer 预览 + 播放头 + 分段表（全部修改经
/// `ZoomEditorLogic.applyEdit` 统一闸后落库并即时存草稿）+ 导出参数档位。
/// 播放器/时长探针只在主 actor 触达；草稿持久化经列表模型（`loadDraft`/`saveDraft`，
/// 两侧各过一道 validate）。
@MainActor
final class ZoomEditorModel: ObservableObject {
    /// 编辑的成片（预估大小取其 sizeBytes；播放/草稿/导出均挂其 URL）。
    let item: RecordingFileMetadata
    /// 源片播放器（AVPlayer 预览真源——播放头在**成品时间轴**，periodic 观察器每拍
    /// 校正：成品时间 → 源时间映射，播放器实际位置偏离映射源时间 > 0.15s 即校正——
    /// clip 接缝处的源跳变由此实现，时间线无空洞、播放天然连续）。
    let player: AVPlayer
    private let listViewModel: RecordingListViewModel
    private var timeObserver: Any?

    // MARK: 多源合成预览（Phase B-1）

    /// 单源判定（brief 口径）：媒体池为空**且**全部片段无来源引用 → 既有路径。
    /// 其余一律走合成路径（多源预览是本期新增的第二条路径，单源行为逐位不变）。
    var isMultiSourceDocument: Bool {
        !(mediaSources.isEmpty && clips.allSatisfy { $0.sourceID == nil })
    }

    /// 预览播放器真源：多源 → 合成播放器；单源 → 既有源片播放器（原样）。
    /// 视图只读本属性，单源路径拿到的仍是同一个 `player` 实例。
    var activePlayer: AVPlayer { previewCompositionPlayer ?? player }

    /// 合成预览路径判定（真机黑屏修复 round 2 语义）：多源文档，或**活动合成会话**
    /// （已建合成播放器；文档其后降级单源也继续走合成路径——重建产出单源构成照常
    /// `replaceCurrentItem`，比切回旧源播放器更平滑，行为等价：合成就是成品时间线）。
    /// 播放路由与重建门走本判定；`isMultiSourceDocument` 只保留给「文档形态」查询
    ///（单源且无会话 → 既有路径逐位不变）。
    var usesCompositionPlayback: Bool {
        previewCompositionPlayer != nil || isMultiSourceDocument
    }

    /// 合成播放器（多源文档；nil = 尚未构建完成 / 单源文档）。
    /// @Published：首次构建时创建**一次**；此后重建只换 currentItem（实例不变——
    /// AVPlayerView 换 player 实例后视频层不跟随是真机黑屏根因，音频不依赖视频层
    /// 所以照响）。
    @Published private(set) var previewCompositionPlayer: AVPlayer?
    /// 正在准备/重建合成预览（重建期旧播放器可播；UI 轻量状态）。
    @Published private(set) var isPreparingPreview = false
    /// 多源预览准备状态（评审 round 1：未就绪/失败显式化，杜绝静默死锁）。
    @Published private(set) var previewPreparation: PreviewPreparationState = .ready
    /// 辅助片段生成器（可注入测试假件；默认内容寻址临时缓存）。
    private let helperStore: HelperSegmentStore
    /// 合成播放器的 periodic 观察器（原生传输控件起播检测；ticker 仍是播放中的唯一写者）。
    private var compositionTimeObserver: Any?
    /// 文档变化防抖重建任务（300ms；连续编辑只建一次）。
    private var previewRebuildTask: Task<Void, Never>?
    /// 构建代次（旧代次完成即丢弃——编辑已产生新文档）。
    private var previewBuildGeneration = 0
    /// 合成路径的模型 seek 在飞目标（ticker 在此期间不读播放器旧位置）。
    private var pendingCompositionSeek: TimeInterval?
    /// seek 完成回调代次（只处理最后一次 seek 的落定）。
    private var compositionSeekToken = 0
    /// 媒体池 security-scoped 访问的释放闭包（合成播放期间持有）。
    private var previewSourceAccessStop: (() -> Void)?
    /// 已安装合成对应的输入（clips + mediaSources）——未变化不重建。
    private var installedPreviewInput: PreviewCompositionInput?
    /// 防抖间隔（测试可缩短；生产 300ms）。
    var previewRebuildDebounceForTesting: TimeInterval = 0.3
    /// 测试缝：媒体池来源解析注入（默认走 `resolveSourceURLs` 的 security-scoped 书签）。
    var previewSourceResolutionProviderForTesting:
        (() -> (resolution: OfflineZoomRenderer.EditSourceResolution, stop: () -> Void)?)?
    /// 测试缝：合成构造注入（恒失败/自定义构造；默认走 `MultiSourcePreviewComposition`）。
    var previewCompositionBuilderForTesting:
        ((EditDocument, OfflineZoomRenderer.EditSourceResolution, HelperSegmentStore)
            async throws -> AVMutableComposition)?
    /// 测试缝：成功构建次数（防抖/缓存钉测）。
    private(set) var previewBuildCountForTesting = 0
    /// 测试缝：构建尝试次数（含失败与自动重试——失败状态钉测）。
    private(set) var previewBuildAttemptCountForTesting = 0

    /// 合成重建的输入签名（只含影响合成结构的字段——关键帧/画面变换不改轨道）。
    private struct PreviewCompositionInput: Equatable {
        let clips: [EditClip]
        let mediaSources: [EditMediaSource]
    }

    // MARK: 播放时钟状态（Task 15：定格/倒放合成窗 + 30Hz ticker）

    /// 播放 ticker（主运行循环 `.common` 模式，1/30s）。CADisplayLink 自 macOS 14 才有，
    /// 部署目标 13.0 → 用 Timer。播放期间**唯一**写 `playhead` 的地方（关键帧动画 30Hz
    /// 平滑，替代前 0.25s 观察器的 4Hz 顿挫）。
    private var playbackTicker: Timer?
    /// 连续观察到播放器 `.paused` 的拍数（原生暂停去抖）：连续 2 拍才接受为用户暂停。
    /// `play()` 到真正开播之间可能有一拍 `.paused`，单拍判定会把刚起播的播放停掉；
    /// 2 拍 ≈ 66ms，用户感知不到。seek（`pendingSeekSource != nil`）、进入合成窗、
    /// 起播/停播时清零。
    private var playerPausedTickCount = 0
    /// 已写入播放器的预览速率（Task 16）：避免每拍重复赋 `player.rate`；暂停时只清缓存
    /// 不写 `rate`（对暂停的 AVPlayer 赋 1 会重新起播）。
    private var appliedPreviewRate: Float = 1
    /// 合成窗（定格/倒放）虚拟时钟：非 nil = 播放器已暂停、播放头由墙钟推进。
    private var synthClock: SynthPlaybackClock?
    /// 当前所在合成窗（与 synthClock 同生命周期）。
    private var synthWindow: (start: TimeInterval, end: TimeInterval, reversed: Bool)?
    /// 倒放预览覆盖层投帧回调（`PlayerPreview` 容器在 updateNSView 挂载；传 nil = 隐藏）。
    /// 非 @Published：容器挂载不应触发 SwiftUI 重绘循环。
    var previewOverlayHandler: ((CGImage?) -> Void)?
    /// 活动播放器变化推送（镜像 previewOverlayHandler）：本窗口族 SwiftUI 桥
    /// updateNSView 只走一次（手建 NSHostingView 病理），AVPlayerView 重绑不能指望
    /// @Published 触发 updateNSView——安装合成播放器/teardown 降级时由模型主动推
    /// `activePlayer`（2026-12-19 真机排障根因，画面钉源片 0 秒帧）。
    var activePlayerHandler: ((AVPlayer) -> Void)?
    /// 倒放预览抽帧器（懒建；容差 1/30s）。
    private var overlayGenerator: AVAssetImageGenerator?
    /// 倒放覆盖层帧缓存（0.1s 源时间桶 → CGImage；NSCache 自动回收）。除帧数上限外
    /// 按像素字节记 cost——4K 帧单张可达 ~33MB，只限 300 张会吃掉数 GB。
    private let overlayFrameCache: NSCache<NSNumber, OverlayFrame> = {
        let cache = NSCache<NSNumber, OverlayFrame>()
        cache.countLimit = 300
        cache.totalCostLimit = 256 * 1024 * 1024 // 256MB
        return cache
    }()
    /// 覆盖层请求代次（只决定「是否上屏」，缓存照写——见 `startOverlayFrameRequest`）。
    private var overlayRequestToken = 0
    /// 最近请求/投递的源时间桶（同一桶不重复抽帧）。
    private var lastOverlayBucket: Int?
    /// 覆盖层取帧节流：同一时刻只允许一个请求在飞；在飞期间新目标记入
    /// `lastOverlayBucket`，完成后再追最新桶（避免慢盘/4K 下表请求堆积且缓存全空）。
    private var overlayRequestInFlight = false
    /// 上一拍普通播放的源时间（源区间穿越检测用；退出/进入合成窗时清空）。
    private var lastPlaybackSourceTime: TimeInterval?
    /// 合成窗退出后的恢复位（窗尾成品时间）。AVPlayer 默认容差 seek 可能落在边界**前**
    /// 的样本上（源映射回到窗内），此闸把播放头钳在窗尾并暂缓穿越判定，直到源走到窗后
    /// 第一帧——防止刚退出的合成窗被立刻重入（定格段会无限重播）。
    private var synthExitResumePlayhead: TimeInterval?
    /// 窗尾恢复的目标源时间（与上面的成品闸配合）：源轴兜底穿越也必须等源追到这里。
    private var synthExitResumeSource: TimeInterval?
    /// 恢复闸**暂停豁免**的墙钟锚点（round 5，评审 g2）：闸设置（`exitSynthWindow`）时刻；
    /// 释放（双轴追上）/ seek 清闸 / 合成窗重入 / 未跟踪跳变清闸时同步清零。豁免仅限闸
    /// 持有 < `synthExitResumeExemptionLimit`（0.5s）——无上界时闸持有期释放检查不可达
    ///（`.paused` 早退），用户真暂停会被无限期忽略。
    private var synthExitResumeSinceWall: TimeInterval?
    /// 模型发起、尚未落定的 seek 目标源时间（观察器/ticker 在此期间不反写播放头，
    /// 防 seek 未完成时旧时间把播放头顶回原处）。
    private var pendingSeekSource: TimeInterval?

    /// 分段表（已过 validate：有序、档位/中心合法、无重叠）——唯一写入口是 `applyEdit`。
    @Published private(set) var segments: [ZoomSegment] = []
    /// 片段流（剪辑 v2 剪映同构：时间线即成品轨，波纹删除/接缝/变速作用于此）——
    /// 唯一写入口是 `applyClipEdit` 统一闸。
    @Published private(set) var clips: [EditClip] = []
    /// 媒体池（多源拼接 Phase A-1：片段经 `EditClip.sourceID` 认领；空 = 单源旧文档）。
    /// 七处携带面之一（见 `clipsDocument` 警示）：漏带 = 无关编辑抹空池。
    @Published private(set) var mediaSources: [EditMediaSource] = []
    /// 主源条目 id（2026-12-19 媒体池平权）：升格路径直接赋值；已升格草稿按书签解析
    /// URL 与 `item.url` 同文件识别。解析身份直供（R1）与缩放导出门（R2）共用。
    private(set) var mainSourceEntryID: String?
    /// 测试旋钮（validate nil 垫片配套）：false = 保留旧形态文档（空池 + nil 引用，
    /// 直连播放器/合成窗机器可测）；生产恒 true。
    private let promotesMainSource: Bool
    /// 媒体池条目的展示元信息（时长/自然尺寸/首帧缩略图；Phase B-2）。
    /// 导入时异步解析填充（条目先入池 → 卡片显示进度圈 → 解析完成替换卡片内容）；
    /// 重开编辑器时由 `loadMediaSourceInfos` 按书签重新解析。
    @Published private(set) var mediaSourceInfos: [String: MediaSourceInfo] = [:]
    /// 媒体素材操作失败提示（导入书签失败 / 插入时来源解析失败 / 被引用不可删除；
    /// 素材页红字显示，下一次成功操作清空。不弹窗——手建窗弹 alert 风险大）。
    @Published private(set) var sourceImportFailure: String?
    /// 正在异步解析时长并等待插入的来源 id（评审 Important 2：插入中置灰 + 进度圈，
    /// 重复点击直接忽略，避免第二个任务被 validate 丢弃后误报「已整段插入」）。
    @Published private(set) var insertingSourceIDs: Set<String> = []
    /// 书签解析失败的来源 id（Minor：卡片显示「素材不可用」，不再永久转圈；
    /// 删除入口保留，可由用户移除后重导入）。
    @Published private(set) var unavailableSourceIDs: Set<String> = []
    /// 首帧缩略图进程级缓存（同 filmstrip 先例：同一文件重开编辑器零抽帧）。
    nonisolated(unsafe) private static var mediaSourceThumbnailCache: [URL: NSImage] = [:]
    /// 元信息解析去重（重开草稿的多个 `.task` 防御；按来源 id）。
    private var mediaSourceInfoLoads: Set<String> = []

    /// 媒体池条目展示元信息（Phase B-2；nil = 解析中/解析失败，UI 显示进度/占位）。
    struct MediaSourceInfo {
        var duration: TimeInterval?
        var size: CGSize?
        var thumbnail: NSImage?
    }
    /// 原声音量（0…1；批次 4b 音轨）。
    /// 预览同步（Task 18b）：一切写路径（滑杆/装载/撤销重做/编辑闸回填）经 didSet 统一
    /// 接到播放器——0% = 消除原声，预览与导出一致；合成窗内播放器本就暂停，改音量不影响。
    @Published var sourceVolume: Double = 1 {
        didSet {
            player.volume = Float(sourceVolume)
            previewCompositionPlayer?.volume = Float(sourceVolume)
        }
    }
    /// 播放器画质档（E 批 Task 4：原画/流畅）。一切写路径（下拉/装载）经 didSet 统一
    /// 应用到两条播放路径的 currentItem——合成播放器（多源）与源片播放器（单源）同口径。
    @Published var playbackQuality: PlaybackQuality = .full {
        didSet {
            applyPlaybackQuality()
        }
    }
    /// 画质档落到当前两个 currentItem 上（解码分辨率上限：原画不设限 / 流畅 1080p）。
    private func applyPlaybackQuality() {
        let resolution = playbackQuality.preferredMaximumResolution
        player.currentItem?.preferredMaximumResolution = resolution
        previewCompositionPlayer?.currentItem?.preferredMaximumResolution = resolution
    }
    /// 配乐轨（nil = 未导入）。
    @Published var backgroundMusic: EditMusicTrack?
    /// 混合模式（normal = 原样；剪映 02.png「混合」；渲染接线后续任务）。
    @Published var blendMode: EditBlendMode = .normal
    /// 配音槽（nil = 未配音；成品时间轴起点随槽携带——Task 11 Ruling L；音量钳制归模型层闸）。
    @Published var voiceover: EditVoiceover?
    /// 配音录制中（Task 11；工具栏 🎤 按钮归 Task 14、音轨面板配音行归 Task 17）。
    @Published private(set) var isRecordingVoiceover = false
    /// 配音启动失败提示（Task 17：权限被拒 / 无片段 / 录制器抛错时置一条中文消息，
    /// 面板以红字显示；下一次成功启动清空。不弹窗——手建窗弹 alert 风险大）。
    @Published private(set) var voiceoverStartFailure: String?
    /// 配音录制器（录制与落库；输入不监听、安全替换——Ruling N）。
    private let voiceoverRecorder = VoiceoverRecorder()
    /// 本次录制的起点（成品时间轴秒；start 时记播放头，stop 时随 EditVoiceover 落库——Ruling L）。
    private var voiceoverRecordingStart: TimeInterval = 0
    /// 配音录制期间的配乐播放器（规格 B8：录制时原声+配乐照常播放；停止录制即释放）。
    /// Task 18b 起同为**常态预览配乐**的播放器（有配乐即跟随播放，不叠加第二个实例）。
    private var voiceoverMusicPlayer: AVAudioPlayer?
    /// 录制期间配乐 URL 的 security-scoped 访问释放闭包（`resolveMusicAccess()` 返回）。
    private var voiceoverMusicAccessStop: (() -> Void)?
    /// 配乐播放器是否由配音录制路径起播（`startVoiceoverMusicPlayback`）。录制态沿用
    /// round 4 语义——合成窗（定格/倒放）内配乐静音、出窗/seek 出窗续播（既有钉测）；
    /// 常态预览配乐（Task 18b）跨合成窗继续播——导出语义合成窗只静源声、配乐铺满全程。
    /// 同一播放器实例，合成窗行为差异只由本标记区分。
    private var voiceoverMusicOwned = false
    /// 录制配乐播放器（只读测试缝：验证暂停/重定位/停止接线，播放本体仍需真机）。
    var voiceoverMusicPlayerForTesting: AVAudioPlayer? { voiceoverMusicPlayer }

    /// 测试缝：恢复闸状态与豁免墙钟锚点（round 5 钉测——闸持有态的确定性构造与检查）。
    var synthExitResumePlayheadForTesting: TimeInterval? { synthExitResumePlayhead }
    var synthExitResumeSinceWallForTesting: TimeInterval? { synthExitResumeSinceWall }
    /// 测试缝：在飞 seek 目标（恢复 seek 落定的确定性信号——完成回调清零早于可见性）。
    var pendingSeekSourceForTesting: TimeInterval? { pendingSeekSource }
    /// 回拨豁免墙钟锚点（模拟闸持有已超过 0.5s；传负值可前推回「刚设置」消除轮询耗时）。
    func backdateSynthExitResumeWallForTesting(by interval: TimeInterval) {
        if let since = synthExitResumeSinceWall {
            synthExitResumeSinceWall = since - interval
        }
    }
    /// 音量关键帧（成品时间轴；空 = 自动首尾淡入淡出；批次 4c-2）。
    @Published private(set) var keyframes: [EditKeyframe] = []
    /// 接缝转场（键 = 接缝下标；批次 4c-2）。
    @Published private(set) var transitions: [Int: EditTransition] = [:]
    /// 画面变换（缩放/位置/旋转/圆角；剪映 02.png 画面面板）。
    @Published private(set) var transform: EditTransform = .identity
    /// 画面调整（亮度/对比度/饱和度；剪映 02.png 调整面板）。
    @Published private(set) var adjust: EditAdjust = .identity
    /// 覆盖轨叠层元素（C-1 基建；成品时间轴区间 + 归一化 rect）——唯一写入口是
    /// `applyOverlayEdit` 统一闸。八处携带面之一（见 `clipsDocument` 警示）：漏带 = 叠层编辑互相抹除。
    @Published private(set) var overlays: [EditOverlay] = []
    /// 选中叠层 id（C-2 起 UI 消费；删除元素时顺带清除指向它的选中态）。
    @Published var selectedOverlayID: String?
    /// 视频自然尺寸（比例显示/预览变换基准；loadMediaInfo 补齐）。
    @Published private(set) var videoSize: CGSize = .zero
    /// 选中的 clip 下标（⌘+点击选中 → 速度面板；validate 重排后按值回找）。
    @Published var selectedClipIndex: Int?
    /// 选中段下标（行点击/时间线点击选中；validate 重排后按编辑后段值回找）。
    @Published var selectedIndex: Int?
    /// 播放头（**成品时间轴**秒；periodic 观察器 0.25s 步进；播放中按映射校正源位置）。
    @Published private(set) var playhead: TimeInterval = 0
    @Published private(set) var isPlaying = false
    /// 源时长（`.task` 异步补齐；0 = 未就绪——时间线比例尺/预估大小就绪前显示占位）。
    @Published private(set) var sourceDuration: TimeInterval = 0
    /// 拖端点期间的实时预览（未落库；`onEnded` 才经统一闸 commit——拖拽中不逐 tick 写盘）。
    @Published var dragPreview: DragPreview?
    /// 波纹删除拖选预览（成品时间区间；画布绘制红罩，松手提交 cutOutputRange）。
    @Published var ripplePreview: (TimeInterval, TimeInterval)?

    // MARK: 时间线缩放/平移（2026-11-21 剪映专业版对齐·批次 1；视图态寄模型——画布经
    // objectWillChange 订阅重绘，SwiftUI 控件直绑）

    /// 缩放倍率（1 = 全程适配；上限 200 —— 48s 片 @200 → 1 帧 ≈ 46pt，帧级精剪）。
    @Published var timelineZoom: Double = 1 {
        didSet { clampTimelineOffset() }
    }
    /// 左缘时间（秒，钳制随 zoom）。
    @Published var timelineOffset: TimeInterval = 0

    /// 时间线可视时长（**成品轴**——剪掉素材后时间线 = 成片时长；未就绪回退源时长）。
    /// 比例尺/平移钳制必须用它：曾误用源时长致放大后可滚出内容尽头（2026-11-22 用户反馈）。
    var timelineDuration: TimeInterval { outputDuration > 0 ? outputDuration : sourceDuration }

    /// 平移钳制（zoom/时长/内容变化后统一调用）。
    func clampTimelineOffset() {
        timelineOffset = ZoomTimelineGeometry.clampedOffset(
            timelineOffset, sourceDuration: timelineDuration, zoom: timelineZoom)
    }

    // MARK: 音频波形（剪映对齐·批次 2：看波形找停顿点下刀）

    /// 波形桶（0.02s/桶采样真源在 OfflineZoomRenderer.sampleWaveform；键 nil = 主源，
    /// 其余 = 池源 id；缺失键 = 生成中/无音轨）。多源（2026-12-19）：按来源分格——
    /// 此前池源片段直查主源桶数组，波形画的是主源文件对应区间的振幅（错数据）。
    @Published private(set) var waveforms: [String?: [OfflineZoomRenderer.WaveformBucket]] = [:]
    /// 波形进程级缓存（同片重开编辑器零解码；主线程读写——loadWaveform hop 回主线程入库）。
    nonisolated(unsafe) private static var waveformCache: [URL: [OfflineZoomRenderer.WaveformBucket]] = [:]
    /// 已请求解码的来源键（幂等闸；文档新增来源时增量补载）。
    private var waveformRequested: Set<String?> = []

    // MARK: 轨道缩略图（剪映对齐·批次 3：filmstrip 随缩放重排）

    /// 抽帧产物（槽位网格锚定**各来源**源时间；键 nil = 主源，其余 = 池源 id；缺失键 =
    /// 生成中/无视频轨）。多源（2026-12-19）：按来源分格——此前单一主源网格 + 全局槽位
    /// 扫描，池源片段的槽位全被主源 clip 认领 → 时间线池片段缩略图空白（真机实锤）。
    @Published private(set) var filmstrips: [String?: OfflineZoomRenderer.Filmstrip] = [:]
    /// 进程级缓存（同波形）。
    nonisolated(unsafe) private static var filmstripCache: [URL: OfflineZoomRenderer.Filmstrip] = [:]
    /// 已请求抽帧的来源键（幂等闸；文档新增来源时增量补载）。
    private var filmstripRequested: Set<String?> = []

    /// 后台抽帧 + 解码（主源 + 全部被引用池源；进程缓存命中即用；幂等——已请求的来源
    /// 不重抽）。文档新增来源（媒体池插入等）后再次调用即增量补载。
    func loadFilmstrip() {
        loadMediaStrips()
    }

    /// 后台加载波形（同上，按来源分格）。
    func loadWaveform() {
        loadMediaStrips()
    }

    /// filmstrip + 波形统一按来源补载（两消费端同一真源集合：主源 + 被引用池源）。
    private func loadMediaStrips() {
        var keys: Set<String?> = [nil]
        for clip in clips where clip.sourceID != nil { keys.insert(clip.sourceID) }
        let pendingFilmstrips = keys.subtracting(filmstripRequested)
        let pendingWaveforms = keys.subtracting(waveformRequested)
        guard !pendingFilmstrips.isEmpty || !pendingWaveforms.isEmpty else { return }
        let maxSize = CGSize(width: 128, height: 72) // 显示 64×36 槽位的 2x 余量
        for key in keys {
            if key == nil {
                // 主源：本 app 录制产物，直取无需安全域。
                let url = item.url
                if pendingFilmstrips.contains(key) {
                    filmstripRequested.insert(key) // 成功路径才标记；失败留待下次补载
                    if let cached = Self.filmstripCache[url] {
                        filmstrips[key] = cached
                    } else {
                        Task.detached(priority: .utility) { [weak self] in
                            let strip = await OfflineZoomRenderer.sampleFilmstrip(
                                sourceURL: url, maxSize: maxSize)
                            await MainActor.run {
                                if let strip {
                                    Self.filmstripCache[url] = strip
                                    self?.filmstrips[nil] = strip
                                }
                            }
                        }
                    }
                }
                if pendingWaveforms.contains(key) {
                    waveformRequested.insert(key)
                    if let cached = Self.waveformCache[url] {
                        waveforms[key] = cached
                    } else {
                        Task.detached(priority: .utility) { [weak self] in
                            let buckets = await OfflineZoomRenderer.sampleWaveform(sourceURL: url)
                            await MainActor.run {
                                Self.waveformCache[url] = buckets
                                self?.waveforms[nil] = buckets
                            }
                        }
                    }
                }
                continue
            }
            // 池源：书签解析 + 安全域访问（start/stop 严格配对——cache 命中立即停，
            // 后台任务完成时停）。filmstrip/waveform 两支**完全独立**：各自解析、各自
            // 标记（成功才标记，失败留待下次文档变化重试），互不阻塞（此前 formUnion
            // 先标记 + 分支间 continue 耦合，首次解析失败即永久毒化请求集——2026-12-19）。
            if pendingFilmstrips.contains(key) {
                let access: (resolution: OfflineZoomRenderer.EditSourceResolution,
                             stop: () -> Void)?
                if let provider = previewSourceResolutionProviderForTesting { access = provider() }
                else { access = resolveSourceURLs() }
                if let access, let url = access.resolution.url(for: key) {
                    filmstripRequested.insert(key)
                    if let cached = Self.filmstripCache[url] {
                        filmstrips[key] = cached
                        access.stop()
                    } else {
                        Task.detached(priority: .utility) { [weak self] in
                            let strip = await OfflineZoomRenderer.sampleFilmstrip(
                                sourceURL: url, maxSize: maxSize)
                            await MainActor.run {
                                if let strip {
                                    Self.filmstripCache[url] = strip
                                    self?.filmstrips[key] = strip
                                }
                            }
                            access.stop()
                        }
                    }
                }
            }
            if pendingWaveforms.contains(key) {
                let access: (resolution: OfflineZoomRenderer.EditSourceResolution,
                             stop: () -> Void)?
                if let provider = previewSourceResolutionProviderForTesting { access = provider() }
                else { access = resolveSourceURLs() }
                if let access, let url = access.resolution.url(for: key) {
                    waveformRequested.insert(key)
                    if let cached = Self.waveformCache[url] {
                        waveforms[key] = cached
                        access.stop()
                    } else {
                        Task.detached(priority: .utility) { [weak self] in
                            let buckets = await OfflineZoomRenderer.sampleWaveform(sourceURL: url)
                            await MainActor.run {
                                Self.waveformCache[url] = buckets
                                self?.waveforms[key] = buckets
                            }
                            access.stop()
                        }
                    }
                }
            }
        }
    }

    struct DragPreview {
        let index: Int
        let start: TimeInterval
        let end: TimeInterval
    }

    // 导出参数档位（Picker 直绑档位集合，UI 不另造档——GIF/压缩小窗同纪律）
    @Published var fpsChoice: FPSChoice = .source
    @Published var heightChoice: HeightChoice = .source
    @Published var codec: VideoCodec = .hevc

    /// 帧率档位：`ExportVideoOptions.fps` 集合 {nil(沿用源), 24, 30, 60} 的 Pickable 映射。
    enum FPSChoice: Hashable {
        case source, fps24, fps30, fps60

        var fps: Int? {
            switch self {
            case .source: return nil
            case .fps24: return 24
            case .fps30: return 30
            case .fps60: return 60
            }
        }
    }

    /// 当前生效帧率（时间线帧格线取数，Task 19b）：改档按档；`.source`（`fpsChoice.fps`
    /// == nil）按源 30——`RecordingFileMetadata` 不含源真实帧率字段，30 与 timecode
    /// 缺省帧率同口径（brief 裁定）。
    var effectiveFPS: Double { Double(fpsChoice.fps ?? 30) }

    /// 分辨率档位：`ExportVideoOptions.maxHeight` 集合 {nil(源), 1080, 720} 的 Pickable
    /// 映射（渲染侧只降不升——CompressionSheet 同档位族）。
    enum HeightChoice: Hashable {
        case source, h1080, h720

        var maxHeight: Int? {
            switch self {
            case .source: return nil
            case .h1080: return 1080
            case .h720: return 720
            }
        }
    }

    init(item: RecordingFileMetadata, listViewModel: RecordingListViewModel,
         helperStore: HelperSegmentStore = HelperSegmentStore(),
         promotesMainSource: Bool = true) {
        self.item = item
        self.listViewModel = listViewModel
        self.helperStore = helperStore
        self.promotesMainSource = promotesMainSource
        self.player = AVPlayer(url: item.url)
        let document = promotesMainSource
            ? promoteMainSourceIfNeeded(
                listViewModel.loadDraft(for: item, sourceDuration: 0)) // 时长就绪后补初始 clip
            : listViewModel.loadDraft(for: item, sourceDuration: 0)
        segments = document.zoomSegments
        clips = document.clips
        // 全字段装载（2026-11-22 修复）：此前只装 clips/segments——重开 clips 非空的
        // 既有草稿时其余字段滞留默认值，下一次编辑落盘即以默认值抹盘（数据丢失缺陷，
        // 波及 4b 起全部文档字段）。loadMediaInfo 的全字段 unpack 只护 clips.isEmpty
        // 分支（v1 迁移/初始文档职责），救不了本场景。
        sourceVolume = document.sourceVolume
        backgroundMusic = document.backgroundMusic
        keyframes = document.keyframes
        transitions = document.transitions
        transform = document.transform
        adjust = document.adjust
        blendMode = document.blendMode
        voiceover = document.voiceover
        mediaSources = document.mediaSources
        overlays = document.overlays
        // init 直赋不触发 didSet：草稿装载的播放器音量在此显式同步（Task 18b）。
        player.volume = Float(sourceVolume)
        // init 直赋不触发 didSet：源片播放器画质档显式同步（E 批 Task 4 应用点③——
        // 单源路径：player 的 item 只在此创建，此后从不替换）。
        player.currentItem?.preferredMaximumResolution = playbackQuality.preferredMaximumResolution
        mountTimeObserver()
        // 多源草稿（重开编辑器）：异步准备合成预览（单源不触发，行为不变）。
        schedulePreviewRebuild()
    }

    /// 源时长补齐（视图 `.task` 调用）：时间线比例尺 + 预估大小 + 新增段贴界的数据面。
    /// 片段流（v2）：空文档（含 v1 草稿迁移场景——迁移需要时长）在时长就绪后重读草稿
    /// 或置单 clip 全程。
    func loadMediaInfo() async {
        let asset = AVURLAsset(url: item.url)
        let seconds = try? await asset.load(.duration).seconds
        guard let seconds, seconds.isFinite, seconds > 0 else { return }
        sourceDuration = seconds
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize) {
            videoSize = size
        }
        if clips.isEmpty {
            var document = listViewModel.loadDraft(for: item, sourceDuration: seconds)
            if document.clips.isEmpty {
                // v1 迁移：草稿无片段 → 置初始全程 clip（其余字段保留草稿值）
                document.clips = EditDocument.initial(duration: seconds).clips
            }
            if promotesMainSource {
                document = promoteMainSourceIfNeeded(document)
            }
            clips = document.clips
            segments = document.zoomSegments
            sourceVolume = document.sourceVolume
            backgroundMusic = document.backgroundMusic
            keyframes = document.keyframes
            transitions = document.transitions
            transform = document.transform
            adjust = document.adjust
            blendMode = document.blendMode
            voiceover = document.voiceover
            mediaSources = document.mediaSources
            overlays = document.overlays
            clampTimelineOffset()
            saveDocument()
        }
        loadMediaSourceInfos() // 重开草稿：媒体池卡片按书签异步补齐时长/尺寸/缩略图
        schedulePreviewRebuild()
    }

    /// 关窗清理（窗口 opener 的 willClose 通知调用）：录制中先停录（成片的录音保留并落草稿，
    /// 过短的丢弃——不把引擎留在录制态）+ 停播 + 摘除 periodic/边界观察器
    ///（草稿已随每次编辑即时落盘，关窗无额外持久化动作）。
    func prepareForClose() {
        if isRecordingVoiceover { stopVoiceoverRecording() }
        stopVoiceoverMusicPlayback() // 防御：非录制态残留的配乐播放器一并收掉
        player.pause()
        resetPreviewRateState()
        isPlaying = false
        stopPlaybackTicker()
        resetSynthPlaybackState()
        overlayGenerator?.cancelAllCGImageGeneration()
        previewOverlayHandler = nil
        pendingSeekSource = nil
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        teardownMultiSourcePreview()
    }

    /// 选中下标钳制（clips/segments 数量变化——波纹删除/validate 丢弃——后，过期下标
    /// 会让 SwiftUI Binding 差分评估越界崩溃，2026-11-22 崩溃报告实锤：右键触发更新时
    /// selectedClipSection 的 Binding get 用旧下标访问已缩短的数组）。
    private func clampSelections() {
        if let selected = selectedClipIndex, !clips.indices.contains(selected) {
            selectedClipIndex = nil
        }
        if let selected = selectedIndex, !segments.indices.contains(selected) {
            selectedIndex = nil
        }
    }

    // MARK: 播放控制

    func togglePlay() {
        if isPlaying {
            endPlayback()
        } else {
            settlePlayhead() // 起播落位：播放头落在剪除段内则先跳到段尾
            beginPlayback()
        }
    }

    func seek(to outputTime: TimeInterval) {
        let clamped = outputDuration > 0 ? min(max(0, outputTime), outputDuration) : max(0, outputTime)
        // 多源（Phase B-1）：播放头 = 播放器时间 = 成品时间，直接 seek 合成。
        // 单源且无会话路径保持下方既有映射/合成窗逻辑逐位不变。
        if usesCompositionPlayback {
            seekComposition(to: clamped)
            return
        }
        // 用户改落位 → 既有合成窗锚点作废（否则合成分支会用旧墙钟把播放头盖回去）；
        // 窗尾恢复闸也一并作废（评审 M2：来源未追上期间 seek 会被 ticker 钳回窗尾）。
        let wasInSynthWindow = synthWindow != nil
        playerPausedTickCount = 0 // 用户落位：清原生暂停去抖
        synthExitResumePlayhead = nil
        synthExitResumeSource = nil
        synthExitResumeSinceWall = nil // seek 清闸 → 豁免锚点同步清零
        if wasInSynthWindow { resetSynthPlaybackState() }
        // 成品时间 → 源时间 seek（预览「所见即导出所得」——时间线即成品轨）。
        if let source = clipsDocument.sourceTime(forOutputTime: clamped) {
            seekPlayer(toSource: source) // 落定前观察器不反写播放头
        } else {
            pendingSeekSource = nil
        }
        playhead = clamped
        repositionVoiceoverMusic() // 拖时间线时配乐跟随落位（round 3 D）
        guard isPlaying else { return }
        // 播放中拖到合成窗内 → 立即由合成时钟从落点接管；从合成窗拖到普通段 → 恢复播放
        //（此前播放器处于合成窗的暂停态，不恢复就会停住）。
        if let window = SynthPlaybackClock.window(containing: clamped, document: clipsDocument) {
            enterSynthWindow(window, nowWall: ProcessInfo.processInfo.systemUptime)
        } else if wasInSynthWindow {
            player.play()
            // 录制态合成窗内配乐被静音（enterSynthWindow）；播放中拖出窗 → 随播放恢复，
            // 否则从定格/倒放段拖到普通段后配乐一直静音到手动暂停再播（round 4）。
            // 常态预览配乐（Task 18b）本就跨窗播：此处分只是按新播放头重对齐。
            resumeVoiceoverMusic()
            appliedPreviewRate = 1
            applyPreviewRate(for: clamped)
        } else {
            applyPreviewRate(for: clamped)
        }
    }

    /// 播放器 seek 到源时间。`tracksPending` = 模型发起的落位（起播/窗尾恢复/暂停
    /// 倒放窗）——落定前观察器与 ticker 都不反写播放头，防未完成的 seek 用旧位置
    /// 把播放头顶回原处（合成窗尤甚：旧位置会把播放头重新映回窗内）。
    private func seekPlayer(toSource source: TimeInterval, tracksPending: Bool = true) {
        guard tracksPending else {
            player.seek(to: CMTime(seconds: source, preferredTimescale: 600))
            return
        }
        pendingSeekSource = source
        player.seek(to: CMTime(seconds: source, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in
                guard let self, let pending = self.pendingSeekSource,
                      abs(pending - source) < 1e-9 else { return }
                self.pendingSeekSource = nil
                // 记录落定后的真实源位置：下一拍不得把这次模型 seek 误判为
                // 「未经跟踪的跳变」（否则接缝跳段后的穿越判定会被错误跳过）。
                let actual = self.player.currentTime().seconds
                if actual.isFinite { self.lastPlaybackSourceTime = actual }
            }
        }
    }

    /// 原始跳转（片段流下与 seek 同义——时间线无空洞；保留名号供画布拖拽扫查）。
    func scrub(to outputTime: TimeInterval) {
        seek(to: outputTime)
    }

    /// 播放头落位（片段流下恒等钳制；保留名号供拖拽提交）。
    func settlePlayhead() {
        seek(to: playhead)
    }

    /// 当前 clips 的文档面（映射/编辑操作真源；画布接缝换算只读访问）。
    var clipsDocument: EditDocument {
        // ⚠️ 新增文档字段必须在此携带——applyClipEdit/applyEdit 从本面读改写回，
        // 漏带 = 该字段的所有编辑互相抹除（transitions 曾犯，keyframes 同前科）
        EditDocument(clips: clips, zoomSegments: segments,
                     sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
                     keyframes: keyframes, transitions: transitions,
                     transform: transform, adjust: adjust,
                     blendMode: blendMode, voiceover: Self.clampedVoiceover(voiceover),
                     overlays: overlays, mediaSources: mediaSources)
    }

    // MARK: 分段编辑（唯一写入口：全部经 ZoomEditorLogic.applyEdit 统一闸）

    /// 在播放头处新增段（±hold 窗、默认档位 1.6、中心画面正中）；新增段即选中；
    /// 与既有段重叠被 validate 丢弃时保持原选中（段表不变）。
    func addSegment(at time: TimeInterval) {
        let span = ZoomEditorLogic.defaultSegmentSpan(around: time, sourceDuration: sourceDuration)
        let segment = ZoomSegment(
            start: span.start, end: span.end,
            level: ZoomSegment.levels[1], center: CGPoint(x: 0.5, y: 0.5))
        applyEdit { $0.append(segment) }
        if let index = segments.firstIndex(of: segment) {
            selectedIndex = index
        }
    }

    /// 调档位（野档位由 validate 就近钳合法档）。
    func setLevel(at index: Int, level: Double) {
        updateSegment(at: index) { $0.level = level }
    }

    /// 九宫格设中心（视觉顶行 row 0；映射与钳制在 ZoomEditorLogic/validate）。
    func setCenter(atIndex index: Int, ninePatchRow row: Int, column: Int) {
        updateSegment(at: index) {
            $0.center = ZoomEditorLogic.ninePatchCenter(row: row, column: column)
        }
    }

    /// 拖端点提交：先钳邻居边界（保先者语义下跨界拖拽不得被丢——交互语义是钳制），
    /// 再走统一闸落库。`start`/`end` 为拖拽预览的原始提案。
    func commitDrag(index: Int, start: TimeInterval, end: TimeInterval) {
        guard segments.indices.contains(index) else { return }
        let clamped = ZoomEditorLogic.clampedDrag(
            proposedStart: start, proposedEnd: end,
            previousEnd: index > 0 ? segments[index - 1].end : nil,
            nextStart: index + 1 < segments.count ? segments[index + 1].start : nil)
        updateSegment(at: index) { $0.start = clamped.start; $0.end = clamped.end }
    }

    func removeSegment(at index: Int) {
        guard segments.indices.contains(index) else { return }
        applyEdit { $0.remove(at: index) }
        selectedIndex = nil
    }

    // MARK: 片段流编辑（剪辑 v2 剪映同构；唯一写入口：applyClipEdit 统一闸）

    /// 波纹删除（成品时间轴 [lower, upper)）：跨接处 clip 拆/缩/消，其余接合。
    func cutOutputRange(lower: TimeInterval, upper: TimeInterval) {
        applyClipEdit { $0 = $0.removingOutputRange(lower: lower, upper: upper) }
    }

    /// 接缝移动（seamIndex ∈ 0...clips.count；toSourceTime 为目标源时间）。
    func moveSeam(at seamIndex: Int, toSourceTime source: TimeInterval) {
        applyClipEdit { $0 = $0.movingSeam(at: seamIndex, toSourceTime: source) ?? $0 }
    }

    /// 选中 clip 调速（野速度由 validate 钳合法区间）。
    func setClipSpeed(at index: Int, speed: Double) {
        updateClip(at: index) { $0.speed = speed }
    }

    // MARK: 音轨（批次 4b：原声音量 + 配乐）

    func setSourceVolume(_ volume: Double) {
        sourceVolume = min(max(volume, 0), 1)
        saveDocument()
    }

    /// 导入配乐（NSOpenPanel；沙盒 security-scoped bookmark 锚定）。
    func importMusic() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if #available(macOS 14.0, *) {
            panel.allowedContentTypes = [.audio]
        } else {
            panel.allowedFileTypes = ["m4a", "mp3", "wav", "aac", "flac"]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let bookmark = try? url.bookmarkData() else {
            NSLog("Editor: 配乐书签创建失败（%@）", url.path)
            return
        }
        applyClipEdit { $0.backgroundMusic = EditMusicTrack(
            bookmark: bookmark, name: url.lastPathComponent, volume: 0.5) }
        // 播放中导入 → 配乐立即跟随起播（Task 18b「有配乐即跟随播放」；录制态播放器
        // 已在，缺位才补建——起录时无配乐的场景由此接上）。
        if isPlaying { ensurePreviewMusicPlayer() }
    }

    // MARK: 媒体池（多源拼接 Phase B-2：导入 / 插入末尾 / 移除）

    /// 素材页「导入视频…」（NSOpenPanel，多选；只走按钮——手建窗拖拽手势层不响应）。
    /// 每个选中文件各起一个导入任务（模型主 actor 串行落库，互不覆盖）。
    func importVideoSources() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .video, .quickTimeMovie]
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        for url in panel.urls {
            Task { _ = await importVideoSource(from: url) }
        }
    }

    /// 导入一条本地视频到媒体池（brief：`EditMediaSource` + security-scoped bookmark，
    /// 与配乐 `importMusic` 同模式）。返回新来源 id；书签创建失败 → nil + 可见提示。
    /// 元信息（时长/自然尺寸/首帧缩略图）在返回前解析完成——条目已经先落池，UI 在
    /// await 期间显示进度圈；解析失败不影响导入（元信息置 nil）。草稿经 `applyClipEdit`
    /// 即时存盘（撤销可恢复）。
    @discardableResult
    func importVideoSource(from url: URL) async -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let bookmark = try? url.bookmarkData() else {
            sourceImportFailure = "无法创建素材书签：\(url.lastPathComponent)"
            return nil
        }
        let id = UUID().uuidString
        // 导入完成前 mediaSourceInfos[id] 恒 nil → 卡片位显示进度圈。
        applyClipEdit { $0 = $0.addingMediaSource(EditMediaSource(
            id: id, bookmark: bookmark, name: url.lastPathComponent)) }
        guard mediaSources.contains(where: { $0.id == id }) else {
            sourceImportFailure = "素材导入失败：\(url.lastPathComponent)"
            return nil
        }
        let info = await Self.resolveMediaSourceInfo(url: url)
        // 解析期间条目可能已被移除（防御：不回填孤儿元信息）。
        if mediaSources.contains(where: { $0.id == id }) {
            mediaSourceInfos[id] = info
        }
        sourceImportFailure = nil
        return id
    }

    /// 插入媒体池来源到时间线末尾（设计决定 3：只追加末尾）。时长取已解析元信息；
    /// 未就绪（重开草稿后立刻点击）→ 按书签异步补齐后再插入。
    /// 异步插入期间该来源进入 `insertingSourceIDs`：重复点击直接忽略（Important 2）。
    func insertSourceToTimeline(id: String) {
        guard let source = mediaSources.first(where: { $0.id == id }) else { return }
        if let duration = mediaSourceInfos[id]?.duration, duration.isFinite, duration > 0 {
            appendSourceToTimeline(sourceID: id, duration: duration)
            return
        }
        guard !insertingSourceIDs.contains(id) else { return } // 连点：忽略第二个任务
        insertingSourceIDs.insert(id)
        Task { [weak self] in
            guard let self else { return }
            defer { self.insertingSourceIDs.remove(id) }
            guard let url = Self.resolveMediaSourceURL(source.bookmark) else {
                self.unavailableSourceIDs.insert(id)
                self.sourceImportFailure = "素材解析失败：\(source.name)"
                return
            }
            let scoped = url.startAccessingSecurityScopedResource()
            let info = await Self.resolveMediaSourceInfo(url: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            guard self.mediaSources.contains(where: { $0.id == id }) else { return }
            self.mediaSourceInfos[id] = info
            self.unavailableSourceIDs.remove(id)
            guard let duration = info.duration, duration.isFinite, duration > 0 else {
                self.sourceImportFailure = "无法读取素材时长：\(source.name)"
                return
            }
            self.appendSourceToTimeline(sourceID: id, duration: duration)
        }
    }

    /// 把主素材（`sourceID == nil`）重新插入时间线末尾（Important 1：用户删光主源片段后
    /// 可从素材页找回；主素材不在媒体池中，不可移除）。主素材已在时间线 → 不再重复插入。
    func insertMainSourceToTimeline() {
        guard !isMainSourceInTimeline else {
            sourceImportFailure = "主素材已在时间线中"
            return
        }
        guard sourceDuration.isFinite, sourceDuration > 0 else {
            sourceImportFailure = "主素材时长未就绪"
            return
        }
        appendSourceToTimeline(sourceID: nil, duration: sourceDuration)
    }

    /// 整段追加（`appendingClip` [0, duration)）→ 选中新片段 + 时间线滚到末尾。
    /// 同源同区间已存在时 validate 会去重叠丢弃（模型语义；素材页已按「任意引用」
    /// 置灰按钮，此处为兜底提示）。
    private func appendSourceToTimeline(sourceID: String?, duration: TimeInterval) {
        let beforeCount = clips.count
        applyClipEdit { $0 = $0.appendingClip(
            sourceID: sourceID, sourceStart: 0, sourceEnd: duration) }
        guard clips.count > beforeCount else {
            sourceImportFailure = "该素材已整段插入；重复插入需先裁剪"
            return
        }
        sourceImportFailure = nil
        // 选中新片段（末尾）+ 时间线视窗滚到末端（`clampedOffset` 同口径钳制）。
        selectedClipIndex = clips.count - 1
        clampSelections()
        let span = timelineDuration / max(timelineZoom, 1)
        timelineOffset = max(0, timelineDuration - span)
        clampTimelineOffset()
    }

    /// 从媒体池移除来源：仍被任何片段引用 → 拒绝 + 可见提示（防悬空）。
    /// 成功移除后清掉元信息缓存条目。
    /// 片段换位（2026-12-19 媒体池平权 Part 2 Task 8）：拖拽提交经统一闸
    ///（applyClipEdit：落库 + 草稿 + 撤销栈）。原位 → 无操作（不污染撤销栈）。
    func moveClip(fromIndex: Int, toIndex: Int) {
        guard fromIndex != toIndex else { return }
        applyClipEdit { $0 = $0.movingClip(from: fromIndex, to: toIndex) }
    }

    /// 拖放插入（2026-12-20 媒体池拖放 Task 2）：时长就绪 → 按落点插（分割+插入统一闸）；
    /// 未就绪 → 走异步解析（insertingSourceIDs 去重），完成后按捕获落点补插。
    func insertSourceAtOutputTime(id: String, outputTime: TimeInterval) {
        guard let source = mediaSources.first(where: { $0.id == id }) else { return }
        if let duration = mediaSourceInfos[id]?.duration, duration.isFinite, duration > 0 {
            insertSourceClip(sourceID: id, duration: duration, atOutputTime: outputTime)
            return
        }
        guard !insertingSourceIDs.contains(id) else { return }
        insertingSourceIDs.insert(id)
        Task { [weak self] in
            guard let self else { return }
            defer { self.insertingSourceIDs.remove(id) }
            guard let url = Self.resolveMediaSourceURL(source.bookmark) else {
                self.unavailableSourceIDs.insert(id)
                self.sourceImportFailure = "素材解析失败：\(source.name)"
                return
            }
            let scoped = url.startAccessingSecurityScopedResource()
            let info = await Self.resolveMediaSourceInfo(url: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            guard self.mediaSources.contains(where: { $0.id == id }) else { return }
            self.mediaSourceInfos[id] = info
            self.unavailableSourceIDs.remove(id)
            guard let duration = info.duration, duration.isFinite, duration > 0 else {
                self.sourceImportFailure = "无法读取素材时长：\(source.name)"
                return
            }
            self.insertSourceClip(sourceID: id, duration: duration, atOutputTime: outputTime)
        }
    }

    /// 按落点插入统一闸（拖放/异步补插共用）。
    private func insertSourceClip(sourceID: String, duration: TimeInterval,
                                  atOutputTime outputTime: TimeInterval) {
        let clippedOutputTime = min(max(outputTime, 0), outputDuration)
        applyClipEdit { $0 = $0.insertingSourceWithSplit(
            EditClip(sourceStart: 0, sourceEnd: duration, sourceID: sourceID),
            atOutputTime: clippedOutputTime) }
        clampSelections()
    }

    /// 池条目移除（2026-12-19 平权语义 Task 4）：被引用 → 相关片段涟漪移除 + 条目删除
    /// （确认弹窗在 UI 层）；未引用 → 仅移除条目。走统一闸（applyClipEdit）可撤销。
    /// 返回移除的片段数。**不清 `mediaSourceInfos`**——undo 还原条目后卡片元信息
    /// 即时可用（loadMediaSourceInfos 仅 loadMediaInfo 触发，清了无补载路径——最终
    /// 自查发现）；陈旧键随条目移除自然失活，卡片按 mediaSources 渲染不受影响。
    @discardableResult
    func removeMediaSource(id: String) -> Int {
        guard mediaSources.contains(where: { $0.id == id }) else { return 0 }
        let removed = clipsDocument.clipsReferencing(sourceID: id)
        applyClipEdit { $0 = $0.removingSourceWithClips(id: id) }
        sourceImportFailure = nil
        return removed
    }

    /// 来源是否已在时间线任意片段中被引用（素材页「插入末尾」置灰口径；纯查询）。
    func isSourceInserted(id: String) -> Bool { clipsDocument.isSourceInUse(id: id) }

    /// 主素材（`sourceID == nil`）是否仍在时间线中（删光后素材页可重新插入）。
    var isMainSourceInTimeline: Bool { clips.contains { $0.sourceID == nil } }

    /// 池来源片段的名称条文案（时间线来源区分）：来源文件名 + 时长。
    func poolSourceLabel(for clip: EditClip) -> String? {
        guard let id = clip.sourceID else { return nil }
        let name = mediaSources.first(where: { $0.id == id })?.name ?? "素材"
        let duration = mediaSourceInfos[id]?.duration ?? (clip.sourceEnd - clip.sourceStart)
        return "\(name)  \(Self.mediaTimeText(duration))"
    }

    /// 秒 → mm:ss（卡片时长/名称条共用；nil/非有限/非正 → 「—」）。
    static func mediaTimeText(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "—" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// 自然尺寸 → 「宽×高」（未解析 → 「—」）。
    static func mediaResolutionText(_ size: CGSize?) -> String {
        guard let size, size.width > 0, size.height > 0 else { return "—" }
        return "\(Int(size.width.rounded()))×\(Int(size.height.rounded()))"
    }

    /// 重开草稿：为池中尚无元信息的来源异步解析（书签 → 访问 → 时长/尺寸/缩略图）。
    private func loadMediaSourceInfos() {
        for source in mediaSources where mediaSourceInfos[source.id] == nil {
            loadMediaSourceInfo(for: source)
        }
    }

    private func loadMediaSourceInfo(for source: EditMediaSource) {
        guard mediaSourceInfos[source.id] == nil,
              !mediaSourceInfoLoads.contains(source.id) else { return }
        mediaSourceInfoLoads.insert(source.id)
        let id = source.id
        Task { [weak self] in
            guard let self else { return }
            guard let url = Self.resolveMediaSourceURL(source.bookmark) else {
                // Minor：书签解析失败写入显式失败态——卡片显示「素材不可用」，不再永久转圈。
                self.unavailableSourceIDs.insert(id)
                self.mediaSourceInfoLoads.remove(id)
                return
            }
            let scoped = url.startAccessingSecurityScopedResource()
            let info = await Self.resolveMediaSourceInfo(url: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            self.mediaSourceInfoLoads.remove(id)
            if self.mediaSources.contains(where: { $0.id == id }) {
                self.mediaSourceInfos[id] = info
                self.unavailableSourceIDs.remove(id)
            }
        }
    }

    /// 书签 → 可访问 URL（媒体池元信息解析；失败 → nil，不打断其他条目）。
    private static func resolveMediaSourceURL(_ bookmark: Data) -> URL? {
        var isStale = false
        return try? URL(resolvingBookmarkData: bookmark, options: [],
                        relativeTo: nil, bookmarkDataIsStale: &isStale)
    }

    /// 解析来源元信息：时长 + 视频轨自然尺寸（preferredTransform 归位）+ 首帧缩略图。
    /// 任一项失败只是该项为 nil（导入照常完成）。
    private static func resolveMediaSourceInfo(url: URL) async -> MediaSourceInfo {
        let asset = AVURLAsset(url: url)
        var duration: TimeInterval?
        if let seconds = try? await asset.load(.duration).seconds,
           seconds.isFinite, seconds > 0 {
            duration = seconds
        }
        var size: CGSize?
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let natural = try? await track.load(.naturalSize),
           let transform = try? await track.load(.preferredTransform) {
            let rect = CGRect(origin: .zero, size: natural).applying(transform)
            let oriented = CGSize(width: abs(rect.width), height: abs(rect.height))
            if oriented.width > 0, oriented.height > 0 { size = oriented }
        }
        let thumbnail = await mediaSourceThumbnail(url: url)
        return MediaSourceInfo(duration: duration, size: size, thumbnail: thumbnail)
    }

    /// 首帧缩略图（进程级缓存；`appliesPreferredTrackTransform` 归位竖屏素材）。
    private static func mediaSourceThumbnail(url: URL) async -> NSImage? {
        let key = url.standardizedFileURL
        if let cached = mediaSourceThumbnailCache[key] { return cached }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: key))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 180)
        let tolerance = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        guard let cgImage = try? await generator.image(at: .zero).image else { return nil }
        let image = NSImage(cgImage: cgImage,
                            size: NSSize(width: cgImage.width, height: cgImage.height))
        mediaSourceThumbnailCache[key] = image
        return image
    }

    func removeMusic() {
        applyClipEdit { $0.backgroundMusic = nil }
        // 删配乐 → 停（Task 18b：常态预览配乐一并收掉；录制态原有行为不变）。
        stopVoiceoverMusicPlayback()
    }

    func setMusicVolume(_ volume: Double) {
        let clamped = min(max(volume, 0), 1)
        applyClipEdit { $0.backgroundMusic?.volume = clamped }
        // 录制中调音量 → 同步播放器（规格 B8：原声+配乐照常播放）
        voiceoverMusicPlayer?.volume = Float(clamped)
    }

    // MARK: 配音录制配乐（规格 B8：录制时原声+配乐照常播放）

    /// 配乐入点偏移（纯函数）：配音录制从播放头开始，配乐循环铺满（`numberOfLoops = -1`），
    /// 起播位置按配乐时长取模对齐播放头。非有限 / 非正时长 / 负播放头 → 0。可测缝。
    static func musicStartOffset(playhead: TimeInterval, musicDuration: TimeInterval) -> TimeInterval {
        guard playhead.isFinite, playhead > 0, musicDuration.isFinite, musicDuration > 0 else { return 0 }
        return playhead.truncatingRemainder(dividingBy: musicDuration)
    }

    /// 配音录制开始 → 起播配乐（无配乐 / 书签解析失败 → 无操作）。复用既有播放起停时机：
    /// `startVoiceoverRecording` 起播后调用、`stopVoiceoverRecording` 停止。
    // internal（而非 private）：配音配乐播放的最小测试缝（录音本体需麦克风权限，测试不可达）。
    func startVoiceoverMusicPlayback() {
        stopVoiceoverMusicPlayback()
        guard let (player, stopAccess) = makeMusicPlayer() else { return }
        if synthWindow != nil {
            // 合成窗内（定格/倒放）开始配音录制：录制态保持 round 4 语义——配乐不起播，
            // 退出窗（exitSynthWindow）/ seek 出窗时由 resumeVoiceoverMusic 续播。
            player.pause()
        } else {
            player.play()
        }
        voiceoverMusicPlayer = player
        voiceoverMusicAccessStop = stopAccess // 全程持有 security-scoped 访问
        voiceoverMusicOwned = true
    }

    /// 常态预览配乐就位（Task 18b：有配乐即跟随播放）：播放器缺位且非录制路径所有时
    /// 补建并起播——合成窗内外都播（导出对合成窗只静源声，配乐循环铺满全程，与源声的
    /// 静音窗相反）。调用点：起播（beginPlayback）/ 播放中导入配乐（importMusic）。
    private func ensurePreviewMusicPlayer() {
        guard voiceoverMusicPlayer == nil, !voiceoverMusicOwned,
              let (player, stopAccess) = makeMusicPlayer() else { return }
        player.play()
        voiceoverMusicPlayer = player
        voiceoverMusicAccessStop = stopAccess
    }

    /// 构造配乐播放器（循环铺满、音量 = 配乐音量、入点按播放头取模——与导出 loop-from-0
    /// 口径一致）。无配乐 / 书签解析失败 / 打开失败 → nil（含释放已取得的访问）。
    private func makeMusicPlayer() -> (player: AVAudioPlayer, stopAccess: () -> Void)? {
        guard let music = backgroundMusic, let access = resolveMusicAccess() else { return nil }
        do {
            let player = try AVAudioPlayer(contentsOf: access.url)
            player.numberOfLoops = -1 // 循环铺满
            player.volume = Float(music.volume)
            player.currentTime = Self.musicStartOffset(playhead: playhead, musicDuration: player.duration)
            player.prepareToPlay()
            return (player, access.stop)
        } catch {
            NSLog("Editor: 配乐起播失败：\(error)")
            access.stop()
            return nil
        }
    }

    /// 停止配乐播放并释放 security-scoped 访问（停止录制 / 关窗 / 移除配乐时调用）。
    func stopVoiceoverMusicPlayback() {
        voiceoverMusicPlayer?.stop()
        voiceoverMusicPlayer = nil
        voiceoverMusicAccessStop?()
        voiceoverMusicAccessStop = nil
        voiceoverMusicOwned = false
    }

    /// 配乐按当前播放头重定位（保持当前音量与播放/暂停状态）。录制态与常态预览共用
    ///（Task 18b 起 preview 也持有播放器）。规格 B8 / round 3 D：暂停、拖时间线、合成窗
    /// 静音期间配乐必须与成片时间线一致。
    func repositionVoiceoverMusic() {
        guard let player = voiceoverMusicPlayer else { return }
        player.currentTime = Self.musicStartOffset(playhead: playhead, musicDuration: player.duration)
    }

    /// 暂停配乐（播放暂停 / 录制态进入合成窗——round 4 钉测语义）。
    func pauseVoiceoverMusic() {
        voiceoverMusicPlayer?.pause()
    }

    /// 恢复配乐：先按当前播放头重定位再播（暂停期间播放头可能已移动）。
    func resumeVoiceoverMusic() {
        guard let player = voiceoverMusicPlayer else { return }
        player.currentTime = Self.musicStartOffset(playhead: playhead, musicDuration: player.duration)
        player.play()
    }

    // MARK: 配音（Task 11：录制跟随播放头——Ruling L；安全替换归录制器——Ruling N）

    /// 开始录制配音：已在录制 → 不操作；无片段 / 麦克风权限被拒 / 录制器抛错 → 只置
    /// `voiceoverStartFailure`（面板红字提示，不弹窗）；成功启动后清空旧失败提示。
    /// 播放头已在片尾 → 先 seek 到 0；记下播放头为本次起点 → 开录（成片同目录 `<原名>_配音.m4a`）
    /// → 起播。已知限制（Ruling M）：录完后再剪辑时间线，配音不跟随平移。
    func startVoiceoverRecording() async {
        guard !isRecordingVoiceover else { return }
        guard !clips.isEmpty else {
            voiceoverStartFailure = "没有可录制的片段——请先导入视频"
            return
        }
        guard await VoiceoverRecorder.requestMicrophonePermission() else {
            NSLog("Editor: 麦克风权限未授权，配音录制未启动")
            voiceoverStartFailure =
                "麦克风权限未授权——请在系统设置 › 隐私与安全性 › 麦克风 中允许「蜂鸟录屏」"
            return
        }
        // 授权对话框期间的重复点击 / 文档被清空：重验前置条件
        guard !isRecordingVoiceover else { return }
        guard !clips.isEmpty else {
            voiceoverStartFailure = "没有可录制的片段——请先导入视频"
            return
        }
        if Self.shouldAutoStopVoiceover(playhead: playhead, outputDuration: outputDuration) { seek(to: 0) }
        let start = playhead
        do {
            try voiceoverRecorder.start(
                directory: item.url.deletingLastPathComponent(), sourceName: item.name)
        } catch {
            NSLog("Editor: 配音录制启动失败：\(error)")
            voiceoverStartFailure = "配音录制启动失败：\(error.localizedDescription)"
            return
        }
        voiceoverRecordingStart = start
        if !isPlaying {
            settlePlayhead() // 起播落位（与 togglePlay 同款）
            beginPlayback()
        }
        isRecordingVoiceover = true
        voiceoverStartFailure = nil // 成功启动 → 清掉上一次失败提示
        startVoiceoverMusicPlayback() // 规格 B8：录制时配乐照常播放（原声由播放器照常出）
    }

    /// 停止录制配音：暂停播放 → 录制器收尾（时长达标才替换正式文件，否则 nil）→ 有结果则落库
    ///（文件名 = 正式文件名、音量承旧配音 ?? 1、起点 = 本次播放头）；无结果 → 文档不动。
    func stopVoiceoverRecording() {
        guard isRecordingVoiceover else { return }
        endPlayback()
        stopVoiceoverMusicPlayback()
        if let url = voiceoverRecorder.stop() {
            landVoiceover(fileName: url.lastPathComponent,
                          volume: voiceover?.volume ?? 1,
                          start: voiceoverRecordingStart)
        }
        isRecordingVoiceover = false
    }

    /// 配音落库（Task 17 模型缝）：stop 路径的唯一落库口。文件名 / 音量 / 起点三字段在此
    /// 构造——本仓库两次踩过「加字段漏携带」，抽成可钉测的缝。经 `applyClipEdit` 统一闸
    ///（撤销 / 落盘 / validate 一致）。
    func landVoiceover(fileName: String, volume: Double, start: TimeInterval) {
        landVoiceover(EditVoiceover(
            fileName: fileName, volume: volume, startOutputTime: start))
    }

    /// 同上（已构造槽）：`EditVoiceover.startOutputTime` 是 `var`，直接改会绕过 init 钳制；
    /// 落库前统一经 `clampedVoiceover` 归一化。
    func landVoiceover(_ voiceover: EditVoiceover) {
        applyClipEdit { $0.voiceover = Self.clampedVoiceover(voiceover) }
    }

    /// 配音槽归一化（纯函数；Task 17）：起点负值 / NaN / ∞ → 0。
    /// `startOutputTime` 是 `var`，读写面（`clipsDocument` / `applyClipEdit`）都经此收口，
    /// 防直接赋值绕过 `EditVoiceover.init` 的钳制。
    static func clampedVoiceover(_ voiceover: EditVoiceover?) -> EditVoiceover? {
        guard var copy = voiceover else { return nil }
        copy.startOutputTime = EditVoiceover.clampedStart(copy.startOutputTime)
        return copy
    }

    /// 移除配音槽（经 applyClipEdit：撤销可恢复；不删文件）。
    func removeVoiceover() {
        applyClipEdit { $0.voiceover = nil }
    }

    /// 配音音量（钳 0…1；经 applyClipEdit）。
    func setVoiceoverVolume(_ volume: Double) {
        applyClipEdit { $0.voiceover?.volume = min(max(volume, 0), 1) }
    }

    /// 到片尾自动停录（纯函数）：成片时长 > 0 且播放头进入末尾 0.05s 内。
    /// 调用点：periodic 时间观察器每次 playhead 赋值之后；Task 15 的独立时钟路径届时也要调（已记账）。
    static func shouldAutoStopVoiceover(playhead: TimeInterval, outputDuration: TimeInterval) -> Bool {
        outputDuration > 0 && playhead >= outputDuration - 0.05
    }

    // MARK: 音量关键帧（批次 4c-2：成品时间轴锚定，双击音频道添加）

    /// 添加音量关键帧（音频道双击）：同刻已有帧（可能是纯变换帧）→ **并入 volume**；
    /// 同刻无帧才新建。复用变换落帧的并入语义——`EditKeyframe.validate` 对 1e-6 内同刻帧
    /// 去重保留先者，直接 append 会静默吞掉新音量帧（用户双击无反应）或既有变换帧
    ///（静默丢属性）。评审 I2。
    func addKeyframe(at outputTime: TimeInterval, volume: Double) {
        applyClipEdit { document in
            document.keyframes = Self.upsertingKeyframe(
                .volume, value: min(max(volume, 0), 1), at: outputTime, in: document.keyframes)
        }
    }

    /// 拖动音量关键帧（按**拖动起始时间**寻址——validate 重排后下标漂移；时间/音量越邻帧
    /// 界由 validate 排序/去重收口）。**只作用于带 volume 属性的帧**——纯变换帧不属于
    /// 音频车道，不得被拖动写成音量帧（评审 I2）。
    func moveKeyframe(fromOriginalTime original: TimeInterval, to outputTime: TimeInterval, volume: Double) {
        applyClipEdit { document in
            guard let index = document.keyframes.firstIndex(
                where: { abs($0.outputTime - original) < 1e-6 && $0.volume != nil }) else { return }
            var keyframe = document.keyframes[index]
            keyframe.outputTime = max(0, outputTime)
            keyframe.volume = min(max(volume, 0), 1)
            document.keyframes[index] = keyframe
            document.keyframes = EditKeyframe.validate(document.keyframes)
        }
    }

    /// 删除音量关键帧（音频道 ⌥ 点击）：下标由时间线命中给出（原数组下标）；只允许删
    /// `volume != nil` 的帧——纯变换帧不得被音频车道操作删除（评审 I2）。
    func removeKeyframe(at index: Int) {
        guard keyframes.indices.contains(index), keyframes[index].volume != nil else { return }
        applyClipEdit { $0.keyframes.remove(at: index) }
    }

    // MARK: 接缝转场（批次 4c-2：右键接缝添加/删除）

    func addTransition(at seam: Int, kind: EditTransition.Kind) {
        applyClipEdit { $0.transitions[seam] = EditTransition(kind: kind) }
    }

    /// 播放头最近的**内部**接缝下标（seam ∈ 1..<clips.count；片尾缝无转场键不参与；
    /// 与定格/倒放相邻的接缝不参与——validate 会静默剔除其转场，键盘 ⇧⌘T 须与 UI
    /// 接缝把手同口径过滤（评审 M3）；无合格内部接缝 → nil）。
    func nearestSeam(toOutputTime t: TimeInterval) -> Int? {
        guard clips.count >= 2 else { return nil }
        let boundaries = Array(clipsDocument.seamBoundaries(of: clips).dropLast())
        var best: (seam: Int, distance: TimeInterval)?
        for (index, boundary) in boundaries.enumerated() {
            let seam = index + 1
            guard !EditDocument.isSeamAdjacentToSynthesized(seam, clips: clips) else { continue }
            let distance = abs(boundary - t)
            if best == nil || distance < best!.distance {
                best = (seam, distance)
            }
        }
        return best?.seam
    }

    /// 循环切换播放头最近接缝的转场（无 → 黑场 → 溶解 → 无）；返回切换后的种类
    ///（nil = 该缝已无转场）。键盘 ⇧⌘T 与播放行按钮共用。
    @discardableResult
    func cycleTransitionNearPlayhead() -> EditTransition.Kind? {
        guard let seam = nearestSeam(toOutputTime: playhead) else { return nil }
        let current = transitions[seam]?.kind
        let next: EditTransition.Kind? = {
            switch current {
            case nil: return .black
            case .black: return .crossfade
            case .crossfade: return nil
            }
        }()
        if let next {
            addTransition(at: seam, kind: next)
        } else {
            removeTransition(at: seam)
        }
        return next
    }

    /// 播放头最近接缝的转场显示名（无 clip → nil；无转场 → 「无」）。
    var transitionLabelAtPlayhead: String? {
        guard let seam = nearestSeam(toOutputTime: playhead) else { return nil }
        switch transitions[seam]?.kind {
        case .black: return NSLocalizedString("黑场", comment: "Transition kind")
        case .crossfade: return NSLocalizedString("溶解", comment: "Transition kind")
        case nil: return NSLocalizedString("无", comment: "No transition")
        }
    }

    func removeTransition(at seam: Int) {
        applyClipEdit { $0.transitions[seam] = nil }
    }

    /// 设置指定接缝的转场种类（nil = 移除；已有时**替换**不叠加）。左栏转场面板
    /// 与后续 C 批批处理共用入口；kind 非 nil 走 addTransition、nil 走 removeTransition，
    /// 越界缝（如单片段文档）由 validate 统一丢弃。
    func setTransitionKind(at seam: Int, _ kind: EditTransition.Kind?) {
        if let kind {
            addTransition(at: seam, kind: kind)
        } else {
            removeTransition(at: seam)
        }
    }

    /// 改转场时长（EditTransition init 内钳 0.2…2s）。
    func setTransitionDuration(at seam: Int, duration: TimeInterval) {
        applyClipEdit { $0.transitions[seam]?.duration = duration }
    }

    // MARK: 画面变换（剪映 02.png 右侧「画面」面板）

    /// 应用画面变换（滑杆实时；经统一闸 → 撤销栈/草稿）。
    func setTransform(_ newTransform: EditTransform) {
        applyClipEdit { $0.transform = newTransform.validated }
    }

    func resetTransform() {
        applyClipEdit { $0.transform = .identity }
    }

    /// 单轴对齐（Task 13a Ruling Z；剪映 02.png 六向对齐）：**只动一个轴，另一轴不变**。
    /// `margin = (1 − 缩放) / 2`，缩放取**播放头处的生效值**（`effectiveTransform(atOutputTime:
    /// playhead)`——缩放已有关键帧、播放头在帧间时静态值 ≠ 用户所见，按静态算会偏离画面）。
    /// **横向用 `scale`、纵向用 `scaleY ?? scale`**（Task 13b 控制者裁定）：非等比模式
    /// （scaleY 显式设值或有关键帧）下纵向内容尺寸由 scaleY 决定，上下贴边必须按 scaleY 算，
    /// 否则贴不到边（等比模式 scaleY 为 nil → 回落 scale，与横向同一原则）。
    /// **不带 `max(…, 0)` 钳位**：带符号 margin 同时覆盖两个区间——缩小（s < 1）margin 为正，
    /// 放大（s > 1）margin 为负；内容居中时占 `[(1 − s)/2, (1 + s)/2]`，左缘移到 0 的位移 =
    /// `(s − 1)/2`、右缘移到 1 的位移 = `(1 − s)/2`，故左 → `−margin`、右 → `+margin` 恒定成立。
    /// （旧公式 `max((1 − s)/2, 0)` 在 s ≥ 1 时恒为 0，放大溢出画布时对齐反而失效——既有缺陷，
    /// 本任务就地修复；导出与预览都会体现。）
    /// left → offsetX = −margin、right → +margin、centerHorizontally → 0；
    /// top → offsetY = +margin、bottom → −margin、centerVertically → 0（CI y 向上）。
    /// 写入走 `setTransformValue`：偏移已有关键帧时直接改静态字段会被关键帧盖住，看起来像按钮没反应。
    func alignTransform(_ alignment: InspectorAlignment) {
        let effective = effectiveTransform(atOutputTime: playhead)
        let horizontalMargin = (1 - effective.scale) / 2
        let verticalMargin = (1 - (effective.scaleY ?? effective.scale)) / 2
        switch alignment {
        case .left: setTransformValue(.offsetX, -horizontalMargin)
        case .centerHorizontally: setTransformValue(.offsetX, 0)
        case .right: setTransformValue(.offsetX, horizontalMargin)
        case .top: setTransformValue(.offsetY, verticalMargin)
        case .centerVertically: setTransformValue(.offsetY, 0)
        case .bottom: setTransformValue(.offsetY, -verticalMargin)
        }
    }

    /// 行级重置（Task 13a Ruling U）：经 `applyClipEdit`，**摘掉该属性的全部关键帧**（帧因此
    /// 全 nil 的整帧删除）并把静态字段写回默认（scale → 1、scaleY → nil、offsetX / offsetY /
    /// rotationDegrees / cornerRadius → 0）。不能走 `setTransformValue` 同语义——该属性已有
    /// 关键帧时那会在播放头处落一个关键帧，而不是重置。`.volume` → 不操作。
    func resetTransformProperty(_ property: EditKeyframe.Property) {
        guard property != .volume else { Self.assertNotVolume(property, caller: #function); return }
        applyClipEdit { document in
            document.keyframes = Self.removingAllKeyframes(of: property, from: document.keyframes)
            Self.writeDefault(of: property, to: &document.transform)
        }
    }

    /// 该属性是否为默认（行尾 ↺ 置灰口径）：**没有任何关键帧**且静态值为默认（scaleY 的默认是 nil）。
    func isTransformPropertyDefault(_ property: EditKeyframe.Property) -> Bool {
        !hasAnyKeyframe(property)
            && Self.staticValue(of: property, in: transform) == Self.defaultValue(of: property)
    }

    /// 等比缩放开关状态（Task 13a Ruling V）：没有 scaleY 关键帧且 `transform.scaleY == nil`。
    var isProportionalScale: Bool {
        !hasAnyKeyframe(.scaleY) && transform.scaleY == nil
    }

    /// 等比缩放开关：开 → 摘掉 scaleY 的全部关键帧 + `transform.scaleY = nil`；
    /// 关 → `transform.scaleY = 当前生效的 scale`（`effectiveTransform(atOutputTime: playhead).scale`），
    /// **除非它已有值**（已有值时不改动）。
    func setProportionalScale(_ on: Bool) {
        if on {
            applyClipEdit { document in
                document.keyframes = Self.removingAllKeyframes(of: .scaleY, from: document.keyframes)
                document.transform.scaleY = nil
            }
            return
        }
        guard transform.scaleY == nil else { return }
        let effectiveScale = clipsDocument.effectiveTransform(atOutputTime: playhead).scale
        applyClipEdit { $0.transform.scaleY = effectiveScale }
    }

    // MARK: 变换关键帧（剪映自动落帧手感）+ 混合 / 旋转 90° / 翻转（02.png 复刻 Task 9）
    // 本组接口面向六个变换属性；`.volume` 是音量属性——写接口不操作（音量走
    // addKeyframe/moveKeyframe/removeKeyframe/setSourceVolume），读接口按属性泛化天然可用。

    /// 属性 ↔ `EditKeyframe` 字段（七属性皆 `Double?`，单表统一读写）。
    /// 表完整性断言（Task 9 评审）：新增 `Property` 而漏配 keyPath → 该属性的写接口静默无操作，
    /// 首次触表即断（静态存储属性惰性初始化，闭包内断言恰在首次读表时执行一次）。
    private static let keyframeKeyPaths: [EditKeyframe.Property: WritableKeyPath<EditKeyframe, Double?>] = {
        let table: [EditKeyframe.Property: WritableKeyPath<EditKeyframe, Double?>] = [
            .volume: \.volume, .scale: \.scale, .scaleY: \.scaleY, .offsetX: \.offsetX,
            .offsetY: \.offsetY, .rotationDegrees: \.rotationDegrees, .cornerRadius: \.cornerRadius,
        ]
        assert(table.count == EditKeyframe.Property.allCases.count,
               "keyframeKeyPaths 须覆盖 EditKeyframe.Property 全部 case（漏配 = 写接口静默无操作）")
        return table
    }()

    /// `.volume` 误入变换写接口：DEBUG 下断言（测试宿主亦 DEBUG——钉测不要真传）；RELEASE 静默无操作。
    private static func assertNotVolume(_ property: EditKeyframe.Property, caller: StaticString) {
        #if DEBUG
        assertionFailure("\(caller)：\(property) 非变换属性，写接口不操作（音量走 addKeyframe / setSourceVolume）")
        #endif
    }

    /// 该属性是否已有任何关键帧（「已有关键帧」口径：存在该属性非 nil 的帧；只有 volume
    /// 的帧不算任何变换属性的关键帧）。
    private func hasAnyKeyframe(_ property: EditKeyframe.Property) -> Bool {
        keyframes.contains { $0.value(of: property) != nil }
    }

    /// 播放头 ±1e-6 内是否恰有带该属性的帧（检查器菱形按钮高亮用）。
    func hasTransformKeyframe(atPlayhead property: EditKeyframe.Property) -> Bool {
        keyframes.contains { abs($0.outputTime - playhead) < 1e-6 && $0.value(of: property) != nil }
    }

    /// 该属性的全部关键帧时间（升序）。
    func transformKeyframeTimes(_ property: EditKeyframe.Property) -> [TimeInterval] {
        keyframes.filter { $0.value(of: property) != nil }.map(\.outputTime).sorted()
    }

    /// 自动落帧写值（剪映手感）：该属性**无任何关键帧** → 改 `transform` 静态字段（scaleY
    /// 写 `Double?` 字段 = 显式脱离等比）；**已有关键帧** → 播放头 ±1e-6 内有带该属性的帧
    /// 则改该帧，否则落帧（并入同刻既有帧）。经 `applyClipEdit`（撤销栈/草稿）。
    /// `.volume` 非变换属性 → 不操作（音量走 addKeyframe/moveKeyframe/setSourceVolume）。
    /// 非有限值入口拒收（Ruling Y）：NaN 经「并入同刻帧」会让 validate 把整帧丢掉，连带丢掉
    /// 该帧上的音量。
    func setTransformValue(_ property: EditKeyframe.Property, _ value: Double) {
        guard property != .volume else { Self.assertNotVolume(property, caller: #function); return }
        guard value.isFinite else { return }
        guard hasAnyKeyframe(property) else {
            applyClipEdit { document in
                Self.writeStatic(value, of: property, to: &document.transform)
            }
            return
        }
        let time = playhead
        applyClipEdit { document in
            document.keyframes = Self.upsertingKeyframe(
                property, value: value, at: time, in: document.keyframes)
        }
    }

    /// 关键帧开关（检查器菱形按钮）：播放头 ±1e-6 内有带该属性的帧 → 摘除该属性（帧因此
    /// 全 nil → validate 整帧丢）；无 → 落帧，值取 `effectiveTransform(atOutputTime: playhead)`
    /// 的对应属性（scaleY 等比 nil → 回落**生效** `scale`——所见即所落，打帧瞬间画面不变；
    /// 属性不能落 nil）。
    func toggleTransformKeyframe(_ property: EditKeyframe.Property) {
        guard property != .volume else { Self.assertNotVolume(property, caller: #function); return }
        let time = playhead
        if hasTransformKeyframe(atPlayhead: property) {
            applyClipEdit { document in
                document.keyframes = Self.removingKeyframe(property, at: time, from: document.keyframes)
            }
            return
        }
        let effective = clipsDocument.effectiveTransform(atOutputTime: time)
        // 非有限值守卫（Ruling Y，防御性：生效值已过 validated 收口，公开路径实际到不了非有限）
        guard let value = currentValue(of: property, in: effective), value.isFinite else { return }
        applyClipEdit { document in
            document.keyframes = Self.upsertingKeyframe(
                property, value: value, at: time, in: document.keyframes)
        }
    }

    /// 前后跳到该属性最近的关键帧（`direction` > 0 → 严格大于播放头的最近帧；< 0 → 严格
    /// 小于；该方向无帧或 direction == 0 → 不操作）。命中 → `seek(to:)`。
    func jumpTransformKeyframe(_ property: EditKeyframe.Property, direction: Int) {
        let times = transformKeyframeTimes(property)
        let target: TimeInterval?
        if direction > 0 {
            target = times.first { $0 > playhead }
        } else if direction < 0 {
            target = times.last { $0 < playhead }
        } else {
            target = nil
        }
        guard let target else { return }
        seek(to: target)
    }

    /// 渲染帧生效变换（透传 document；检查器读当前值用）。
    func effectiveTransform(atOutputTime t: TimeInterval) -> EditTransform {
        clipsDocument.effectiveTransform(atOutputTime: t)
    }

    /// 设混合模式（经统一闸）。
    func setBlendMode(_ mode: EditBlendMode) {
        applyClipEdit { $0.blendMode = mode }
    }

    /// 混合模式复位为 normal。
    func resetBlendMode() {
        setBlendMode(.normal)
    }

    /// 顺时针 90°：`(当前生效旋转 + 90)` 归一到 (−180, 180]（0→90→180→270→−90），经
    /// `setTransformValue` 同一条自动落帧路径写入——已有关键帧时与滑杆改值手感一致。
    func rotate90Clockwise() {
        let current = clipsDocument.effectiveTransform(atOutputTime: playhead).rotationDegrees
        setTransformValue(.rotationDegrees, Self.normalizedDegrees(current + 90))
    }

    /// 水平翻转开关（flipH 无关键帧属性——不可插值，恒静态）。
    func toggleFlipH() {
        applyClipEdit { $0.transform.flipH.toggle() }
    }

    /// 落帧核心：播放头 ±1e-6 内**带该属性**的帧 → 改该帧该属性；否则**并入同刻既有帧**
    ///（如 volume-only 帧——`EditKeyframe.validate` 对 1e-6 内的帧去重保留先者，另起一帧
    /// 会被静默丢弃，值看似没生效）；同刻无帧才追加新帧。末了过 validate（钳制/排序/去重）。
    private static func upsertingKeyframe(_ property: EditKeyframe.Property, value: Double,
                                          at time: TimeInterval,
                                          in keyframes: [EditKeyframe]) -> [EditKeyframe] {
        guard let keyPath = keyframeKeyPaths[property] else { return keyframes }
        var result = keyframes
        let nearPlayhead = result.indices.filter { abs(result[$0].outputTime - time) < 1e-6 }
        // 同刻帧优先选带该属性的（改值）；否则并入第一帧（保全 volume 等其它属性）
        let target = nearPlayhead.first(where: { result[$0].value(of: property) != nil })
            ?? nearPlayhead.first
        if let index = target {
            result[index][keyPath: keyPath] = value
        } else {
            var frame = EditKeyframe(outputTime: time)
            frame[keyPath: keyPath] = value
            result.append(frame)
        }
        return EditKeyframe.validate(result)
    }

    /// 摘除核心：播放头 ±1e-6 内带该属性的帧 → 该属性置 nil；帧因此全 nil → validate 整帧
    /// 丢弃（「至少一属性非 nil」契约）；无此帧 → 原样返回。
    private static func removingKeyframe(_ property: EditKeyframe.Property, at time: TimeInterval,
                                         from keyframes: [EditKeyframe]) -> [EditKeyframe] {
        guard let keyPath = keyframeKeyPaths[property],
              let index = keyframes.firstIndex(where: {
                  abs($0.outputTime - time) < 1e-6 && $0.value(of: property) != nil
              }) else { return keyframes }
        var result = keyframes
        result[index][keyPath: keyPath] = nil
        return EditKeyframe.validate(result)
    }

    /// 摘除某属性的全部关键帧（行级重置 / 等比开关用）：逐帧该属性置 nil，帧因此全 nil →
    /// validate 整帧丢弃；同帧上的其它属性（如 volume）原样保留。
    private static func removingAllKeyframes(of property: EditKeyframe.Property,
                                             from keyframes: [EditKeyframe]) -> [EditKeyframe] {
        guard let keyPath = keyframeKeyPaths[property] else { return keyframes }
        var result = keyframes
        for index in result.indices { result[index][keyPath: keyPath] = nil }
        return EditKeyframe.validate(result)
    }

    /// 属性的静态默认值（行级重置与 isTransformPropertyDefault 共用；scaleY 的默认是 nil = 等比）。
    private static func defaultValue(of property: EditKeyframe.Property) -> Double? {
        switch property {
        case .scale: return 1
        case .scaleY: return nil
        case .offsetX, .offsetY, .rotationDegrees, .cornerRadius: return 0
        case .volume: return nil // 非变换属性（写入口已排除；读口径下「无帧」即默认）
        }
    }

    /// 属性的静态值（isTransformPropertyDefault 用；与 defaultValue 同为 `Double?` 便于比较）。
    private static func staticValue(of property: EditKeyframe.Property, in transform: EditTransform) -> Double? {
        switch property {
        case .scale: return transform.scale
        case .scaleY: return transform.scaleY
        case .offsetX: return transform.offsetX
        case .offsetY: return transform.offsetY
        case .rotationDegrees: return transform.rotationDegrees
        case .cornerRadius: return transform.cornerRadius
        case .volume: return nil // 非变换属性
        }
    }

    /// 静态字段写回默认（行级重置；调用方已排除 `.volume`）。scaleY 走 nil——`writeStatic` 收
    /// `Double`、对 scaleY 是「显式脱离等比」，两者语义不同，故分开。
    private static func writeDefault(of property: EditKeyframe.Property, to transform: inout EditTransform) {
        switch property {
        case .scale: transform.scale = 1
        case .scaleY: transform.scaleY = nil
        case .offsetX: transform.offsetX = 0
        case .offsetY: transform.offsetY = 0
        case .rotationDegrees: transform.rotationDegrees = 0
        case .cornerRadius: transform.cornerRadius = 0
        case .volume: break // 非变换属性（入口已排除）
        }
    }

    /// 写静态字段（该属性无关键帧分支）。scaleY 是 `Double?`（nil = 等比），与其余 `Double`
    /// 字段类型不同——brief 拟的 `WritableKeyPath<EditTransform, Double?>` 单表不可统一，
    /// 改按属性 switch（调用方已排除 `.volume`）。
    private static func writeStatic(_ value: Double, of property: EditKeyframe.Property,
                                    to transform: inout EditTransform) {
        switch property {
        case .scale: transform.scale = value
        case .scaleY: transform.scaleY = value // 显式脱离等比
        case .offsetX: transform.offsetX = value
        case .offsetY: transform.offsetY = value
        case .rotationDegrees: transform.rotationDegrees = value
        case .cornerRadius: transform.cornerRadius = value
        case .volume: break // 非变换属性（入口已排除）
        }
    }

    /// 属性在生效变换中的当前值（toggle 落帧取值）：scaleY 等比（nil）→ 回落**生效** `scale`
    ///（插值；非静态——scale 已有帧且播放头在帧间时两者不同，取静态会让打帧瞬间画面跳变；
    /// 属性不能落 nil）。
    private func currentValue(of property: EditKeyframe.Property, in effective: EditTransform) -> Double? {
        switch property {
        case .scale: return effective.scale
        case .scaleY: return effective.scaleY ?? effective.scale
        case .offsetX: return effective.offsetX
        case .offsetY: return effective.offsetY
        case .rotationDegrees: return effective.rotationDegrees
        case .cornerRadius: return effective.cornerRadius
        case .volume: return nil // 非变换属性（入口已排除）
        }
    }

    /// 角度归一到 (−180, 180]（270 → −90，−180 → 180；与 EditTransform.validated /
    /// EditKeyframe.clamp 的 ±180 区间同口径）。
    private static func normalizedDegrees(_ degrees: Double) -> Double {
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value <= -180 { value += 360 }
        return value
    }

    // MARK: 画面调整（亮度/对比度/饱和度）

    func setAdjust(_ newAdjust: EditAdjust) {
        applyClipEdit { $0.adjust = newAdjust.validated }
    }

    func resetAdjust() {
        applyClipEdit { $0.adjust = .identity }
    }

    // MARK: 分割 / 删除（剪映 02.png 顶部工具栏）

    /// 在播放头处分割当前 clip：成品时间处把所在 clip 一分为二（共享源切点）。
    /// 倒放段（Task 10a）：刀口按**镜像源时间**寻址（输出起点 ↔ sourceEnd），且时间线前半
    /// 播源尾部 `[切点, sourceEnd)`、后半播 `[sourceStart, 切点)`——数组顺序 = 时间线顺序，
    /// 两半都继承 reversed（正向段行为逐位不变）。拆分本体走文档级 `splittingClip`（与 `freezing`
    /// 共用）：被分割片段右侧接缝上的转场随右半段右移一位（Task 10b 评审修复——此前不重排，
    /// 该键会落在两半之间的分割点）。
    func splitAtPlayhead() {
        let t = playhead
        guard t > 0.05, t < outputDuration - 0.05 else { return }
        var cursor: TimeInterval = 0
        for (index, clip) in clips.enumerated() {
            let start = cursor
            let end = cursor + clip.displayDuration
            cursor = end
            guard t > start + 0.05, t < end - 0.05 else { continue }
            let sourceCut = clip.reversed
                ? clip.sourceEnd - (t - start) * clip.speed
                : clip.sourceStart + (t - start) * clip.speed
            // 刀口源长不足最短约束 → splittingClip nil → `?? $0` 经写入口去重成为无操作
            applyClipEdit { $0 = $0.splittingClip(at: index, sourceTime: sourceCut) ?? $0 }
            return
        }
    }

    /// 播放头所在 clip 的（下标，源时间）——裁剪/分割共用寻址。下标由循环定位；源时间走文档
    /// 映射 `sourceTime(forOutputTime:)`（倒放段镜像、定格段恒 sourceStart），不再手算正向
    /// 公式（Task 10a）。映射以**所在 clip 单独成文、输出时间相对其起点**求值：全文档映射
    /// 对非定格段用 `<=` 收右边界（为成片末点兜底），接缝处会被前一段认领、返回前段末端
    /// 源时间而非本段起点——倒放/有空洞的接缝上会错位。
    private func clipAddress(atOutputTime t: TimeInterval) -> (index: Int, sourceTime: TimeInterval)? {
        guard !clips.isEmpty else { return nil }
        var cursor: TimeInterval = 0
        for (index, clip) in clips.enumerated() {
            let start = cursor
            let end = cursor + clip.displayDuration
            cursor = end
            guard t >= start, t < end else { continue }
            guard let sourceTime = EditDocument(clips: [clip], zoomSegments: [])
                .sourceTime(forOutputTime: t - start) else { return nil }
            return (index, sourceTime)
        }
        return nil
    }

    /// 向左裁剪（剪映 01.png 工具栏）：裁掉播放头所在片段的**已播放**部分（经 trimmedClip
    /// 统一面：被裁输出窗内关键帧丢弃、右侧波纹平移）。正向段 = 入点移到刀口；倒放段上
    /// 「已播放」的一头是源区间**尾部**（输出起点 ↔ sourceEnd）→ 出点移到刀口（Task 10a）。
    func trimLeftAtPlayhead() {
        trimAtPlayhead(cuttingPlayedSide: true)
    }

    /// 向右裁剪（剪映 01.png 工具栏）：裁掉播放头所在片段的**未播放**部分。正向段 = 出点
    /// 移到刀口；倒放段上「未播放」的一头是源区间**头部** → 入点移到刀口（Task 10a）。
    func trimRightAtPlayhead() {
        trimAtPlayhead(cuttingPlayedSide: false)
    }

    /// 裁剪共同实现：刀口 = 播放头所在 clip 的源时间（clipAddress，倒放已镜像）。被裁的一端
    /// ——正向段「已播放」= 源头 / 「未播放」= 源尾；倒放段镜像对调。被裁源长不足最短约束
    /// → 不动作（经 applyClipEdit 无变化去重，不压撤销栈）。
    private func trimAtPlayhead(cuttingPlayedSide: Bool) {
        guard let address = clipAddress(atOutputTime: playhead) else { return }
        applyClipEdit { document in
            guard document.clips.indices.contains(address.index) else { return }
            let clip = document.clips[address.index]
            let cutsSourceHead = clip.reversed ? !cuttingPlayedSide : cuttingPlayedSide
            let cutSourceLength = cutsSourceHead
                ? address.sourceTime - clip.sourceStart
                : clip.sourceEnd - address.sourceTime
            guard cutSourceLength >= EditDocument.minimumClipSourceDuration else { return }
            document = document.trimmedClip(
                at: address.index,
                sourceStart: cutsSourceHead ? address.sourceTime : clip.sourceStart,
                sourceEnd: cutsSourceHead ? clip.sourceEnd : address.sourceTime)
        }
        selectedClipIndex = nil
    }

    /// 删除选中 clip（整段波纹删除）；未选中 → 删除播放头所在 clip。
    func deleteSelectedClip() {
        guard !clips.isEmpty else { return }
        let index = selectedClipIndex
            ?? clipIndex(atOutputTime: min(playhead, max(outputDuration - 0.01, 0)))
        guard let index, clips.indices.contains(index) else { return }
        var cursor: TimeInterval = 0
        for clip in clips.prefix(index) { cursor += clip.displayDuration }
        cutOutputRange(lower: cursor, upper: cursor + clips[index].displayDuration)
        selectedClipIndex = nil
    }

    // MARK: 定格 / 倒放（Task 10b 模型接线；工具栏接线归 Task 14）

    /// 播放头处定格（剪映「定格」）：冻结播放头处源画面 duration 秒（缺省 3s），波纹插入；成功后
    /// 选中定格片段。播放头越界 / 落在定格段内 → 文档函数 nil → 无操作（写入口去重，不压撤销栈）。
    func freezeAtPlayhead(duration: TimeInterval = 3) {
        let t = playhead
        var frozenIndex: Int?
        applyClipEdit { document in
            guard let result = document.freezing(atOutputTime: t, duration: duration) else { return }
            document = result.document
            frozenIndex = result.frozenIndex
        }
        if let frozenIndex {
            selectedClipIndex = frozenIndex
            clampSelections()
        }
    }

    /// 改第 index 个定格段的时长（钳 0.5…10；越界 / 非定格段 → 文档不变 → 写入口去重）。
    func setFrozenDuration(at index: Int, duration: TimeInterval) {
        applyClipEdit { $0 = $0.settingFrozenDuration(at: index, duration: duration) }
    }

    /// 倒放开关（剪映「倒放」）：目标 = 有效选中片段，否则播放头所在片段（接缝处归右段）；
    /// 没有（空文档 / 播放头越界）→ 不操作。
    func toggleReversedAtPlayhead() {
        let target = selectedClipIndex.flatMap { clips.indices.contains($0) ? $0 : nil }
            ?? clipIndex(atOutputTime: playhead)
        guard let target else { return }
        applyClipEdit { $0 = $0.togglingReversed(at: target) }
    }

    // MARK: 导出片段（Task 10c 模型接线；工具栏接线归 Task 14）

    /// 导出选中片段（剪映「导出片段」）：目标 = 有效选中片段（`selectedClipIndex` 在界），
    /// 否则播放头所在片段（接缝处归右段）；没有有效片段（空文档 / 播放头越界）→ 不操作。
    /// 子文档经 `EditDocument.subDocument(forClipAt:)`（单片段、关键帧重锚、无转场），clips
    /// 为空 → 不操作；渲染走列表模型 `renderClip` **独立入口**（`<原名>_片段.mp4`；不删原片、
    /// 不清草稿、不走导出后动作——整片导出 `export()` 的后动作对片段导出是误伤）。
    /// **不**混配乐/配音（片段导出 = 该片段画面 + 其原声，`export()` 的多轨混音在此不复刻）；
    /// 导出参数沿用当前导出面板的 fps / 分辨率 / 编码选择。窗口保持开启，进度条展示渲染进度。
    func exportSelectedClip() {
        let target = selectedClipIndex.flatMap { clips.indices.contains($0) ? $0 : nil }
            ?? clipIndex(atOutputTime: playhead)
        guard let target else { return }
        let sub = clipsDocument.subDocument(forClipAt: target)
        guard !sub.clips.isEmpty else { return }
        // 多源（Phase A-2）：池来源解析失败 → 不启动并记日志（brief 既定——片段导出
        // 无从「跳过再继续」，宁可明确不导出）。
        let access = resolveSourceURLs()
        let poolURLs = access?.resolution.poolURLs ?? [:]
        if let missing = sub.clips.compactMap(\.sourceID).first(where: { poolURLs[$0] == nil }) {
            NSLog("Editor: 导出片段取消——来源解析失败（sourceID=%@）", missing)
            access?.stop()
            return
        }
        let itemRef = item
        let options = exportOptions
        Task { @MainActor in
            defer { access?.stop() }
            await listViewModel.renderClip(
                itemRef, document: sub, poolSourceURLs: poolURLs, options: options)
        }
    }

    /// 多源导出：解析媒体池来源的 security-scoped 书签（多源拼接 Phase A-2）。
    /// 返回解析结果 + **一个总的 stop 闭包**（逐来源 startAccessing 的释放——由调用方
    /// 持有到整次导出结束）。解析失败的来源不阻断导出：不放进 `poolURLs`，渲染侧按
    /// 「该来源片段跳过并记日志」处理（brief 既定）。无池来源时仍返回主源解析（空池）。
    /// 主源升格（模型边界，设计 R1）：nil 引用 → 升格条目插池首位（书签 .securityScope；
    /// 创建失败 → 原样返回 + NSLog，保持现状语义）。同时识别/赋值 mainSourceEntryID：
    /// 升格路径直接赋值；已升格文档按书签解析 URL 与 `item.url` 同文件判定（不
    /// startAccessing——纯身份判定）。
    private func promoteMainSourceIfNeeded(_ document: EditDocument) -> EditDocument {
        if document.clips.contains(where: { $0.sourceID == nil }) {
            let bookmark = (try? item.url.bookmarkData(
                options: .withSecurityScope, includingResourceValuesForKeys: nil,
                relativeTo: nil)) ?? Data()
            guard !bookmark.isEmpty else {
                NSLog("Editor: 主源书签创建失败，保持隐式主源语义（%@）", item.name)
                return document
            }
            let id = UUID().uuidString
            mainSourceEntryID = id
            return document.promotingImplicitMainSource(
                id: id, name: item.name, bookmark: bookmark)
        }
        // 已升格：按书签 URL 身份识别主源条目（重开路径）
        for source in document.mediaSources {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: source.bookmark, options: [],
                                  relativeTo: nil, bookmarkDataIsStale: &stale),
               url.standardizedFileURL == item.url.standardizedFileURL {
                mainSourceEntryID = source.id
                break
            }
        }
        return document
    }

    func resolveSourceURLs() -> (resolution: OfflineZoomRenderer.EditSourceResolution, stop: () -> Void)? {
        var poolURLs: [String: URL] = [:]
        var stops: [() -> Void] = []
        for source in mediaSources {
            var isStale = false
            guard let url = try? URL(
                resolvingBookmarkData: source.bookmark, options: [], relativeTo: nil,
                bookmarkDataIsStale: &isStale) else {
                NSLog("Editor: 媒体池来源书签解析失败，导出时跳过该来源（%@）", source.name)
                continue
            }
            // R1 身份直供（2026-12-19 媒体池平权）：与编辑器锚同文件的条目不经安全域
            // 闸——app 自有文件的无选项书签过不了 startAccessing，直供 item.url。
            if url.standardizedFileURL == item.url.standardizedFileURL {
                poolURLs[source.id] = item.url
                continue
            }
            // startAccessing 返回 false → 该来源访问未获授权，按解析失败处理（不放进
            // poolURLs）；导出侧跳过其片段，片段导出的「解析失败不启动」预检同样覆盖。
            guard url.startAccessingSecurityScopedResource() else {
                NSLog("Editor: 媒体池来源访问未获授权，导出时按解析失败跳过（%@）", source.name)
                continue
            }
            stops.append { url.stopAccessingSecurityScopedResource() }
            poolURLs[source.id] = url
        }
        let stop = { stops.forEach { $0() } }
        return (OfflineZoomRenderer.EditSourceResolution(mainURL: item.url, poolURLs: poolURLs),
                stop)
    }

    /// 配乐 URL 解析（书签 → 可访问 URL；渲染/混音期间保持访问，由调用方 stop）。
    func resolveMusicAccess() -> (url: URL, stop: () -> Void)? {
        guard let music = backgroundMusic else { return nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: music.bookmark,
                                 options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) else {
            NSLog("Editor: 配乐书签解析失败（%@）", music.name)
            return nil
        }
        let scoped = url.startAccessingSecurityScopedResource()
        return (url, { if scoped { url.stopAccessingSecurityScopedResource() } })
    }

    /// 成片总时长（摘要行/比例尺面——时间线即成品轨）。
    var outputDuration: TimeInterval { clipsDocument.outputDuration }

    /// 源裁切总量（源时长 − clips 覆盖源长；摘要行展示）。
    var totalCutSeconds: TimeInterval {
        max(sourceDuration - clips.reduce(0) { $0 + ($1.sourceEnd - $1.sourceStart) }, 0)
    }

    /// 导出时长（= 成片时长）。
    var exportDuration: TimeInterval { outputDuration }

    /// 是否含剪辑痕迹（导出名分流）。
    var hasEdits: Bool { clipsDocument.hasEdits(sourceDuration: sourceDuration) }

    /// 缩放段映射到成品时间轴（画布铺排用）。
    var mappedZoomSegments: [ZoomSegment] { clipsDocument.mappedZoomSegments() }

    /// 抓播放头当前帧存为封面（剪映 01.png「封面」按钮复刻）：
    /// 源时间取成品→源映射，PNG 落成片同目录 `<原名>_封面.png`。
    func saveCoverFrame() {
        let source = clipsDocument.sourceTime(forOutputTime: playhead)
            ?? clipsDocument.sourceTime(forOutputTime: min(playhead, outputDuration))
        guard let source else { return }
        let url = item.url
        Task.detached(priority: .utility) { [weak self] in
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            guard let result = try? await generator.image(
                at: CMTime(seconds: source, preferredTimescale: 600)).image else { return }
            let coverURL = url.deletingLastPathComponent()
                .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "_封面.png")
            let bitmap = NSBitmapImageRep(cgImage: result)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
            try? FileManager.default.removeItem(at: coverURL)
            try? png.write(to: coverURL)
            NSLog("Editor: 封面已存 %@", coverURL.lastPathComponent)
        }
    }

    /// 播放头所在/成品时间所在 clip 的下标（选中面板兜底）。
    func clipIndex(atOutputTime t: TimeInterval) -> Int? {
        var cursor: TimeInterval = 0
        for (index, clip) in clips.enumerated() {
            let span = clip.displayDuration
            if t < cursor + span { return index }
            cursor += span
        }
        return nil
    }


    /// 时间线上第 `index` 段的显示区间（拖拽预览优先——预览未落库，仅供绘制）。
    func displayedRange(at index: Int) -> (start: TimeInterval, end: TimeInterval) {
        guard segments.indices.contains(index) else { return (0, 0) }
        if let preview = dragPreview, preview.index == index {
            return (preview.start, preview.end)
        }
        return (segments[index].start, segments[index].end)
    }

    /// 预估导出大小展示文案（源码率 × 剪除后时长 × 编码系数；未就绪/退化 → 「—」）。
    var estimatedSizeText: String {
        let bytes = ZoomEditorLogic.estimatedExportBytes(
            sourceSizeBytes: item.sizeBytes, sourceDuration: exportDuration, codec: codec)
        guard bytes > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var exportOptions: ExportVideoOptions {
        ExportVideoOptions(fps: fpsChoice.fps, maxHeight: heightChoice.maxHeight, codec: codec)
    }

    /// 开始导出（编辑器「开始导出」按钮）：编排经列表模型（单飞门/进度 hop/通知/入列
    /// 在 `renderZoom`）；窗口保持开启，进度条展示渲染进度。剪除段随编排传入（渲染侧
    /// 折叠时间线 + 命名分流 `_剪辑.mp4`）。渲染成功后多轨混音（Task 8）：配乐（循环铺满）
    /// + 配音（一次直插），任一存在则合一次 `muxAudioTracks`，原地替换成片（tmp 导出后替换）。
    func export() {
        let document = currentDocument()
        let hasEditsFlag = hasEdits
        let itemRef = item
        // 多源（Phase A-2）：池来源 security-scoped 访问由本次导出持有，渲染结束后统一释放。
        let access = resolveSourceURLs()
        Task { @MainActor in
            defer { access?.stop() }
            let rendered = await listViewModel.renderZoom(
                itemRef, segments: document.zoomSegments, clips: document.clips,
                keyframes: document.keyframes, transitions: document.transitions,
                transform: document.transform, adjust: document.adjust,
                blendMode: document.blendMode,
                overlays: document.overlays, // C-1 Task 4：叠层元素接进导出（成品轴，渲染侧 validate）
                sourceVolume: document.sourceVolume, // Task 18b：原声音量接进导出（0 = 消除原声）
                mediaSources: document.mediaSources,
                poolSourceURLs: access?.resolution.poolURLs ?? [:],
                options: exportOptions)
            guard let rendered else { return }
            // 混音轨编排：配乐（书签 → 可访问 URL，混音期间保持访问）+ 配音（成片同目录按
            // 文件名寻址——Task 11 录制器写入；起点 = 录制时的播放头位置，Ruling L）。配音文件
            // 不在 → 跳过配音并记日志，不阻断导出；两者皆无（或音量 ≈ 0）→ 不混音，成片原样。
            var tracks: [OfflineZoomRenderer.AdditionalTrack] = []
            var stopMusicAccess: (() -> Void)?
            if let music = document.backgroundMusic, music.volume > 0.01,
               let access = resolveMusicAccess() {
                stopMusicAccess = access.stop
                tracks.append(OfflineZoomRenderer.AdditionalTrack(url: access.url, volume: Float(music.volume), loop: true))
            }
            if let voiceover = document.voiceover, voiceover.volume > 0.01 {
                let voiceoverURL = itemRef.url.deletingLastPathComponent()
                    .appendingPathComponent(voiceover.fileName)
                if FileManager.default.fileExists(atPath: voiceoverURL.path) {
                    tracks.append(OfflineZoomRenderer.AdditionalTrack(
                        url: voiceoverURL, volume: Float(voiceover.volume), loop: false,
                        start: voiceover.startOutputTime))
                } else {
                    NSLog("Editor: 配音文件不存在，跳过配音混音（%@）", voiceover.fileName)
                }
            }
            guard !tracks.isEmpty else { return }
            defer { stopMusicAccess?() }
            do {
                let tmpURL = rendered.deletingLastPathComponent().appendingPathComponent(
                    ".mux_\(UUID().uuidString).mp4")
                try await OfflineZoomRenderer.muxAudioTracks(
                    editedURL: rendered, tracks: tracks, outputURL: tmpURL)
                _ = try FileManager.default.replaceItemAt(rendered, withItemAt: tmpURL)
                NSLog("Editor: 混音完成（%ld 轨）", tracks.count)
            } catch {
                NSLog("Editor: 混音失败（保留未混音成片）：\(error)")
            }
            _ = hasEditsFlag
        }
    }

    /// 统一闸执行点：修改 → validate → 落库 → 草稿即时存盘（try? 尽力而为——草稿是
    /// 便利持久化，写失败不阻断编辑，失败形态归真机验收观察）。
    /// 无变化去重（Task 10a）：先在副本上算出 validate 后结果，与编辑前文档（本就是
    /// validate 形态）`==` → 直接返回——不压撤销栈、不清 redo、不落库、不存草稿。
    /// 合并期内（Ruling T）：压栈 / 落盘改走 `commitUndoSnapshot` / `commitDraftSave`。
    private func applyEdit(_ edit: (inout [ZoomSegment]) -> Void) {
        let before = clipsDocument
        var document = before
        edit(&document.zoomSegments)
        let validated = EditDocument.validate(document)
        guard validated != before else { return }
        commitUndoSnapshot()
        segments = validated.zoomSegments
        clips = validated.clips
        sourceVolume = validated.sourceVolume
        backgroundMusic = validated.backgroundMusic
        keyframes = validated.keyframes
        transitions = validated.transitions
        transform = validated.transform
        adjust = validated.adjust
        blendMode = validated.blendMode
        voiceover = validated.voiceover
        mediaSources = validated.mediaSources
        overlays = validated.overlays
        commitDraftSave()
        schedulePreviewRebuild() // 多源：防抖重建合成（单源 guard 直接返回）
    }

    /// 剪除段统一闸：修改 → `CutSegment.validate` → 落库 → 草稿即时存盘（同 applyEdit 纪律）
    /// → 边界观察器重挂（播放跳剪主通道跟随最新剪除段）。
    // MARK: 撤销/重做（快照栈——EditDocument 值语义；⌘Z / ⇧⌘Z + 工具行按钮）

    private var undoStack: [EditDocument] = []
    private var redoStack: [EditDocument] = []
    /// 栈深上限（防长会话无界增长；超限弃最旧）。
    private static let undoLimit = 100
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false

    /// 变更前快照（applyEdit/applyClipEdit 入口调用；清 redo 分支）。
    private func pushUndo() {
        undoStack.append(currentDocument())
        if undoStack.count > Self.undoLimit { undoStack.removeFirst() }
        redoStack.removeAll()
        syncUndoFlags()
    }

    private func currentDocument() -> EditDocument {
        EditDocument(clips: clips, zoomSegments: segments,
                     sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
                     keyframes: keyframes, transitions: transitions, transform: transform,
                     adjust: adjust, blendMode: blendMode, voiceover: voiceover,
                     overlays: overlays, mediaSources: mediaSources)
    }

    private func applyDocument(_ document: EditDocument) {
        segments = document.zoomSegments
        clips = document.clips
        sourceVolume = document.sourceVolume
        backgroundMusic = document.backgroundMusic
        keyframes = document.keyframes
        transitions = document.transitions
        transform = document.transform
        adjust = document.adjust
        blendMode = document.blendMode
        voiceover = document.voiceover
        mediaSources = document.mediaSources
        overlays = document.overlays
        clampTimelineOffset()
        selectedClipIndex = nil
        selectedIndex = nil
        saveDocument()
        selectedIndex = nil
        schedulePreviewRebuild() // 撤销/重做等整文档替换：多源按新文档重建
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(currentDocument())
        applyDocument(previous)
        // 合并期标记复位（Task 13b 控制者裁定）：begin → 编辑（压一条、置「已变化」）→ undo
        // 弹掉该条 → 若不复位，其后的编辑因「期内已变化」不再压栈（那次编辑不可撤销），且
        // undo 残留的 redo 不会被清（事后 redo 会跳走新状态）。撤销语义本身不动。
        coalescedEditChanged = false
        syncUndoFlags()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(currentDocument())
        applyDocument(next)
        // 与 undo 同口径复位合并期标记（防御性：undo 已复位，此处保证 redo 后同样从干净态续编）。
        coalescedEditChanged = false
        syncUndoFlags()
    }

    private func syncUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    // MARK: 写入口合并（Task 13a Ruling T：一次手势 = 一条撤销 + 一次落盘）

    /// 合并期深度。口径：**计数**——`beginCoalescedEdit` +1、`endCoalescedEdit` −1、减到 0 收口。
    /// 嵌套（begin 两次 end 两次）由最外层 end 收口（不错位）；未 begin 就 end → 深度已 0，
    /// 直接返回（不崩、不吞掉下一次合并期）。
    private var coalescedEditDepth = 0
    /// 本次合并期内是否已有过真变化（无变化编辑直接返回、不置位；end 收口时据此决定是否存草稿）。
    private var coalescedEditChanged = false

    /// 进入合并期（滑杆 `onEditingChanged` 开始拖动时调）：期内首次真变化照常压一条撤销栈
    ///（快照 = 手势开始前），其后不再压栈、不存草稿、不清 redo；`@Published` 字段仍逐次更新
    ///（预览实时）。未合并时两个写入口行为与之前逐位一致。
    func beginCoalescedEdit() {
        coalescedEditDepth += 1
    }

    /// 退出合并期（最外层）：期内有过变化 → 存一次草稿并同步撤销标志；没有变化 → 什么都不做。
    func endCoalescedEdit() {
        guard coalescedEditDepth > 0 else { return }
        coalescedEditDepth -= 1
        guard coalescedEditDepth == 0 else { return }
        guard coalescedEditChanged else { return }
        coalescedEditChanged = false
        saveDocument()
        syncUndoFlags()
    }

    /// 写入口压栈决策（两闸共用；无变化已在调用方提前返回）：未合并 → 每次压栈（现状）；
    /// 合并期内 → 仅首次真变化压栈，其后不压、不清 redo。
    private func commitUndoSnapshot() {
        if coalescedEditDepth == 0 || !coalescedEditChanged { pushUndo() }
        if coalescedEditDepth > 0 { coalescedEditChanged = true }
    }

    /// 写入口落盘决策：未合并 → 每次存草稿（现状）；合并期内 → 不存，`endCoalescedEdit` 收口时存一次。
    private func commitDraftSave() {
        if coalescedEditDepth == 0 { saveDocument() }
    }

    // MARK: 键盘工作流（空格/←→/Home/End 路由在 opener；步进动作在此）

    /// 逐帧步进（缺省帧率 1/30s）。
    func stepFrames(_ count: Int) {
        scrub(to: playhead + TimeInterval(count) / 30.0)
    }

    func stepSeconds(_ seconds: TimeInterval) {
        scrub(to: playhead + seconds)
    }

    /// 播放头时间码（剪映同款 HH:MM:SS:FF @30）。
    var playheadTimecode: String { ZoomTimelineGeometry.timecode(playhead) }
    /// 成片时长时间码。
    var durationTimecode: String { ZoomTimelineGeometry.timecode(outputDuration) }

    /// 片段流写入口（无变化去重同 applyEdit：validate 后结果 == 编辑前文档 → 直接返回，
    /// 不压撤销栈、不清 redo、不落库、不存草稿——Task 10a；frozen 邻接缝拖拽每个鼠标事件
    /// 一次 moveSeam 曾逐次压栈落盘）。
    /// 合并期内（Ruling T）：压栈 / 落盘改走 `commitUndoSnapshot` / `commitDraftSave`。
    private func applyClipEdit(_ edit: (inout EditDocument) -> Void) {
        let before = clipsDocument
        var document = before
        edit(&document)
        var validated = EditDocument.validate(document)
        // 配音起点在写入口收口（Task 17）：startOutputTime 是 var，防绕过 init 钳制。
        validated.voiceover = Self.clampedVoiceover(validated.voiceover)
        guard validated != before else { return }
        commitUndoSnapshot()
        clips = validated.clips
        segments = validated.zoomSegments
        sourceVolume = validated.sourceVolume
        backgroundMusic = validated.backgroundMusic
        keyframes = validated.keyframes
        transitions = validated.transitions
        transform = validated.transform
        adjust = validated.adjust
        blendMode = validated.blendMode
        voiceover = validated.voiceover
        mediaSources = validated.mediaSources
        overlays = validated.overlays
        clampTimelineOffset() // 时长可能变短（波纹删除）——平移不得越界
        clampSelections() // 过期选中下标置 nil（防 SwiftUI Binding 越界）
        commitDraftSave()
        schedulePreviewRebuild() // 多源：防抖重建合成（单源 guard 直接返回）
    }

    /// 草稿落盘（两段表合一文档；尽力而为）。
    private func saveDocument() {
        try? listViewModel.saveDraft(currentDocument(), for: item)
    }

    // MARK: 覆盖轨叠层（C-1 基建：唯一写入口 applyOverlayEdit 统一闸；UI 接线归 C-2 起各批）

    /// 覆盖轨统一闸（完整复刻 applyEdit 纪律）：快照 → 修改 → validate → 无变化去重闸
    /// → 落库 → 草稿存盘。validate 尾部把叠层钳到成品时长内（越界端点收口，钳后退化
    /// 的元素丢弃）；叠层不改轨道结构，全字段镜像仅为纪律统一（validate 不会在此改动
    /// 其余字段——入闸前文档已是 validate 形态）。
    private func applyOverlayEdit(_ edit: (inout [EditOverlay]) -> Void) {
        let before = clipsDocument
        var document = before
        edit(&document.overlays)
        let validated = EditDocument.validate(document)
        guard validated != before else { return }
        commitUndoSnapshot()
        overlays = validated.overlays
        clips = validated.clips
        segments = validated.zoomSegments
        sourceVolume = validated.sourceVolume
        backgroundMusic = validated.backgroundMusic
        keyframes = validated.keyframes
        transitions = validated.transitions
        transform = validated.transform
        adjust = validated.adjust
        blendMode = validated.blendMode
        voiceover = validated.voiceover
        mediaSources = validated.mediaSources
        commitDraftSave()
        schedulePreviewRebuild() // 多源：防抖重建合成（单源 guard 直接返回；签名不变则不重建）
    }

    /// 改叠层成品时间区间（C-2 拖拽接线）：闸内 validate + 钳制——越界端点钳到成品时长
    /// 内，钳后跨度 < 最短时长的元素被 validate 丢弃（整体拖出成片 = 删除，与模型口径一致）。
    func setOverlayTimeRange(id: String, start: TimeInterval, end: TimeInterval) {
        applyOverlayEdit { overlays in
            guard let index = overlays.firstIndex(where: { $0.id == id }) else { return }
            overlays[index].start = start
            overlays[index].end = end
        }
    }

    /// 删除叠层（顺带清除指向它的选中态；未指向被删元素的选中态保留）。
    func removeOverlay(id: String) {
        applyOverlayEdit { overlays in
            overlays.removeAll { $0.id == id }
        }
        if selectedOverlayID == id { selectedOverlayID = nil }
    }

    /// 当前选中的文本叠层（kind 过滤——选中 box 等非文本元素时为 nil；C-3 字幕页签
    /// 复用此锚点）。
    var selectedTextOverlay: EditOverlay? {
        overlays.first { $0.id == selectedOverlayID && $0.kind == .text }
    }

    /// 创建叠层（真创建入口，替换 C-1 测试缝）：经统一闸 append——闸有变化（validate
    /// 存活）则置为选中并返回 id；被丢（越界钳后退化 / 非有限 / id 撞既有元素）→
    /// 返回 nil 不置选中。
    @discardableResult
    func addOverlay(_ overlay: EditOverlay) -> String? {
        let before = overlays
        applyOverlayEdit { $0.append(overlay) }
        guard overlays != before else { return nil }
        selectedOverlayID = overlay.id
        return overlay.id
    }

    /// 文本叠层创建便捷入口：默认窗 [p, p + defaultWindowDuration) 预钳进成品轴
    ///（p = playhead ?? self.playhead；贴近片尾前移 start 保跨度，成品轴装不下则被
    /// validate 丢弃）——组元素全走 `addOverlay` 落闸，本入口只做组元素与窗口钳制。
    @discardableResult
    func addTextOverlay(
        at playhead: TimeInterval? = nil,
        rect: CGRect = EditOverlay.defaultTextRect,
        text: String = "默认文本",
        fillHex: String = "#FFFFFF",
        fontName: String = "system",
        fontSize: Double = EditOverlay.defaultFontSize,
        strokeHex: String = "",
        strokeWidth: Double = 0,
        entrance: EditOverlay.Entrance = .none
    ) -> String? {
        let anchor = playhead ?? self.playhead
        let start = min(anchor, max(0, outputDuration - EditOverlay.defaultWindowDuration))
        return addOverlay(EditOverlay(
            kind: .text, start: start, end: start + EditOverlay.defaultWindowDuration,
            rect: rect, fillHex: fillHex, text: text, fontName: fontName,
            fontSize: fontSize, strokeHex: strokeHex, strokeWidth: strokeWidth,
            entrance: entrance))
    }

    /// 叠层字段定点改（镜像 setOverlayTimeRange 纪律）：闸内按 id 定位——缺 id 无操作
    ///（无变化去重闸兜底，不产生撤销快照）；字段越界经 validate 钳制。
    func updateOverlay(id: String, mutate: (inout EditOverlay) -> Void) {
        applyOverlayEdit { overlays in
            guard let index = overlays.firstIndex(where: { $0.id == id }) else { return }
            mutate(&overlays[index])
        }
    }

    /// 定点修改：对旧段拷贝先算出**编辑后期望值**，validate 后按期望值回找选中下标
    ///（validate 可能重排——按值回找使选中跟随段走；编辑段被丢弃（重叠）时回找失败
    /// → 保持原下标不变，UI 层提示段表已规整）。
    private func updateSegment(at index: Int, mutate: (inout ZoomSegment) -> Void) {
        guard segments.indices.contains(index) else { return }
        var expected = segments[index]
        mutate(&expected)
        applyEdit { mutate(&$0[index]) }
        if let newIndex = segments.firstIndex(of: expected) {
            selectedIndex = newIndex
        }
    }

    /// 剪除段定点修改（剪除段无选中概念，仅统一闸 + 防越界）。
    /// 片段定点修改（validate 后按值回找选中下标）。
    private func updateClip(at index: Int, mutate: (inout EditClip) -> Void) {
        guard clips.indices.contains(index) else { return }
        var expected = clips[index]
        mutate(&expected)
        applyClipEdit { mutate(&$0.clips[index]) }
        if let newIndex = clips.firstIndex(of: expected) {
            selectedClipIndex = newIndex
        }
    }

    /// 播放跟随（放大时）：播放头逼近/越过右缘 → 视窗左移，播放头保持距左缘 8%
    ///（剪映同款滚动跟随）。zoom = 1 全程可见无需跟随。
    private func followPlayheadIfNeeded() {
        guard isPlaying, timelineZoom > 1.001, timelineDuration > 0 else { return }
        let span = timelineDuration / timelineZoom
        let rightEdge = timelineOffset + span
        if playhead > rightEdge - span * 0.08 || playhead < timelineOffset {
            timelineOffset = ZoomTimelineGeometry.clampedOffset(
                playhead - span * 0.08,
                sourceDuration: timelineDuration, zoom: timelineZoom)
        }
    }

    // MARK: 播放时钟（Task 15：定格/倒放合成窗 + 30Hz ticker）

    /// 起播：合成窗内直接进入虚拟时钟（播放器保持暂停），否则正常起播；统一挂 ticker。
    private func beginPlayback() {
        // 评审 round 1（Important 1）：多源合成未就绪（首次构建中/失败）时不启动播放——
        // 否则 ticker 空转、按钮/拖动无反应，形成静默死锁。状态由 UI 明示（preparing/failed）。
        if usesCompositionPlayback, previewCompositionPlayer == nil {
            isPlaying = false
            return
        }
        isPlaying = true
        playerPausedTickCount = 0 // 起播：清原生暂停去抖
        ensurePreviewMusicPlayer() // 常态配乐就位（Task 18b；录制态播放器已由起录路径建好）
        // 多源（Phase B-1）：合成即成品时间线（变速已由 scaleTimeRange 表达）——
        // 直接播放合成，不进入源↔成品映射/合成窗虚拟时钟。
        if usesCompositionPlayback {
            player.pause() // 源片播放器在合成路径不参与播放
            if let compositionPlayer = previewCompositionPlayer {
                let target = min(max(playhead, 0), max(outputDuration, 0))
                // 起播前有零容差 seek（settlePlayhead 已发一发，此处再钉目标位）——
                // play() 必须经 thenPlay 等落定回调，在飞调用会挂起视频解码输出
                //（音频/时钟照走、画面冻结，真机 2026-12-19 实锤；回归测试
                // testBeginPlaybackDefersPlayUntilCompositionSeekSettles）。
                seekCompositionPlayer(compositionPlayer, to: target, thenPlay: true)
                resumeVoiceoverMusic()
            } else {
                // 合成未就绪：落定后由安装路径按播放头起播。
                pendingCompositionSeek = min(max(playhead, 0), max(outputDuration, 0))
            }
            startPlaybackTicker()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let window = SynthPlaybackClock.window(containing: playhead, document: clipsDocument) {
            enterSynthWindow(window, nowWall: now)
        } else {
            appliedPreviewRate = 1 // play() 本身即 1×
            player.play()
            applyPreviewRate(for: playhead)
            resumeVoiceoverMusic() // 录制配乐从当前播放头续播（round 3 D）
        }
        startPlaybackTicker()
    }

    /// 停播：暂停在倒放窗中间时先把播放器钉到当前镜像源帧（覆盖层随即隐藏，
    /// 暂停态预览仍是当前画面）；定格窗播放器本就在冻结点，无需处理。
    private func endPlayback() {
        // 多源（Phase B-1）：停合成播放器即可（无合成窗/镜像源帧钉位需求）。
        if usesCompositionPlayback {
            previewCompositionPlayer?.pause()
            pauseVoiceoverMusic()
            resetPreviewRateState()
            playerPausedTickCount = 0
            isPlaying = false
            stopPlaybackTicker()
            resetSynthPlaybackState()
            return
        }
        if let window = synthWindow, window.reversed,
           let source = synthSourceTime(at: playhead) {
            // 钉到当前镜像帧；落定前观察器不得用旧位置反写播放头。
            seekPlayer(toSource: source)
        }
        player.pause()
        pauseVoiceoverMusic() // 录制配乐随播放暂停（round 3 D）
        resetPreviewRateState()
        playerPausedTickCount = 0
        isPlaying = false
        stopPlaybackTicker()
        resetSynthPlaybackState()
    }

    /// 1/30s ticker（主运行循环 `.common`：拖拽/菜单展开期间仍推进）。CADisplayLink
    /// 自 macOS 14 才有，部署目标 13.0 故用 Timer。
    private func startPlaybackTicker() {
        guard playbackTicker == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.playbackTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        playbackTicker = timer
    }

    private func stopPlaybackTicker() {
        playbackTicker?.invalidate()
        playbackTicker = nil
    }

    /// 恢复闸暂停豁免上限（round 5，评审 g2）：豁免仅覆盖闸持有墙钟 < 0.5s 的**恢复
    /// 落定窗**（实测几十 ms）。0.5s ≫ 落定窗，负载下复活「模型自己恢复被误判成
    /// 用户暂停」竞态的概率可忽略。
    static let synthExitResumeExemptionLimit: TimeInterval = 0.5

    /// 合成窗内原生拖动的漂移判定阈值（快赢批 Task 5）：窗内播放器被钉在窗锚点源时间
    ///（enterSynthWindow 的 seek），实测位置偏离锚点源时间超过该值 = AVPlayerView 原生
    /// 控件拖动（不经模型 `seek(to:)`）。0.25s ≫ seek 落定噪声（零容差本地 seek 实测
    /// 毫秒级落定），≪ 用户可感知的拖动幅度。
    static let synthWindowDragDriftThreshold: TimeInterval = 0.25

    /// 合成路径暂停态原生拖动的同步阈值（快赢批 Task 5）：观察器回调的播放器时间与
    /// 播放头偏差超过该值才回写（±0.05s 钉测口径；正常落位两者相等，不触发回写）。
    static let compositionPausedDragSyncThreshold: TimeInterval = 0.05

    /// 合成窗退出恢复闸的**暂停豁免**判定（纯函数；快赢批 round 2 引入豁免、round 5 加
    /// 有限上界并裁定只看墙上界）。豁免成立 = 闸持有中（锚点非 nil）且持有墙钟 < 上限。
    /// 无上界时闸持有期释放检查不可达（ticker 的 `.paused` 分支早退、观察器不回写），
    /// 用户在恢复落定窗内按下的**真暂停**会被无限期忽略（模型 isPlaying 恒 true、
    /// ticker 空转、播放头钉在窗尾）——上界过期后照常接受（两拍去抖语义保持）。
    /// 在飞 seek 不进本判定：ticker 的 pending 前置分支已先行豁免（语义同快赢批
    /// round 2）；观察器**不带** pending 子句（round 5 控制者裁定）——恢复 seek 在飞
    /// 的瞬态窗（<0.5s）内不回写 isPlaying，消除 0.25s 恢复抖动；>0.5s 的病态悬挂
    /// 照常接受暂停（届时接受的可感知代价远小于抖动）。锚点缺失 → 不豁免（保守）。
    nonisolated static func exemptsSynthExitResumePause(sinceWall: TimeInterval?,
                                                        nowWall: TimeInterval) -> Bool {
        guard let sinceWall else { return false }
        return nowWall - sinceWall < synthExitResumeExemptionLimit
    }

    /// 播放单拍（播放期间**唯一**写 `playhead` 的地方）。internal 而非 private：测试
    /// 需要确定性地模拟「原生暂停后的下一拍」（Timer/观察器赛跑会掩盖竞态）。
    func playbackTick() {
        guard isPlaying else {
            stopPlaybackTicker()
            resetSynthPlaybackState()
            return
        }
        // 多源（Phase B-1）：合成路径独立单拍（播放器时间 = 成品时间，无需映射/合成窗）。
        if usesCompositionPlayback {
            multiSourcePlaybackTick()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime

        // 合成窗：播放器已暂停，播放头由墙钟虚拟推进（定格静帧 / 倒放逐帧投覆盖层）。
        if let clock = synthClock, let window = synthWindow {
            // 合成窗内原生拖动生效（快赢批 Task 5）：窗内播放器期望钉在窗锚点源时间
            //（enterSynthWindow 的 seek，经 pendingSeekSource 跟踪落定）——pending 空
            // 且实测位置偏离锚点源时间超过阈值 = AVPlayerView 原生控件拖动（不经模型
            // `seek(to:)`）。复用既有 seek 分支落位：源 → `outputTime(forSourceTime:)`
            // → `seek(to:)`（进/出窗语义全在 seek 内，零新逻辑）；拖进剪除区映射 nil →
            // 保持现位（该落点不可寻址，沿袭既有「忽略」口径）。
            if pendingSeekSource == nil,
               let expectedSource = synthSourceTime(at: clock.anchorOutput) {
                let draggedSource = player.currentTime().seconds
                if draggedSource.isFinite,
                   abs(draggedSource - expectedSource) > Self.synthWindowDragDriftThreshold,
                   let mappedOutput = clipsDocument.outputTime(forSourceTime: draggedSource) {
                    seek(to: mappedOutput)
                    return
                }
            }
            let advanced = clock.advanced(nowWall: now)
            if advanced >= window.end - 1e-9 {
                exitSynthWindow(window)
            } else {
                playhead = min(max(advanced, 0), max(outputDuration, 0))
                if window.reversed { requestReversedOverlayFrame(at: playhead) }
                followPlayheadIfNeeded()
                checkVoiceoverAutoStop()
            }
            return
        }

        // 模型发起的 seek 尚未落定：本拍不读播放器位置（旧位置会把播放头拉回、
        // 甚至重新映回刚退出的合成窗），也**不得**据此判原生暂停——`togglePlay()`
        // 先 `settlePlayhead()` → seek 再 `play()`，seek 在飞时播放器可能是 `.paused`，
        // 单拍判定会让用户刚按的播放立刻自己停掉（评审复跑实锤）。落定后自然恢复。
        // 必须放在 `.paused` 判定之前（或等价地在判定条件里加 `pendingSeekSource == nil`）。
        if pendingSeekSource != nil {
            playerPausedTickCount = 0
            followPlayheadIfNeeded()
            checkVoiceoverAutoStop()
            return
        }

        // 原生传输控件暂停（`AVPlayerView` 悬浮键 / 原生拖动，不经过 `endPlayback`）：
        // **两拍去抖**才接受（见 `playerPausedTickCount`；`play()` 到真正开播之间偶发
        // 一拍 `.paused`），停表并清速率缓存。必须放在合成窗分支之后——合成窗内播放器
        // 是我们主动 `pause()` 的，不能当成用户暂停（那会中断定格/倒放虚拟时钟）。
        // 合成窗退出后的**恢复落定窗**同样豁免（快赢批 round 2 实测）：exitSynthWindow
        // 的恢复 seek 落定 → 传输重启之间播放器有几十毫秒 `.paused` 瞬态，负载下超过
        // 两拍，去抖会把模型自己主动的恢复误判成用户暂停——播放自己停（实测失败态
        // `isPlaying=false` 而 `timeControlStatus` 已 `.playing`）。恢复闸
        // （`synthExitResumePlayhead`）未释放前不计数，语义同上方 pendingSeek 豁免；
        // 用户此刻真按暂停，闸释放（传输重启后的下一拍）即被接受，延迟不可感知。
        // round 5 上界（评审 g2）：豁免仅限闸持有墙钟 < 0.5s——超界后照常计数接受。
        // 无上界时闸持有期释放检查不可达（本分支早退），用户的真暂停会被无限期忽略。
        // 在飞 seek 不进判定：pending 分支已前置豁免（语义不变）。
        if player.timeControlStatus == .paused {
            if Self.exemptsSynthExitResumePause(
                sinceWall: synthExitResumeSinceWall, nowWall: now) {
                playerPausedTickCount = 0
                followPlayheadIfNeeded()
                checkVoiceoverAutoStop()
                return
            }
            playerPausedTickCount += 1
            if playerPausedTickCount >= 2 {
                playerPausedTickCount = 0
                isPlaying = false
                pauseVoiceoverMusic() // 原生暂停同款（round 3 D）
                stopPlaybackTicker()
                resetPreviewRateState()
                return
            }
            followPlayheadIfNeeded()
            checkVoiceoverAutoStop()
            return
        }
        playerPausedTickCount = 0

        // 普通播放：源时间 → 成品播放头（Task 15 缺陷修复——此前把源时间直赋播放头，
        // 有剪切点/变速/倒放时播放头跑偏并可能超出成片时长）。
        let previousPlayhead = playhead
        let previousSource = lastPlaybackSourceTime
        let source = player.currentTime().seconds
        var entrySuppressed = false
        if source.isFinite {
            // 播放器**原生传输控件**拖动不经过模型的 `seek(to:)`（不设 pendingSeekSource）：
            // 大幅源跳变按 seek 处理——本拍不判穿越，否则用户拖过合成段后会被强行
            // `playhead = window.start` 重播一遍，拖到的位置被无视。
            if PlayheadTick.isUntrackedJump(previousSource: previousSource,
                                            currentSource: source,
                                            pendingSeek: pendingSeekSource) {
                entrySuppressed = true
                synthExitResumePlayhead = nil
                synthExitResumeSource = nil
                synthExitResumeSinceWall = nil // 未跟踪跳变清闸 → 豁免锚点同步清零
            }
            let tick = PlayheadTick.update(
                sourceTime: source, actualPlayerTime: player.currentTime().seconds,
                document: clipsDocument)
            if let seekSource = tick.seekToSource {
                // 走 seekPlayer 让 pending 闸生效——否则播放器位置未更新前每拍都会重复 seek。
                seekPlayer(toSource: seekSource)
            }
            playhead = tick.playhead
            lastPlaybackSourceTime = source
        }

        // 合成窗退出后的恢复闸：播放器 seek 容差可能落在窗尾前，映射会把播放头拉回窗内；
        // 钳在窗尾并**同时暂停成品轴与源轴**的穿越判定，直到成品/源都追到恢复点。
        if let resume = synthExitResumePlayhead {
            if SynthPlaybackClock.holdsSynthExitResume(
                resumePlayhead: resume, resumeSource: synthExitResumeSource,
                playhead: playhead, source: source) {
                if playhead < resume { playhead = resume }
                entrySuppressed = true
            } else {
                synthExitResumePlayhead = nil
                synthExitResumeSource = nil
                synthExitResumeSinceWall = nil // 闸释放（双轴追上）→ 豁免锚点同步清零
            }
        }

        // 合成窗进入判定（Critical 修复）：不能只信映射后的单点播放头。定格段的零长源区间
        // 不被源映射认领（源过冻结点后直接映到窗后），倒放段的镜像映射会把播放头从窗首
        // 跳到窗尾/窗前——必须看「本次推进是否穿过窗起点」；倒放另用源区间穿越兜底。
        // `entrySuppressed` = 未跟踪跳变（按 seek 处理）或窗尾恢复闸生效中。
        if !entrySuppressed {
            let crossingEntry = SynthPlaybackClock.nextSynthEntry(
                previousPlayhead: previousPlayhead, mappedPlayhead: playhead,
                document: clipsDocument)
            let reversedSourceEntry = source.isFinite
                ? SynthPlaybackClock.nextReversedSourceEntry(
                    previousSourceTime: previousSource, sourceTime: source,
                    document: clipsDocument)
                : nil
            if let entry = crossingEntry ?? reversedSourceEntry,
               let window = SynthPlaybackClock.window(containing: entry, document: clipsDocument) {
                // 穿越进入一律从**窗起点**起播（映射可能已跳到窗尾甚至窗外，不能拿它当锚点）。
                playhead = window.start
                enterSynthWindow(window, nowWall: now)
                followPlayheadIfNeeded()
                checkVoiceoverAutoStop()
                return
            }
        }

        // 播放头已在定格/倒放段内（如 seek 落点/起播落点）→ 从当前位置由虚拟时钟接管。
        if let window = SynthPlaybackClock.window(containing: playhead, document: clipsDocument) {
            enterSynthWindow(window, nowWall: now)
            followPlayheadIfNeeded()
            checkVoiceoverAutoStop()
            return
        }

        // 到达成片末尾（含尾部剪掉区）：播放头停在末尾并收播。
        if outputDuration > 0, playhead >= outputDuration - 0.05 {
            finishPlaybackAtEnd()
            return
        }

        // 变速段预览速度（Task 16）：播放头所在片段速度 → player.rate；切段/暂停/
        // 进入合成窗都回到 1×（合成窗速率无意义且播放器本就暂停）。
        applyPreviewRate(for: playhead)
        followPlayheadIfNeeded()
        checkVoiceoverAutoStop()
    }

    /// 按播放头所在片段速度设置预览速率。只在正常播放（非合成窗）时写 `player.rate`；
    /// 与缓存相同则跳过（避免每拍重复赋值打断播放器）。
    private func applyPreviewRate(for playhead: TimeInterval) {
        // 多源（Phase B-1）：合成已用 scaleTimeRange 表达速度，播放速率恒 1×；
        // 再按片段速度写 rate 会二次变速（合成路径不复用该逻辑）。
        guard !usesCompositionPlayback else {
            appliedPreviewRate = 1
            return
        }
        guard isPlaying, synthClock == nil, synthWindow == nil else { return }
        let desired = PreviewPlaybackRate.desired(playhead: playhead, document: clipsDocument)
        // 「在播」判定：playing，或已请求播放但仍在缓冲（rate > 0）。paused 时 rate 为 0
        // ——这正是原生暂停的形态，绝不能写回非 0 rate。
        let isPlayerPlaying = player.timeControlStatus == .playing || player.rate > 0
        if PreviewPlaybackRate.shouldWrite(
            playerRate: player.rate, desired: desired, isPlayerPlaying: isPlayerPlaying) {
            player.rate = desired
        }
        // 已暂停 / 正在缓冲：只更新缓存，绝不写非 0 rate（会把暂停的播放器起播）。
        appliedPreviewRate = desired
    }

    /// 暂停 / 进入合成窗时的速率缓存复位。**不写 `player.rate = 1`**——对已暂停的
    /// AVPlayer 赋非 0 速率会重新起播；`player.pause()` 已把实际速率归 0，下次
    /// `play()` 从 1× 起，再由 `applyPreviewRate` 调到目标值。
    private func resetPreviewRateState() {
        appliedPreviewRate = 1
    }

    private func enterSynthWindow(_ window: (start: TimeInterval, end: TimeInterval, reversed: Bool),
                                  nowWall: TimeInterval) {
        playerPausedTickCount = 0 // 进合成窗：播放器主动暂停，去抖计数作废
        if voiceoverMusicOwned {
            pauseVoiceoverMusic()  // 录制态（round 4 钉测）：合成窗内配乐静音，出窗续播
        } else {
            resumeVoiceoverMusic() // 常态预览（Task 18b）：合成窗只静源声，配乐继续播
        }
        synthWindow = window
        // 锚点取当前播放头：穿越进入时调用方已把它钉到窗起点；窗内起播则从落点续推。
        synthClock = SynthPlaybackClock(anchorWall: nowWall, anchorOutput: playhead)
        player.pause()
        resetPreviewRateState() // 合成窗内播放器暂停：预览速率回到 1×
        lastPlaybackSourceTime = nil
        synthExitResumePlayhead = nil
        synthExitResumeSource = nil
        synthExitResumeSinceWall = nil // 合成窗重入清闸 → 豁免锚点同步清零
        overlayRequestToken += 1 // 窗外在途帧作废
        lastOverlayBucket = nil
        if window.reversed {
            // 播放器先钉到当前镜像源帧作兜底底图；覆盖层帧到达后覆盖其上。
            // 快赢批 Task 5：经 seekPlayer 跟踪落定（pendingSeekSource）——在飞期间
            // ticker 的窗内拖动漂移检测不得拿旧位置误判原生拖动（相邻合成窗切换时源
            // 锚点跨窗跳变，旧位置与新房锚点源时间差必然超阈值）。
            if let source = synthSourceTime(at: playhead) {
                seekPlayer(toSource: source)
            }
            requestReversedOverlayFrame(at: playhead)
        } else {
            // 定格：播放器暂停在冻结源时刻 → 本身就是静帧，无需覆盖层。
            // 快赢批 Task 5：同上，seek 跟踪落定（漂移检测的在飞闸）。
            previewOverlayHandler?(nil)
            if let source = firstSourceTime(atOutputBoundary: window.start) {
                seekPlayer(toSource: source)
            }
        }
    }

    private func exitSynthWindow(_ window: (start: TimeInterval, end: TimeInterval, reversed: Bool)) {
        synthClock = nil
        synthWindow = nil
        lastPlaybackSourceTime = nil
        overlayRequestToken += 1
        lastOverlayBucket = nil
        previewOverlayHandler?(nil)
        playhead = min(max(window.end, 0), max(outputDuration, 0))

        // 窗尾紧接另一合成窗（相邻定格/倒放）→ 直接进入，别让播放器在两者间乱跳。
        if let next = SynthPlaybackClock.window(containing: window.end, document: clipsDocument) {
            enterSynthWindow(next, nowWall: ProcessInfo.processInfo.systemUptime)
            return
        }
        // 窗尾 = 成片末尾 / 窗后无可播放帧 → 收播。
        guard outputDuration > 0, window.end < outputDuration - 1e-9,
              let source = firstSourceTime(atOutputBoundary: window.end) else {
            finishPlaybackAtEnd()
            return
        }
        synthExitResumePlayhead = window.end // 恢复闸（见 playbackTick）
        synthExitResumeSinceWall = ProcessInfo.processInfo.systemUptime // 豁免上界锚点（round 5）
        synthExitResumeSource = source
        seekPlayer(toSource: source) // 落定前 ticker 不读旧暂停位置（防重入合成窗）
        appliedPreviewRate = 1
        player.play()
        resumeVoiceoverMusic() // 窗尾恢复播放：配乐按新播放头续播（round 3 D；常态预览 Task 18b 重对齐后续播）
        // 窗尾后第一段的目标速率（边界用极小 ε 归到下一段，避免映射 `<=` 把窗尾归前段）。
        applyPreviewRate(for: min(window.end + 1e-6, max(outputDuration, window.end)))
    }

    private func finishPlaybackAtEnd() {
        playhead = max(outputDuration, 0)
        player.pause()
        previewCompositionPlayer?.pause() // 多源（Phase B-1）；单源恒 nil
        pauseVoiceoverMusic() // 常态配乐随播放收束（Task 18b；录制态由自动停录路径一并释放）
        resetPreviewRateState()
        isPlaying = false
        stopPlaybackTicker()
        resetSynthPlaybackState()
        // 配音片尾自动停（ticker 路径不经过周期观察器）。
        if isRecordingVoiceover { stopVoiceoverRecording() }
    }

    private func resetSynthPlaybackState() {
        synthClock = nil
        synthWindow = nil
        lastPlaybackSourceTime = nil
        synthExitResumePlayhead = nil
        synthExitResumeSource = nil
        synthExitResumeSinceWall = nil
        overlayRequestToken += 1
        lastOverlayBucket = nil
        previewOverlayHandler?(nil)
    }

    /// 配音片尾自动停（Task 11 遗留）：ticker 路径不经过周期观察器，须在此检查。
    private func checkVoiceoverAutoStop() {
        guard isRecordingVoiceover,
              Self.shouldAutoStopVoiceover(playhead: playhead, outputDuration: outputDuration) else { return }
        stopVoiceoverRecording()
    }

    /// 输出边界 `t`（某片段起点）处的**第一帧**源时间：正向 = sourceStart；倒放 = sourceEnd
    ///（倒放段输出起点播源尾部）；定格 = sourceStart（冻结点）。`t` 不在片段起点
    ///（含成片末尾）→ nil。窗尾恢复播放必须用这个口径：`sourceTime(forOutputTime:)` 在
    /// 接缝处用 `<=` 把边界归前段（倒放段会返回 sourceStart，画面会跳回段首）。
    private func firstSourceTime(atOutputBoundary t: TimeInterval) -> TimeInterval? {
        guard t.isFinite, t >= 0 else { return nil }
        var cursor: TimeInterval = 0
        for clip in clips {
            let start = cursor
            cursor += clip.displayDuration
            if abs(start - t) < 1e-6 {
                if clip.frozenDuration != nil { return clip.sourceStart }
                return clip.reversed ? clip.sourceEnd : clip.sourceStart
            }
            if start > t + 1e-6 { break }
        }
        return nil
    }

    /// 合成窗内成品时间 → 源时间（直接用片段区间计算）。不能用
    /// `clipsDocument.sourceTime(forOutputTime:)` 的窗首值：文档映射在接缝用 `<=`
    /// 把边界归前段，倒放窗首会返回**上一段**的源末端而不是倒放段第一帧（sourceEnd）。
    /// 窗内（不含右边界）/定格返回冻结点；窗外 nil。
    private func synthSourceTime(at outputTime: TimeInterval) -> TimeInterval? {
        guard outputTime.isFinite, outputTime >= 0 else { return nil }
        var cursor: TimeInterval = 0
        for clip in clips {
            let start = cursor
            let end = start + clip.displayDuration
            cursor = end
            guard clip.frozenDuration != nil || clip.reversed else { continue }
            guard outputTime >= start, outputTime < end else { continue }
            if clip.frozenDuration != nil { return clip.sourceStart }
            return clip.sourceEnd - (outputTime - start) * clip.speed
        }
        return nil
    }

    // MARK: 倒放预览覆盖层（0.1s 源时间桶 + 1/30 容差抽帧缓存）

    private func ensureOverlayGenerator() -> AVAssetImageGenerator {
        if let overlayGenerator { return overlayGenerator }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: item.url))
        generator.appliesPreferredTrackTransform = true
        let tolerance = CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        overlayGenerator = generator
        return generator
    }

    private func requestReversedOverlayFrame(at outputTime: TimeInterval) {
        guard let source = synthSourceTime(at: outputTime) else {
            previewOverlayHandler?(nil)
            return
        }
        let bucket = Int((source * 10).rounded(.down))
        guard bucket != lastOverlayBucket else { return }
        lastOverlayBucket = bucket
        if let cached = overlayFrameCache.object(forKey: NSNumber(value: bucket)) {
            previewOverlayHandler?(cached.image)
            return
        }
        // 节流：同一时刻只让一个请求在飞。在飞期间的后续目标只更新 lastOverlayBucket，
        // 当前请求完成后由回调追最新桶（4K/慢盘下避免请求堆积）。
        guard !overlayRequestInFlight else { return }
        startOverlayFrameRequest(bucket: bucket)
    }

    /// 发起一次抽帧。**无论是否最新都先写缓存**（否则慢速取帧会被持续的新 token 淘汰，
    /// 缓存永远为空、覆盖层永久空白）；token 只决定这一帧是否立即上屏。
    private func startOverlayFrameRequest(bucket: Int) {
        overlayRequestInFlight = true
        let generator = ensureOverlayGenerator()
        let time = CMTime(seconds: Double(bucket) / 10.0, preferredTimescale: 600)
        overlayRequestToken += 1
        let token = overlayRequestToken
        // 继承主 actor 隔离的 Task：`image(at:)` 是 async（内部自行离主线程取帧），
        // 回写在同一 actor 上，无需 detached + MainActor.run（也避免 Sendable 捕获告警）。
        Task { [weak self, generator, time, token, bucket] in
            let result = try? await generator.image(at: time)
            guard let self else { return }
            self.overlayRequestInFlight = false
            if let result {
                let frame = OverlayFrame(result.image)
                let cost = result.image.bytesPerRow * result.image.height
                self.overlayFrameCache.setObject(
                    frame, forKey: NSNumber(value: bucket), cost: cost) // 先缓存
                if self.overlayRequestToken == token {
                    self.previewOverlayHandler?(frame.image) // 仅最新请求上屏
                }
            }
            // 在飞期间目标桶已更新 → 追赶最新目标（缓存命中直接上屏，否则再取一帧）。
            if let latest = self.lastOverlayBucket, latest != bucket {
                if let cached = self.overlayFrameCache.object(forKey: NSNumber(value: latest)) {
                    self.previewOverlayHandler?(cached.image)
                } else {
                    self.startOverlayFrameRequest(bucket: latest)
                }
            }
        }
    }

    // MARK: 多源合成预览（Phase B-1：防抖重建 / 播放器换人 / 合成路径单拍）

    /// 文档变化 → 多源文档防抖（~300ms）重建合成。单源文档且无活动合成会话：清理
    /// 可能残留的合成（池被清空等降级场景）后直接返回——既有路径零副作用。
    /// 活动会话内降级单源 → 继续重建（round 2：合成路径不回退，照常 replaceCurrentItem）。
    private func schedulePreviewRebuild(immediate: Bool = false, force: Bool = false) {
        // 文档变化 → 来源集合可能变化（媒体池插入等）：增量补载新来源的缩略图/波形
        //（幂等，已请求的来源跳过）。放在 guard 之前——单源文档同样可能补载。
        loadFilmstrip()
        loadWaveform()
        guard usesCompositionPlayback else {
            // Phase B-2 顺手项：`previewPreparation != .ready` 也纳入清理条件——多源首次
            // 构建失败（无播放器/无任务/无访问）后降级单源时，仅靠旧条件会跳过清理，
            // 失败态残留在单源 UI 上（状态永不复位）。
            if previewRebuildTask != nil || previewSourceAccessStop != nil
                || isPreparingPreview || previewPreparation != .ready {
                teardownMultiSourcePreview()
            }
            return
        }
        let input = PreviewCompositionInput(clips: clips, mediaSources: mediaSources)
        // 结构未变（如仅关键帧/画面变换编辑）→ 不重建。
        if !force, input == installedPreviewInput, previewCompositionPlayer != nil { return }
        // 首次构建（无播放器）→ 显式 .preparing；重建期旧播放器仍可播 → 保持 .ready。
        if previewCompositionPlayer == nil {
            previewPreparation = .preparing
        }
        previewBuildGeneration += 1
        let generation = previewBuildGeneration
        previewRebuildTask?.cancel()
        previewRebuildTask = Task { [weak self] in
            guard let self else { return }
            let debounce = immediate ? 0 : self.previewRebuildDebounceForTesting
            if debounce > 0 {
                try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            await self.rebuildPreviewComposition(generation: generation, input: input)
        }
    }

    /// 失败态「重试」按钮入口：强制立即重建（不受结构签名去重影响）。
    /// round 2：会话判定（降级单源但合成会话仍活的文档同样可能失败，重试必须可达）。
    func retryPreviewBuild() {
        guard usesCompositionPlayback else { return }
        previewPreparation = .preparing
        schedulePreviewRebuild(immediate: true, force: true)
    }

    /// 异步构建合成（来源 security-scoped 访问在构建期间持有；成功后转交播放生命周期）。
    private func rebuildPreviewComposition(generation: Int,
                                           input: PreviewCompositionInput,
                                           attempt: Int = 0) async {
        defer {
            if generation == previewBuildGeneration {
                previewRebuildTask = nil
                isPreparingPreview = false
            }
        }
        guard generation == previewBuildGeneration else { return }
        isPreparingPreview = true
        previewBuildAttemptCountForTesting += 1
        if previewCompositionPlayer == nil {
            previewPreparation = .preparing
        }
        let document = EditDocument(clips: input.clips, zoomSegments: [],
                                    mediaSources: input.mediaSources)
        let access = previewSourceResolutionProviderForTesting?() ?? resolveSourceURLs()
        guard let access else {
            if previewCompositionPlayer == nil, generation == previewBuildGeneration {
                previewPreparation = .failed("媒体池来源解析不可用")
            }
            return
        }
        do {
            let builder = previewCompositionBuilderForTesting ?? { document, resolution, helpers in
                try await MultiSourcePreviewComposition.buildPreviewComposition(
                    document: document, resolution: resolution, helpers: helpers)
            }
            let composition = try await builder(document, access.resolution, helperStore)
            // 代次已过期（构建期间又编辑）/ 任务取消 / 会话已关闭（降级单源且无播放器）
            // → 丢弃本次结果。
            guard generation == previewBuildGeneration, !Task.isCancelled,
                  usesCompositionPlayback else {
                access.stop()
                return
            }
            installedPreviewInput = input
            previewBuildCountForTesting += 1
            // 先换人（替换 currentItem）再释放旧来源访问：旧合成在换人前仍可能读源。
            let previousAccessStop = previewSourceAccessStop
            previewSourceAccessStop = access.stop
            installCompositionPlayer(with: composition)
            previousAccessStop?()
        } catch is CancellationError {
            access.stop()
        } catch {
            access.stop()
            // 自动重试一次（评审 round 1）：首次失败立即重试，仍失败才进入 .failed。
            if attempt < 1, generation == previewBuildGeneration, !Task.isCancelled {
                NSLog("多源预览：合成构建失败，自动重试一次（%@）", String(describing: error))
                await rebuildPreviewComposition(
                    generation: generation, input: input, attempt: attempt + 1)
                return
            }
            guard generation == previewBuildGeneration, !Task.isCancelled else { return }
            if previewCompositionPlayer != nil {
                // 重建失败但旧播放器仍在：保留可播的旧预览（状态保持 .ready）。
                previewPreparation = .ready
                NSLog("多源预览：重建失败，保留旧播放器（%@）", String(describing: error))
            } else {
                previewPreparation = .failed(Self.previewFailureReason(error))
                isPlaying = false
                NSLog("多源预览：合成构建失败（已重试），预览不可用（%@）",
                      String(describing: error))
            }
        }
    }

    /// 失败原因（UI 覆盖层短文案；自定义错误优先用其 description）。
    private static func previewFailureReason(_ error: Error) -> String {
        // Error 本身满足 CustomStringConvertible：自定义错误取 description，其余取类型描述。
        String(describing: error)
    }

    /// 安装合成构建结果（真机黑屏修复 round 2：换 item 不换 player）。
    /// **会话内复用单一 AVPlayer 实例**——首次构建创建一次；此后重建只
    /// `replaceCurrentItem`。AVPlayerView 绑定的 player 实例不变，视频层天然跟随
    ///（换实例后视频层不重挂 = 音频照响画面黑，诊断报告 2026-12-05）；周期观察器
    /// 绑 player 不绑 item，跨替换存活，无需摘挂。替换前按模型播放头落位、保持播放态。
    private func installCompositionPlayer(with composition: AVMutableComposition) {
        let target = min(max(playhead, 0), max(outputDuration, 0))
        let wasPlaying = isPlaying
        if let existing = previewCompositionPlayer {
            // 重建：同一实例换 currentItem（pendingCompositionSeek 语义不变，作用于同一实例）。
            let newItem = AVPlayerItem(asset: composition)
            existing.replaceCurrentItem(with: newItem)
            // 画质档跨重建存活（E 批 Task 4 应用点②）：新 item 必须重带当前档。
            newItem.preferredMaximumResolution = playbackQuality.preferredMaximumResolution
            existing.volume = Float(sourceVolume)
            previewPreparation = .ready
            seekCompositionPlayer(existing, to: target, thenPlay: wasPlaying)
            if wasPlaying {
                ensurePreviewMusicPlayer()
                resumeVoiceoverMusic()
                if playbackTicker == nil { startPlaybackTicker() }
            }
            return
        }
        // 首次构建：创建播放器实例（会话内此后不再新建）。
        let newItem = AVPlayerItem(asset: composition)
        let newPlayer = AVPlayer(playerItem: newItem)
        removeCompositionTimeObserver()
        newPlayer.volume = Float(sourceVolume)
        // 画质档首建即生效（E 批 Task 4 应用点①）：选档先于首建也必须带上。
        newItem.preferredMaximumResolution = playbackQuality.preferredMaximumResolution
        previewCompositionPlayer = newPlayer
        previewPreparation = .ready
        activePlayerHandler?(newPlayer) // 主动推新播放器（本窗口族 updateNSView 只走一次）
        installCompositionTimeObserver(on: newPlayer)
        seekCompositionPlayer(newPlayer, to: target, thenPlay: wasPlaying)
        if wasPlaying {
            ensurePreviewMusicPlayer()
            resumeVoiceoverMusic()
            if playbackTicker == nil { startPlaybackTicker() }
        }
    }

    /// 合成 seek（零容差：播放头 = 播放器时间，±0.05s 钉测口径）。`thenPlay` = 落定
    /// 回调里起播——零容差 seek 在飞时立即 play() 会挂起视频解码输出（音频/时钟照走、
    /// 画面冻结，真机 2026-12-19 实锤），所有播放中的合成 seek 一律经本参数延迟起播；
    /// 落定时若模型已停播（isPlaying == false）则不起播（期间用户暂停）。
    private func seekCompositionPlayer(_ player: AVPlayer, to time: TimeInterval,
                                       thenPlay: Bool = false) {
        pendingCompositionSeek = time
        compositionSeekToken += 1
        let token = compositionSeekToken
        player.seek(
            to: CMTime(seconds: time, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.compositionSeekToken == token else { return }
                self.pendingCompositionSeek = nil
                guard thenPlay, self.isPlaying else { return }
                player.play()
            }
        }
    }

    /// 合成路径 seek：播放头直接落位（无源↔成品映射），播放中保持播放状态。
    private func seekComposition(to outputTime: TimeInterval) {
        playhead = outputTime
        playerPausedTickCount = 0
        player.pause() // 源片播放器不参与合成预览
        resetSynthPlaybackState()
        resetPreviewRateState()
        if let compositionPlayer = previewCompositionPlayer {
            // 播放中拖动：同样延迟到落定回调起播（在飞 play() 挂视频解码，同根因）。
            seekCompositionPlayer(compositionPlayer, to: outputTime, thenPlay: isPlaying)
        } else {
            pendingCompositionSeek = outputTime // 合成就绪时由安装路径落位
        }
        repositionVoiceoverMusic()
    }

    /// 合成播放器 periodic 观察器：①「原生传输控件起播」补挂 ticker/配乐；②暂停态
    /// 原生拖动同步播放头（快赢批 Task 5：暂停时 30Hz ticker 已停，观察器是唯一同步点
    /// ——seek 触发的时间跳变会触发一次观察器回调；只回写播放头，不触发播放）。
    /// 播放中播放头单一写者仍是 30Hz ticker。
    private func installCompositionTimeObserver(on player: AVPlayer) {
        compositionTimeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self, weak player] time in
            Task { @MainActor in
                guard let self, let player, self.previewCompositionPlayer === player,
                      self.pendingCompositionSeek == nil else { return }
                if player.timeControlStatus == .playing, !self.isPlaying {
                    self.isPlaying = true
                    self.ensurePreviewMusicPlayer()
                    self.resumeVoiceoverMusic()
                    if self.playbackTicker == nil { self.startPlaybackTicker() }
                } else if player.timeControlStatus != .playing,
                          time.seconds.isFinite,
                          abs(time.seconds - self.playhead) > Self.compositionPausedDragSyncThreshold {
                    // 暂停态原生拖动（AVPlayerView 拖动条不经模型 `seek(to:)`）：播放头
                    // 对齐到播放器时间（钳进成片时长）。不写 isPlaying / 不起播传输。
                    self.playhead = min(max(time.seconds, 0), max(self.outputDuration, 0))
                }
            }
        }
    }

    private func removeCompositionTimeObserver() {
        if let compositionTimeObserver {
            previewCompositionPlayer?.removeTimeObserver(compositionTimeObserver)
        }
        compositionTimeObserver = nil
    }

    /// 合成路径单拍：播放器时间 = 成品时间；原生暂停两拍去抖（与单源路径同语义）。
    private func multiSourcePlaybackTick() {
        if pendingCompositionSeek != nil {
            playerPausedTickCount = 0
            followPlayheadIfNeeded()
            checkVoiceoverAutoStop()
            return
        }
        guard let compositionPlayer = previewCompositionPlayer else {
            followPlayheadIfNeeded()
            checkVoiceoverAutoStop()
            return
        }
        if compositionPlayer.timeControlStatus == .paused {
            playerPausedTickCount += 1
            if playerPausedTickCount >= 2 {
                playerPausedTickCount = 0
                isPlaying = false
                pauseVoiceoverMusic()
                stopPlaybackTicker()
                resetPreviewRateState()
                return
            }
            followPlayheadIfNeeded()
            checkVoiceoverAutoStop()
            return
        }
        playerPausedTickCount = 0
        let current = compositionPlayer.currentTime().seconds
        if current.isFinite {
            playhead = min(max(current, 0), max(outputDuration, 0))
        }
        if outputDuration > 0, playhead >= outputDuration - 0.05 {
            finishPlaybackAtEnd()
            return
        }
        followPlayheadIfNeeded()
        checkVoiceoverAutoStop()
    }

    /// 关窗/降级清理：停播、摘除合成观察器、释放来源访问与临时合成。
    private func teardownMultiSourcePreview() {
        // Phase B-2 顺手项：失败态（无播放器/无任务/无访问）同样要走到清理，否则
        // `previewPreparation` 卡在 .failed，降级单源后状态不复位。
        guard previewCompositionPlayer != nil || previewRebuildTask != nil
                || previewSourceAccessStop != nil || isPreparingPreview
                || previewPreparation != .ready else { return }
        previewBuildGeneration += 1
        previewRebuildTask?.cancel()
        previewRebuildTask = nil
        removeCompositionTimeObserver()
        previewCompositionPlayer?.pause()
        previewCompositionPlayer?.replaceCurrentItem(with: nil)
        previewCompositionPlayer = nil
        activePlayerHandler?(player) // 降级单源：推回源片播放器（同上，updateNSView 不触发）
        previewSourceAccessStop?()
        previewSourceAccessStop = nil
        pendingCompositionSeek = nil
        compositionSeekToken += 1
        isPreparingPreview = false
        previewPreparation = .ready // 单源/降级清理后状态复位（单源 UI 不消费）
        installedPreviewInput = nil
    }

    /// 测试缝：等待当前（及被替换后的）防抖重建任务完成。
    func awaitPreviewBuildForTesting() async {
        for _ in 0..<8 {
            guard let task = previewRebuildTask else { return }
            await task.value
        }
    }

    /// 测试缝：清零成功构建计数（防抖断言用）。
    func resetPreviewBuildCountForTesting() {
        previewBuildCountForTesting = 0
    }

    deinit {
        playbackTicker?.invalidate()
    }

    /// 播放头驱动：主队列 periodic 观察器（0.25s 步进）。播放头**单一写者**：播放期间
    /// ticker 写，本观察器不写；它只保留 `isPlaying` / 跟随 / 配音自动停职责。暂停态
    ///（无 ticker）才用实际播放器位置反推播放头；合成窗内不反推（定格段源时间→成品
    /// 多对一，反推会把窗中播放头吸回窗首）。
    private func mountTimeObserver() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                // 多源（Phase B-1）：源片播放器不参与合成预览；播放状态/播放头由合成
                // 播放器的 ticker + 专属观察器负责。单源且无会话路径逐位不变。
                guard !self.usesCompositionPlayback else { return }
                let status = self.player.timeControlStatus
                // 合成窗退出后的**恢复落定窗**（synthExitResumePlayhead 未释放）不回写
                // isPlaying（快赢批 round 2 实测）：恢复 seek 落定 → 传输重启之间播放器
                // 有几十毫秒 `.paused` 瞬态，0.25s 观察器恰好落在窗里会把模型自己主动的
                // 恢复写成「已停止」（ticker 随 playbackTick 的 guard 停表、播放头停在
                // 窗尾，0.25s 后才被下一次观察器扶正）——豁免语义与 playbackTick 原生
                // 暂停去抖的恢复豁免同一闸；闸释放（传输重启后的下一拍）后照常回写。
                // round 5 上界 + 控制者裁定：豁免**只看墙上界**（< 0.5s，自闸设置起算），
                // 不带 pending 子句——恢复 seek 在飞的瞬态窗内豁免、不回写 isPlaying，
                // 消除「瞬态被写成已停止 → ticker guard 停表」的 0.25s 恢复抖动；
                // 超界（病态悬挂）照常回写，用户在闸持有期的真暂停不被无限期忽略
                //（无上界则闸持有期释放检查不可达、暂停被无限期忽略）。
                let exemptResumePause = Self.exemptsSynthExitResumePause(
                    sinceWall: self.synthExitResumeSinceWall,
                    nowWall: ProcessInfo.processInfo.systemUptime)
                if self.synthWindow == nil, !exemptResumePause {
                    self.isPlaying = status == .playing
                    // 原生控件（AVPlayerView 悬浮播放键）起播：补挂 ticker。
                    if self.isPlaying, self.playbackTicker == nil {
                        self.startPlaybackTicker()
                    } else if !self.isPlaying {
                        self.resetPreviewRateState() // 原生暂停：速率缓存归 1×
                        // 观察器路径的原生暂停也停录制配乐（round 4）：观察器先于 ticker
                        // 两拍去抖看到 .paused 并置 isPlaying = false 时，ticker 的 guard
                        // 分支只停表——配乐在此补齐（缓冲 .waiting… 不算暂停，不停）。
                        if status == .paused { self.pauseVoiceoverMusic() }
                    }
                } else if self.synthWindow != nil {
                    self.isPlaying = true // 合成窗内播放器故意暂停，播放仍在进行
                }
                if self.playbackTicker == nil, self.pendingSeekSource == nil,
                   SynthPlaybackClock.window(containing: self.playhead,
                                             document: self.clipsDocument) == nil {
                    let actual = self.player.currentTime().seconds
                    // 观察器回调时间（源时间）与当前实际位置分开传：回调可能略滞后，
                    // 偏差 > 0.15s 时由 PlayheadTick 给出纠偏 seek（暂停态也要落实）。
                    let reported = time.seconds
                    let sourceTime = reported.isFinite ? reported : actual
                    if sourceTime.isFinite {
                        let tick = PlayheadTick.update(
                            sourceTime: sourceTime, actualPlayerTime: actual,
                            document: self.clipsDocument)
                        if let seekSource = tick.seekToSource {
                            self.seekPlayer(toSource: seekSource)
                        }
                        self.playhead = tick.playhead
                    }
                }
                self.followPlayheadIfNeeded()
                // 配音录制到片尾自动停（Task 11）——ticker 活跃时由 ticker 检查。
                if self.isRecordingVoiceover,
                   Self.shouldAutoStopVoiceover(playhead: self.playhead, outputDuration: self.outputDuration) {
                    self.stopVoiceoverRecording()
                }
            }
        }
    }
}

// MARK: - 时间线窗视图（P9/T18）

/// 时间线窗（brief Produces）：AVPlayer 预览 + 播放/时间行 + 时间线条（分段块、拖入出点、
/// 播放头、点击跳播）+ 分段列表（增/选/调档位/删）+ 九宫格中心 + 导出参数（fps/分辨率/
/// 编码）+ 预估大小 + 渲染进度。
///
/// 交互通道（2026-11-13 同列表窗修复）：本窗为手建 `NSWindow + NSHostingView`，
/// SwiftUI 手势/菜单层整层不响应（见 RecordingListView 头注）——分段列表与时间线条的
/// 选中/右键菜单/拖端点全走 AppKit 原生通道：列表 = 原生 `NSTableView`
///（`ZoomSegmentTable`），时间线条 = 自绘 `NSView`（`ZoomTimelineStrip`）。控件
///（Button/Picker/下拉）激活通道本就存活，维持 SwiftUI。
///
/// 预览实现裁定（2026-11-13 修订）：改用原生 `AVPlayerView`（NSViewRepresentable）。
/// 原 `AVKit.VideoPlayer` 在本环境打不开编辑器——`_AVKit_SwiftUI` 被链接而 AVKit.framework
/// 本体未进加载列表，`VideoPlayerView` 初始化时父类 `AVPlayerView` 元数据缺失，进程
/// SIGABRT（`failed to demangle superclass ... 'So12AVPlayerViewC'`，崩溃报告实证）；
/// 且 VideoPlayer 的传输控件本是 SwiftUI 层（本窗口族内不可交互）。AVPlayerView 为
/// AppKit 控件：强制 AVKit 链接消除崩溃，传输控件（悬浮样式）原生可用。裁切（裁剪/
/// 拼接/多轨）不做（spec §5 P9 非目标）。

/// 叠层 hex 颜色纯函数（C-2 文本页签面板）：`EditOverlay` 的 #RRGGBB 字段 ↔ 面板
/// ColorPicker 显示色双向转换的唯一使用面。internal 供钉测；文件级（无状态）。
enum OverlayHexColor {
    /// `#RRGGBB` → sRGB 色：`#` 可省、大小写不敏感；非法（非 hex 字符 / 位数 ≠ 6 /
    /// 空串 / 过长）→ nil（面板侧以白色兜底显示）。
    nonisolated static func color(fromHex hex: String) -> NSColor? {
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : hex[hex.startIndex...]
        guard digits.count == 6, digits.allSatisfy({ $0.isHexDigit }),
              let value = UInt64(digits, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                       green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// NSColor → `#RRGGBB` 大写：转 sRGB 取 RGB 分量（alpha 剔除——ColorPicker 永远
    /// 给不透明色）；不可转换的异色空间兜白（与 color(fromHex:) 非法兜底同色）。
    nonisolated static func hex(from color: NSColor) -> String {
        guard let srgb = color.usingColorSpace(.sRGB) else { return "#FFFFFF" }
        return String(format: "#%02X%02X%02X",
                      Int(round(srgb.redComponent * 255)),
                      Int(round(srgb.greenComponent * 255)),
                      Int(round(srgb.blueComponent * 255)))
    }
}

struct ZoomEditorView: View {
    @ObservedObject var model: ZoomEditorModel
    @ObservedObject var viewModel: RecordingListViewModel

    /// 右侧检查器页签（Task 13b：按 02.png 自绘页签条——AI 编辑 / 画面 / 音频 / 变速 /
    /// 动画 / 调整 / AI 效果；AI 编辑与 AI 效果为置灰占位）。`allCases` 顺序 = 条上顺序，
    /// 与五个面板的内容映射无关（`inspectorContent` 按 case 分派）。
    enum InspectorTab: String, CaseIterable, Identifiable {
        case video, audio, speed, animation, adjust
        var id: String { rawValue }
        var title: String {
            switch self {
            case .video: return NSLocalizedString("画面", comment: "Inspector tab")
            case .audio: return NSLocalizedString("音频", comment: "Inspector tab")
            case .speed: return NSLocalizedString("变速", comment: "Inspector tab")
            case .animation: return NSLocalizedString("动画", comment: "Inspector tab")
            case .adjust: return NSLocalizedString("调整", comment: "Inspector tab")
            }
        }
    }

    @State private var inspectorTab: InspectorTab

    /// 初始页签注入（Task 13b：快照夹具要拍指定页签；`inspectorTab` 是 `@State private`，
    /// 外部不可写）。默认 `nil` → 画面，生产行为逐位不变——本段唯一允许的「为了测试」生产改动。
    init(model: ZoomEditorModel, viewModel: RecordingListViewModel,
         initialInspectorTab: InspectorTab? = nil) {
        _model = ObservedObject(wrappedValue: model)
        _viewModel = ObservedObject(wrappedValue: viewModel)
        _inspectorTab = State(initialValue: initialInspectorTab ?? .video)
    }

    private var panelBackground: Color { Color(nsColor: .controlBackgroundColor) }
    private var dividerColor: Color { Color(nsColor: .separatorColor) }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().overlay(dividerColor)
            // 02.png 比例：左 30% / 中 41% / 右 29%；时间线区约 36% 窗高
            GeometryReader { geo in
                HStack(spacing: 0) {
                    sideBar.frame(width: geo.size.width * 0.30)
                    Divider().overlay(dividerColor)
                    centerPane
                    Divider().overlay(dividerColor)
                    inspector.frame(width: geo.size.width * 0.29)
                }
            }
            Divider().overlay(dividerColor)
            timelinePane.frame(height: 330)
        }
        .frame(minWidth: 1200, minHeight: 760)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await model.loadMediaInfo(); model.loadFilmstrip() }
        .task { model.loadWaveform() }
    }

    // MARK: 顶部栏（剪映 02.png：编辑工具在底部时间线栏，顶栏只放分享/导出）

    private var topBar: some View {
        HStack(spacing: 12) {
            Text(model.item.name)
                .font(.callout.weight(.medium))
                .lineLimit(1)
            Spacer()
            Button {
                // 分享：剪映为发布到平台/生成链接；本应用离线，占位提示
            } label: {
                Label("分享", systemImage: "square.and.arrow.up.on.square")
            }
            .disabled(true)
            .help("分享：暂未实现（离线应用，可先用导出）")
            Button { model.export() } label: {
                Label("导出", systemImage: "square.and.arrow.up")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(OmiStyle.accent))
                    .foregroundStyle(.white)
            }
            .disabled(viewModel.zoomRenderProgress != nil)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(panelBackground)
    }

    // MARK: 左侧素材栏（02.png：顶部 12 个功能页签 + 素材浏览）

    private enum SideTab: String, CaseIterable, Identifiable {
        case media, audio, text, sticker, effect, transition,
             subtitle, smartPack, filter, adjust, template, digitalHuman
        var id: String { rawValue }
        var title: String {
            switch self {
            case .media: return NSLocalizedString("素材", comment: "Side tab")
            case .audio: return NSLocalizedString("音频", comment: "Side tab")
            case .text: return NSLocalizedString("文本", comment: "Side tab")
            case .sticker: return NSLocalizedString("贴纸", comment: "Side tab")
            case .effect: return NSLocalizedString("特效", comment: "Side tab")
            case .transition: return NSLocalizedString("转场", comment: "Side tab")
            case .subtitle: return NSLocalizedString("字幕", comment: "Side tab")
            case .smartPack: return NSLocalizedString("智能包装", comment: "Side tab")
            case .filter: return NSLocalizedString("滤镜", comment: "Side tab")
            case .adjust: return NSLocalizedString("调节", comment: "Side tab")
            case .template: return NSLocalizedString("模板", comment: "Side tab")
            case .digitalHuman: return NSLocalizedString("数字人", comment: "Side tab")
            }
        }
        var symbol: String {
            switch self {
            case .media: return "square.grid.2x2"
            case .audio: return "music.note"
            case .text: return "textformat.characters"
            case .sticker: return "face.smiling"
            case .effect: return "sparkles"
            case .transition: return "square.on.square"
            case .subtitle: return "captions.bubble"
            case .smartPack: return "rectangle.3.group"
            case .filter: return "camera.filters"
            case .adjust: return "slider.horizontal.3"
            case .template: return "rectangle.on.rectangle"
            case .digitalHuman: return "person.crop.circle"
            }
        }
        var isImplemented: Bool { self == .media || self == .audio || self == .transition
                                  || self == .text }
    }

    @State private var sideTab: SideTab = .media

    private var sideBar: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(SideTab.allCases) { tab in
                        Button {
                            sideTab = tab
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: tab.symbol).font(.caption)
                                Text(tab.title).font(.system(size: 9))
                            }
                            .frame(width: 40)
                            .foregroundStyle(tab == sideTab ? OmiStyle.accent
                                             : (tab.isImplemented ? Color.secondary : Color.secondary.opacity(0.35)))
                        }
                        .buttonStyle(.plain)
                        .disabled(!tab.isImplemented)
                        .help(tab.isImplemented ? tab.title : "\(tab.title)：暂未实现")
                    }
                }
                .padding(.horizontal, 8)
            }
            .padding(.vertical, 6)
            Divider().overlay(dividerColor)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if sideTab == .audio {
                        audioMaterialContent
                    } else if sideTab == .transition {
                        transitionMaterialContent
                    } else if sideTab == .text {
                        textMaterialContent
                    } else {
                        materialContent
                    }
                }
                .padding(10)
            }
        }
        .background(panelBackground)
    }

    /// 素材页（Phase B-2：媒体池——导入按钮 + 主源固定首卡 + 池卡片列表）。
    private var materialContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                model.importVideoSources()
            } label: {
                Label("导入视频…", systemImage: "plus.circle")
                    .font(.caption)
            }
            .help("导入本地视频到媒体池（可多选）")
            HStack {
                Text("媒体池").font(.caption.weight(.semibold))
                Spacer()
                Text("\(model.mediaSources.count) 条").font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if model.mediaSources.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("媒体池为空").font(.caption2).foregroundStyle(.secondary)
                    Text("导入视频后插入时间线末尾。")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(Color.secondary.opacity(0.08)))
            } else {
                ForEach(model.mediaSources, id: \.id) { source in
                    mediaSourceCard(source)
                }
            }
            if let failure = model.sourceImportFailure {
                Text(failure)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// 池来源卡片：缩略图/名称/时长/分辨率 + 插入末尾 + 删除。
    /// 已被任意片段引用 → 插入按钮置灰（同源同区间追加会被 validate 丢弃）；
    /// 被引用 → 删除走确认弹窗（涟漪移除相关片段，2026-12-19 平权语义）。
    /// 异步插入中 → 该卡按钮置灰 + 小进度圈（Important 2）；书签解析失败 →
    /// 「素材不可用」+ 保留删除入口（Minor）。
    private func mediaSourceCard(_ source: EditMediaSource) -> some View {
        let info = model.mediaSourceInfos[source.id]
        let referenced = model.isSourceInserted(id: source.id)
        let inserting = model.insertingSourceIDs.contains(source.id)
        let unavailable = model.unavailableSourceIDs.contains(source.id)
        return HStack(alignment: .top, spacing: 8) {
            if let info {
                mediaCardThumbnail(image: info.thumbnail)
            } else if unavailable {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.black.opacity(0.35))
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title3)
                        .foregroundStyle(.orange)
                }
                .frame(width: 96, height: 54)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.black.opacity(0.35))
                    ProgressView().controlSize(.small)
                }
                .frame(width: 96, height: 54)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name).font(.caption).lineLimit(1)
                if unavailable {
                    Text("素材不可用（书签解析失败）")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else {
                    Text("\(ZoomEditorModel.mediaTimeText(info?.duration)) · "
                        + ZoomEditorModel.mediaResolutionText(info?.size))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Button {
                        model.insertSourceToTimeline(id: source.id)
                    } label: {
                        HStack(spacing: 4) {
                            if inserting { ProgressView().controlSize(.mini) }
                            Label("插入末尾", systemImage: "plus.rectangle.on.rectangle")
                        }
                        .font(.caption2)
                    }
                    .disabled(referenced || inserting || unavailable)
                    .help(unavailable ? "素材不可用，请删除后重新导入"
                        : inserting ? "正在读取素材信息…"
                        : referenced
                            ? "该素材已整段插入；重复插入需先裁剪（后续批次支持）"
                            : "插入到时间线末尾")
                    Spacer(minLength: 0)
                    Button {
                        let referencedCount = model.clipsDocument
                            .clipsReferencing(sourceID: source.id)
                        if referencedCount > 0 {
                            let alert = NSAlert()
                            alert.messageText = NSLocalizedString("移除来源", comment: "媒体池删除确认")
                            alert.informativeText = String(
                                format: NSLocalizedString("将同时移除 %d 个相关片段", comment: "媒体池删除确认"),
                                referencedCount)
                            alert.addButton(withTitle: NSLocalizedString("移除", comment: "确认按钮"))
                            alert.addButton(withTitle: NSLocalizedString("取消", comment: "取消按钮"))
                            alert.alertStyle = .warning
                            guard alert.runModal() == .alertFirstButtonReturn else { return }
                        }
                        model.removeMediaSource(id: source.id)
                    } label: {
                        Image(systemName: "trash").font(.caption2)
                    }
                    .help(referenced ? "移除来源及其相关片段" : "从媒体池删除")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(Color.secondary.opacity(0.08)))
        // 拖入时间线（2026-12-20 媒体池拖放 Task 3）：NSItemProvider 字符串 = 来源 id，
        // 时间线画布 .string 目的地消费（拖动中显示插入指示线，松手按落点插入）。
        .onDrag { NSItemProvider(object: source.id as NSString) }
    }

    /// 卡片缩略图（16:9 容器、aspect-fill；无缩略图 → 胶片占位）。
    private func mediaCardThumbnail(image: NSImage?) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.black.opacity(0.35))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                Image(systemName: "film")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 96, height: 54)
        .clipped()
    }

    /// 音频页（配乐导入/信息）。
    private var audioMaterialContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let music = model.backgroundMusic {
                VStack(alignment: .leading, spacing: 4) {
                    Label(music.name, systemImage: "music.note")
                        .font(.caption).lineLimit(1)
                    Text("配乐 · \(Int((music.volume * 100).rounded()))%")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                Button {
                    model.importMusic()
                } label: {
                    Label("导入音频…", systemImage: "plus.circle")
                        .font(.caption)
                }
            }
        }
    }

    /// 转场页（E 批 Task 2）：作用于播放头所在接缝（与 ⇧⌘T `cycleTransitionNearPlayhead`
    /// 同寻址语义）——单片段文档无接缝 → 按钮置灰 + help「需要两个相邻片段」；
    /// 种类三选（无/黑场/溶解）走 `setTransitionKind`；时长行 Stepper 0.2…2.0
    /// 走 `setTransitionDuration`（无转场时显示默认 0.5）。
    private var transitionMaterialContent: some View {
        let seam = model.nearestSeam(toOutputTime: model.playhead)
        let currentKind = seam.flatMap { model.transitions[$0]?.kind }
        let duration = (seam.flatMap { model.transitions[$0]?.duration }) ?? 0.5
        return VStack(alignment: .leading, spacing: 10) {
            Text("作用于播放头所在接缝")
                .font(.caption2).foregroundStyle(.tertiary)
            HStack(spacing: 6) {
                transitionKindButton(
                    NSLocalizedString("无", comment: "No transition"), kind: nil,
                    seam: seam, isSelected: currentKind == nil)
                transitionKindButton(
                    NSLocalizedString("黑场", comment: "Transition kind"), kind: .black,
                    seam: seam, isSelected: currentKind == .black)
                transitionKindButton(
                    NSLocalizedString("溶解", comment: "Transition kind"), kind: .crossfade,
                    seam: seam, isSelected: currentKind == .crossfade)
            }
            Stepper(value: Binding(
                get: { (seam.flatMap { model.transitions[$0]?.duration }) ?? 0.5 },
                set: { if let seam { model.setTransitionDuration(at: seam, duration: $0) } }
            ), in: EditTransition.durationRange, step: 0.1) {
                Text(String(
                    format: NSLocalizedString("时长 %.1f 秒", comment: "Transition panel duration"),
                    duration))
                    .font(.caption)
            }
            .disabled(seam == nil)
        }
    }

    /// 转场种类按钮：无接缝 → 置灰 + help「需要两个相邻片段」；选中态 accent 底。
    private func transitionKindButton(_ title: String, kind: EditTransition.Kind?,
                                      seam: Int?, isSelected: Bool) -> some View {
        Button {
            model.setTransitionKind(at: seam!, kind)
        } label: {
            Text(title)
                .font(.caption)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? OmiStyle.accent.opacity(0.18) : Color.secondary.opacity(0.08)))
                .foregroundStyle(isSelected ? OmiStyle.accent : Color.primary)
        }
        .buttonStyle(.plain)
        .disabled(seam == nil)
        .help(seam == nil
              ? NSLocalizedString("需要两个相邻片段", comment: "Transition panel no seam")
              : title)
    }

    /// 左栏文本页签（C-2 Task 4）：提示行 + 「添加文本」+ 三枚预设 chip + 选中编辑节。
    /// 镜像 `transitionMaterialContent` 纪律：每控件显式 `Binding(get:set:)`、set 全走
    /// `model.updateOverlay(id:)` 统一闸（validate + 撤销 + 落盘一条龙）；接线不另设
    /// 测试缝——模型层已钉面（E 批转场面板同款）。
    private var textMaterialContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("作用于选中的文本叠层")
                .font(.caption2).foregroundStyle(.tertiary)
            Button {
                model.addTextOverlay()
            } label: {
                Label("添加文本", systemImage: "plus.circle")
                    .font(.caption)
            }
            .disabled(model.clipsDocument.outputDuration < EditOverlay.minimumDuration)
            .help(model.clipsDocument.outputDuration < EditOverlay.minimumDuration
                  ? NSLocalizedString("需要先导入素材（成片时长不足）",
                                      comment: "Text panel add disabled")
                  : NSLocalizedString("添加文本", comment: "Text panel add"))
            HStack(spacing: 6) {
                textPresetButton("默认文本", fillHex: "#FFFFFF", strokeHex: "", strokeWidth: 0)
                textPresetButton("白字黑边", fillHex: "#FFFFFF", strokeHex: "#000000",
                                 strokeWidth: 0.012)
                textPresetButton("黄字黑边", fillHex: "#FFD60A", strokeHex: "#000000",
                                 strokeWidth: 0.012)
            }
            if let overlay = model.selectedTextOverlay {
                textOverlayEditor(overlay)
            } else {
                // 无文本选中（含选中 box——selectedTextOverlay 按 kind 过滤为 nil）同此提示。
                Text("选中时间线上的文本叠层后编辑")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    /// 预设 chip：样式镜像转场种类按钮（选中态 accent 底——选中叠层三样式字段与预设
    /// 全等时高亮）；点击创建新文本叠层（默认窗落播放头，组元素走 addOverlay 统一闸）。
    private func textPresetButton(_ title: String, fillHex: String, strokeHex: String,
                                  strokeWidth: Double) -> some View {
        let isSelected = model.selectedTextOverlay.map { overlay in
            overlay.fillHex == fillHex && overlay.strokeHex == strokeHex
                && overlay.strokeWidth == strokeWidth
        } ?? false
        return Button {
            model.addTextOverlay(fillHex: fillHex, strokeHex: strokeHex, strokeWidth: strokeWidth)
        } label: {
            Text(title)
                .font(.caption)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? OmiStyle.accent.opacity(0.18) : Color.secondary.opacity(0.08)))
                .foregroundStyle(isSelected ? OmiStyle.accent : Color.primary)
        }
        .buttonStyle(.plain)
        .help(title)
    }

    /// 选中文本叠层编辑节（字段接线全走 `overlayFieldBinding` 系——缺选中回 fallback
    /// 显示、写回过 `updateOverlay` 统一闸）。
    private func textOverlayEditor(_ overlay: EditOverlay) -> some View {
        let id = overlay.id
        return VStack(alignment: .leading, spacing: 8) {
            Text("内容").font(.caption).foregroundStyle(OmiStyle.subtleText)
            TextEditor(text: Binding(
                get: { model.selectedTextOverlay.flatMap { $0.id == id ? $0.text : nil } ?? "" },
                // 外层 set 形参显式命名——$1 在内层闭包里指内层第二参（不存在），穿不进来。
                set: { newValue in model.updateOverlay(id: id) { $0.text = newValue } }))
                .font(.caption)
                .frame(height: 44)
            HStack(spacing: 6) {
                Text("字体").font(.caption).foregroundStyle(OmiStyle.subtleText)
                Picker("", selection: Binding(
                    get: { model.selectedTextOverlay.flatMap { $0.id == id ? $0.fontName : nil }
                        ?? "system" },
                    set: { newValue in model.updateOverlay(id: id) { $0.fontName = newValue } })) {
                    Text("默认").tag("system")
                    Text("苹方").tag("PingFangSC-Regular")
                    Text("宋体").tag("Songti SC")
                    Text("楷体").tag("Kaiti SC")
                }
                .labelsHidden()
            }
            textOverlaySliderRow("字号",
                                 binding: overlayFieldBinding(id, \.fontSize,
                                                              fallback: EditOverlay.defaultFontSize),
                                 range: 0.02...0.25) {
                // 显示 %（×100）；括号防 ?? 与 * 优先级串位。
                String(format: "%.0f%%",
                       (model.selectedTextOverlay?.fontSize ?? EditOverlay.defaultFontSize) * 100)
            }
            textOverlaySliderRow("不透明度",
                                 binding: overlayFieldBinding(id, \.opacity, fallback: 0.5),
                                 range: 0...1)
            HStack(spacing: 6) {
                textOverlayColorRow("填充色", id: id, keyPath: \.fillHex)
                textOverlayColorRow("描边", id: id, keyPath: \.strokeHex)
            }
            textOverlaySliderRow("描边宽",
                                 binding: overlayFieldBinding(id, \.strokeWidth, fallback: 0),
                                 range: 0...0.05)
            HStack(spacing: 6) {
                Text("入场").font(.caption).foregroundStyle(OmiStyle.subtleText)
                Picker("", selection: Binding(
                    get: { model.selectedTextOverlay.flatMap { $0.id == id ? $0.entrance : nil }
                        ?? .none },
                    set: { newValue in model.updateOverlay(id: id) { $0.entrance = newValue } })) {
                    Text("无").tag(EditOverlay.Entrance.none)
                    Text("淡入").tag(EditOverlay.Entrance.fade)
                }
                .labelsHidden()
            }
            Text("位置大小").font(.caption).foregroundStyle(OmiStyle.subtleText)
            textOverlaySliderRow("X 位置",
                                 binding: overlayRectBinding(id, \.rect.origin.x, fallback: 0.3),
                                 range: 0...1)
            textOverlaySliderRow("Y 位置",
                                 binding: overlayRectBinding(id, \.rect.origin.y, fallback: 0.42),
                                 range: 0...1)
            textOverlaySliderRow("宽度",
                                 binding: overlayRectBinding(id, \.rect.size.width, fallback: 0.4),
                                 range: 0...1)
            textOverlaySliderRow("高度",
                                 binding: overlayRectBinding(id, \.rect.size.height, fallback: 0.16),
                                 range: 0...1)
            Button(role: .destructive) {
                model.removeOverlay(id: id)
            } label: {
                Text("删除").font(.caption)
            }
            .help(NSLocalizedString("删除", comment: "Overlay delete"))
        }
    }

    /// 行式滑杆（label + Slider；字号行附 % 读数——归一化字号×100 直观化）。
    private func textOverlaySliderRow(_ title: String, binding: Binding<Double>,
                                      range: ClosedRange<Double>,
                                      readout: (() -> String)? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.caption).foregroundStyle(OmiStyle.subtleText)
            Slider(value: binding, in: range)
            if let readout {
                Text(readout()).font(.caption2).monospacedDigit()
                    .foregroundStyle(OmiStyle.subtleText)
            }
        }
    }

    /// 行式取色器（label + ColorPicker）：get 实读选中元素 hex（id 防串；空串/非法
    /// ——描边无色——显示兜白，点开即改）；set 经 `OverlayHexColor.hex(from:)` 回存
    /// 大写 sRGB（alpha 剔除——supportsOpacity false 双保险）。
    private func textOverlayColorRow(_ title: String, id: String,
                                     keyPath: WritableKeyPath<EditOverlay, String>) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.caption).foregroundStyle(OmiStyle.subtleText)
            ColorPicker("", selection: Binding(
                get: { Color(nsColor: OverlayHexColor.color(
                    fromHex: model.selectedTextOverlay.flatMap {
                        $0.id == id ? $0[keyPath: keyPath] : nil
                    } ?? "") ?? .white) },
                set: { newColor in
                    model.updateOverlay(id: id) {
                        $0[keyPath: keyPath] = OverlayHexColor.hex(from: NSColor(newColor))
                    }
                }), supportsOpacity: false)
                .labelsHidden()
        }
    }

    /// 叠层 Double 字段绑定：get 实读选中元素（id 防串——选中已切走时回 fallback）、
    /// set 经 `updateOverlay` 统一闸（validate 钳制兜底）。
    private func overlayFieldBinding(_ id: String, _ keyPath: WritableKeyPath<EditOverlay, Double>,
                                     fallback: Double) -> Binding<Double> {
        Binding(
            get: { model.selectedTextOverlay.flatMap { $0.id == id ? $0[keyPath: keyPath] : nil } ?? fallback },
            set: { newValue in model.updateOverlay(id: id) { $0[keyPath: keyPath] = newValue } })
    }

    /// rect 分量绑定（CGRect 坐标域是 CGFloat 独立类型，Slider 走 Double——边界转换；
    /// get/set 纪律同 `overlayFieldBinding`）。
    private func overlayRectBinding(_ id: String, _ keyPath: WritableKeyPath<EditOverlay, CGFloat>,
                                    fallback: CGFloat) -> Binding<Double> {
        Binding(
            get: { Double(model.selectedTextOverlay.flatMap {
                $0.id == id ? $0[keyPath: keyPath] : nil
            } ?? fallback) },
            set: { newValue in
                model.updateOverlay(id: id) { $0[keyPath: keyPath] = CGFloat(newValue) }
            })
    }

    /// 多源预览准备状态覆盖层（单源且无会话恒空）：准备中「正在准备预览…」；失败显示
    /// 原因 + 「重试」（评审 round 1 Important 1——未就绪不得静默无反应）。
    @ViewBuilder
    private var previewPreparationOverlay: some View {
        if model.usesCompositionPlayback {
            switch model.previewPreparation {
            case .ready:
                EmptyView()
            case .preparing:
                Text("正在准备预览…")
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
            case let .failed(reason):
                VStack(spacing: 6) {
                    Text("预览不可用：\(reason)")
                        .font(.caption)
                        .multilineTextAlignment(.center)
                    Button("重试") { model.retryPreviewBuild() }
                        .controlSize(.small)
                }
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var representativeThumbnail: NSImage? {
        guard let strip = model.filmstrips[nil],
              let first = strip.images.min(by: { $0.key < $1.key })?.value else { return nil }
        return NSImage(cgImage: first, size: NSSize(width: first.width, height: first.height))
    }

    // MARK: 中间播放器（变换实时预览）

    private var centerPane: some View {
        VStack(spacing: 6) {
            HStack {
                Text("播放器-时间线01").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "line.3.horizontal").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 4)
            GeometryReader { geo in
                // Ruling W / 预览联动（Task 13b）：读播放头处的**生效**变换（关键帧插值），
                // 不再直读静态 transform——播放头 0.25s tick + 编辑实时刷新共同驱动预览。
                let t = model.effectiveTransform(atOutputTime: model.playhead)
                PlayerPreview(model: model)
                    // 复合顺序与导出对齐（评审 round 2；以导出实现为准）：
                    // `OfflineZoomRenderer.applyingFrameTransform` 依次 `affine.rotated(by:)`、
                    // `affine.scaledBy(x:y:)`；CoreGraphics 的 rotated / scaledBy 是**前乘**，
                    // 其点映射实际是「先沿画布轴缩放、再旋转」（实测 θ=10°、1.5/0.6 →
                    // a=1.477, b=0.260, c=-0.104, d=0.591）。SwiftUI 修饰符由内向外复合，
                    // 故此处先 scaleEffect、后 rotationEffect 才得到同一矩阵；反序得到
                    // (1.477, 0.104, -0.260, 0.591)，非等比 + 旋转时与成片不同形。
                    // 非等比缩放（评审 round 1）：与导出同口径 `scaleY ?? scale`；
                    // flipH 并进 x 缩放的符号（评审 I1：此前预览漏掉镜像，按钮零效果）。
                    .scaleEffect(x: t.scale * (t.flipH ? -1 : 1), y: t.scaleY ?? t.scale)
                    .rotationEffect(.degrees(t.rotationDegrees))
                    .offset(
                        x: t.offsetX * geo.size.width,
                        y: -t.offsetY * geo.size.height)
                    .clipShape(RoundedRectangle(
                        cornerRadius: CGFloat(t.cornerRadius) * min(geo.size.width, geo.size.height)))
                    .brightness(model.adjust.brightness)
                    .contrast(model.adjust.contrast)
                    .saturation(model.adjust.saturation)
            }
            .frame(maxHeight: .infinity)
            // 多源（Phase B-1）：准备/失败覆盖层（评审 round 1：未就绪状态显式可见）。
            .overlay { previewPreparationOverlay }
            transportRow
        }
        .padding(10)
    }

    private var transportRow: some View {
        HStack(spacing: 12) {
            Text("\(model.playheadTimecode) / \(model.durationTimecode)")
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
            Button { model.stepFrames(-1) } label: { Image(systemName: "backward.frame") }
                .help("上一帧（←）")
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
            }.help("播放/暂停（空格）")
            Button { model.stepFrames(1) } label: { Image(systemName: "forward.frame") }
                .help("下一帧（→）")
            Spacer()
            Button("画面") { inspectorTab = .video }
            Button("缩放") { inspectorTab = .video }
            // 播放器画质下拉（E 批 Task 4）：原画/流畅，作用预览播放两条路径。
            Picker("画质", selection: Binding(
                get: { model.playbackQuality },
                set: { model.playbackQuality = $0 })) {
                ForEach(PlaybackQuality.allCases, id: \.self) { quality in
                    Text(quality.displayName).tag(quality)
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
            .help("画质：流畅降低预览解码分辨率以减负；原画不设限")
            Text("比例 \(aspectText)").foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .font(.callout)
    }

    private var aspectText: String {
        let size = model.videoSize
        guard size.width > 0, size.height > 0 else { return "—" }
        let ratio = size.width / size.height
        if abs(ratio - 16.0 / 9.0) < 0.01 { return "16:9" }
        if abs(ratio - 4.0 / 3.0) < 0.01 { return "4:3" }
        if abs(ratio - 9.0 / 16.0) < 0.01 { return "9:16" }
        if abs(ratio - 1) < 0.01 { return "1:1" }
        return String(format: "%.2f:1", ratio)
    }

    // MARK: 右侧检查器

    private var inspector: some View {
        VStack(spacing: 0) {
            inspectorTabBar
            Divider().overlay(dividerColor)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    inspectorContent
                }
                .padding(10)
            }
        }
        .background(panelBackground)
    }

    /// 02.png 顶页签条（Task 13b）：`HStack` + `Button(.plain)` 自绘，替换 segmented `Picker`。
    /// 两端 `AI 编辑` / `AI 效果` 为置灰占位（`.help` 注明暂未实现）；选中态绿底胶囊。
    /// 只用 Button（手建窗口族手势层不响应；Button 激活通道有先例）。
    private var inspectorTabBar: some View {
        HStack(spacing: 3) {
            disabledInspectorTab("AI 编辑")
            ForEach(InspectorTab.allCases) { tab in
                Button {
                    inspectorTab = tab
                } label: {
                    Text(tab.title)
                        .font(.system(size: 11, weight: tab == inspectorTab ? .semibold : .regular))
                        .foregroundStyle(tab == inspectorTab ? OmiStyle.accent : OmiStyle.subtleText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(tab == inspectorTab
                                           ? OmiStyle.accent.opacity(0.16) : Color.clear))
                }
                .buttonStyle(.plain)
                .help(tab.title)
            }
            disabledInspectorTab("AI 效果")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func disabledInspectorTab(_ title: String) -> some View {
        Button {
            // 占位：AI 编辑 / AI 效果暂未实现
        } label: {
            Text(LocalizedStringKey(title))
                .font(.system(size: 11))
                .foregroundStyle(OmiStyle.subtleText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 5)
                .padding(.vertical, 4)
                .opacity(0.35)
        }
        .buttonStyle(.plain)
        .disabled(true)
        .help("\(title)：暂未实现")
    }

    @ViewBuilder
    private var inspectorContent: some View {
        switch inspectorTab {
        case .video:
            transformPanel
        case .adjust:
            adjustPanel
        case .speed:
            speedPanel
        case .animation:
            segmentSection
            selectedSegmentSection
        case .audio:
            audioTracksSection
        }
    }

    // MARK: 画面变换面板（剪映 02.png「画面 › 基础」重构：位置大小节 + 行式控件）

    /// 控件显示的回读值（Ruling W）：有该属性关键帧时 = 播放头处插值
    ///（`effectiveTransform(atOutputTime: playhead)`），否则 = 静态值。越界输入会被下游钳制，
    /// 回显原始值会与实际不符。
    private var effectiveTransformReadback: EditTransform {
        model.effectiveTransform(atOutputTime: model.playhead)
    }

    /// 画面面板根：子页签（基础 / 抠像 / 蒙版 / 美颜媒体——后三个置灰占位，保持现状）
    /// + 「位置大小」节。
    private var transformPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            videoSubTabRow
            positionSizeSection
        }
    }

    private var videoSubTabRow: some View {
        HStack(spacing: 6) {
            Text("基础")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(OmiStyle.accent.opacity(0.2)))
            ForEach(["抠像", "蒙版", "美颜媒体"], id: \.self) { title in
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.secondary.opacity(0.1)))
                    .help("\(title)：暂未实现")
            }
            Spacer()
        }
    }

    /// 「位置大小」节：标题行（置灰折叠钮 + 面板级重置）+ 缩放 / 等比 / 位置 / 旋转 /
    /// 圆角 / 对齐 / 混合各行。
    private var positionSizeSection: some View {
        let t = effectiveTransformReadback
        return VStack(alignment: .leading, spacing: 10) {
            sectionHeaderRow
            scaleRows(t)
            proportionToggleRow
            positionRow(t)
            rotationRow(t)
            cornerRadiusRow(t)
            AlignmentButtonRow { model.alignTransform($0) }
            blendRow
            Text("位置单位为画布比例；圆角为短边比例。混合模式在导出的成片中生效。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    /// 节标题行：标题 + 置灰折叠箭头（占位）+ 右侧面板级重置（既有 `resetTransform()`）。
    private var sectionHeaderRow: some View {
        HStack(spacing: 6) {
            Button {
                // 折叠占位：暂未实现
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(OmiStyle.faintText)
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .disabled(true)
            .help("折叠（暂未实现）")
            Text("位置大小")
                .font(.caption.weight(.semibold))
                .foregroundStyle(OmiStyle.subtleText)
            Spacer()
            Button {
                model.resetTransform()
            } label: {
                Image(systemName: "arrow.uturn.backward.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(OmiStyle.faintText)
                    .frame(width: 18, height: 18)
                    .opacity(model.transform.isIdentity ? 0.35 : 1)
            }
            .buttonStyle(.plain)
            .disabled(model.transform.isIdentity)
            .help("重置画面变换（缩放 / 位置 / 旋转 / 圆角）")
        }
    }

    // MARK: 位置大小各行

    /// 缩放：等比 = 一行「缩放」；非等比 = 「缩放 X」「缩放 Y」两行（02.png 等比开关关闭态）。
    /// Y 无值（等比遗留）时以生效 scale 初值显示——`scaleY ?? scale` 与渲染侧同口径。
    @ViewBuilder
    private func scaleRows(_ t: EditTransform) -> some View {
        if model.isProportionalScale {
            transformPropertyRow(.scale, label: "缩放") {
                scaleSlider(value: t.scale * 100, property: .scale)
                CapcutNumberField(value: t.scale * 100, range: 10...400, step: 1, format: "%.0f%%") {
                    model.setTransformValue(.scale, $0 / 100)
                }
            }
        } else {
            transformPropertyRow(.scale, label: "缩放 X") {
                scaleSlider(value: t.scale * 100, property: .scale)
                CapcutNumberField(value: t.scale * 100, range: 10...400, step: 1, format: "%.0f%%") {
                    model.setTransformValue(.scale, $0 / 100)
                }
            }
            transformPropertyRow(.scaleY, label: "缩放 Y") {
                scaleSlider(value: (t.scaleY ?? t.scale) * 100, property: .scaleY)
                CapcutNumberField(value: (t.scaleY ?? t.scale) * 100, range: 10...400, step: 1,
                                  format: "%.0f%%") {
                    model.setTransformValue(.scaleY, $0 / 100)
                }
            }
        }
    }

    /// 横贯缩放滑杆：拖动实时写值，`onEditingChanged` 进出合并期
    ///（一次手势 = 一条撤销 + 一次落盘——Ruling T）。
    private func scaleSlider(value: Double, property: EditKeyframe.Property) -> some View {
        Slider(value: Binding(
            get: { value },
            set: { model.setTransformValue(property, $0 / 100) }
        ), in: 10...400) { editing in
            if editing { model.beginCoalescedEdit() } else { model.endCoalescedEdit() }
        }
    }

    /// 等比缩放开关（Ruling V）：开 → 摘掉 scaleY 关键帧并回 nil；关 → scaleY 取生效 scale。
    private var proportionToggleRow: some View {
        HStack(spacing: 8) {
            Text("等比缩放")
                .font(.caption)
                .foregroundStyle(OmiStyle.subtleText)
            Spacer()
            Toggle("", isOn: Binding(
                get: { model.isProportionalScale },
                set: { model.setProportionalScale($0) }))
            .labelsHidden()
            .toggleStyle(.switch)
            .help("等比缩放：开启后 X / Y 同比例缩放（scaleY 跟随 scale）")
        }
        .frame(minHeight: CapcutNumberField.height)
    }

    /// 位置行：X / Y 两个数值域。该行同时代表两个轴属性——重置 / 打删帧成对执行，
    /// 跳帧取两轴关键帧时间的并集（Ruling W 的严格小于 / 严格大于口径）。
    private func positionRow(_ t: EditTransform) -> some View {
        let times = positionKeyframeTimes
        return PropertyRow(
            label: "位置",
            isDefault: model.isTransformPropertyDefault(.offsetX)
                && model.isTransformPropertyDefault(.offsetY),
            keyframeAtPlayhead: model.hasTransformKeyframe(atPlayhead: .offsetX)
                || model.hasTransformKeyframe(atPlayhead: .offsetY),
            hasPrevious: times.contains { $0 < model.playhead },
            hasNext: times.contains { $0 > model.playhead },
            onReset: { resetPositionProperties() },
            onToggleKeyframe: { togglePositionKeyframes() },
            onPreviousKeyframe: { jumpPositionKeyframe(direction: -1) },
            onNextKeyframe: { jumpPositionKeyframe(direction: 1) }
        ) {
            positionFields(t)
        }
    }

    private func positionFields(_ t: EditTransform) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                Text("X").font(.caption2).foregroundStyle(OmiStyle.subtleText)
                // ±200%（快赢批 Q3：与 validated 的 offset ±2 同量程——scale 4 贴边
                // margin ±1.5 = ±150% 此前进不了面板）
                CapcutNumberField(value: t.offsetX * 100, range: -200...200, step: 1,
                                  format: "%.0f%%") {
                    model.setTransformValue(.offsetX, $0 / 100)
                }
            }
            HStack(spacing: 3) {
                Text("Y").font(.caption2).foregroundStyle(OmiStyle.subtleText)
                CapcutNumberField(value: t.offsetY * 100, range: -200...200, step: 1,
                                  format: "%.0f%%") {
                    model.setTransformValue(.offsetY, $0 / 100)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var positionKeyframeTimes: [TimeInterval] {
        Array(Set(model.transformKeyframeTimes(.offsetX)
                  + model.transformKeyframeTimes(.offsetY))).sorted()
    }

    /// 位置行重置：两轴各自摘帧 + 静态回默认，包在一个合并期里（一条撤销记录）。
    private func resetPositionProperties() {
        model.beginCoalescedEdit()
        model.resetTransformProperty(.offsetX)
        model.resetTransformProperty(.offsetY)
        model.endCoalescedEdit()
    }

    /// 位置行 ◇：播放头处任一轴有帧 → 该轴逐帧摘除；都没有 → 成对落帧
    /// （两次 upsert 在 1e-6 内并入同一帧，X + Y 同一关键帧）。
    private func togglePositionKeyframes() {
        let xAtPlayhead = model.hasTransformKeyframe(atPlayhead: .offsetX)
        let yAtPlayhead = model.hasTransformKeyframe(atPlayhead: .offsetY)
        model.beginCoalescedEdit()
        if xAtPlayhead || yAtPlayhead {
            if xAtPlayhead { model.toggleTransformKeyframe(.offsetX) }
            if yAtPlayhead { model.toggleTransformKeyframe(.offsetY) }
        } else {
            model.toggleTransformKeyframe(.offsetX)
            model.toggleTransformKeyframe(.offsetY)
        }
        model.endCoalescedEdit()
    }

    private func jumpPositionKeyframe(direction: Int) {
        let times = positionKeyframeTimes
        let target: TimeInterval?
        if direction > 0 {
            target = times.first { $0 > model.playhead }
        } else if direction < 0 {
            target = times.last { $0 < model.playhead }
        } else {
            target = nil
        }
        if let target { model.seek(to: target) }
    }

    /// 旋转行：数值域（±0.1 步）+「90°」顺时针按钮（`rotate90Clockwise`，自动落帧路径）。
    private func rotationRow(_ t: EditTransform) -> some View {
        transformPropertyRow(.rotationDegrees, label: "旋转") {
            HStack(spacing: 6) {
                CapcutNumberField(value: t.rotationDegrees, range: -180...180, step: 0.1,
                                  format: "%.1f°") {
                    model.setTransformValue(.rotationDegrees, $0)
                }
                Button {
                    model.rotate90Clockwise()
                } label: {
                    Text("90°")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(OmiStyle.subtleText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("顺时针旋转 90°")
                Spacer(minLength: 0)
            }
        }
    }

    /// 圆角行：数值域（0…50%）+ 样式下拉（圆角矩形 / 胶囊）。
    private func cornerRadiusRow(_ t: EditTransform) -> some View {
        transformPropertyRow(.cornerRadius, label: "圆角") {
            HStack(spacing: 6) {
                CapcutNumberField(value: t.cornerRadius * 100, range: 0...50, step: 1,
                                  format: "%.0f%%") {
                    model.setTransformValue(.cornerRadius, $0 / 100)
                }
                cornerStyleMenu(isCapsule: t.cornerRadius >= 0.499)
                Spacer(minLength: 0)
            }
        }
    }

    /// 圆角样式下拉：胶囊 = 圆角钳到模型上限 0.5；圆角矩形 = 归零（中间比例用数值域自定义）。
    private func cornerStyleMenu(isCapsule: Bool) -> some View {
        Menu {
            Button("圆角矩形") { model.setTransformValue(.cornerRadius, 0) }
            Button("胶囊") { model.setTransformValue(.cornerRadius, 0.5) }
        } label: {
            Image(systemName: isCapsule ? "capsule" : "rectangle")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(OmiStyle.subtleText)
                .frame(width: 26, height: CapcutNumberField.height)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.08)))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(LocalizedStringKey(isCapsule ? "圆角样式：胶囊（当前）" : "圆角样式：圆角矩形（当前）"))
    }

    /// 混合行：`Toggle("混合")` + 六模式 Picker + ↺（Ruling X：不做预览近似——预览是
    /// AppKit `AVPlayerView`，SwiftUI 混合修饰作用不到；混合在导出的成片中生效）。
    private var blendRow: some View {
        HStack(spacing: 8) {
            Toggle("混合", isOn: Binding(
                get: { model.blendMode != .normal },
                set: { on in model.setBlendMode(on ? .screen : .normal) }))
            .toggleStyle(.checkbox)
            .foregroundStyle(OmiStyle.subtleText)

            Spacer(minLength: 0)

            Picker("", selection: Binding(
                get: { model.blendMode },
                set: { model.setBlendMode($0) })) {
                ForEach(EditBlendMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 92)
            .disabled(model.blendMode == .normal)
            .help("混合模式在导出的成片中生效")

            Button {
                model.resetBlendMode()
            } label: {
                Image(systemName: "arrow.uturn.backward.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(OmiStyle.faintText)
                    .frame(width: 18, height: 18)
                    .opacity(model.blendMode == .normal ? 0.35 : 1)
            }
            .buttonStyle(.plain)
            .disabled(model.blendMode == .normal)
            .help("重置混合模式")
        }
        .frame(minHeight: CapcutNumberField.height)
        .help("混合模式在导出的成片中生效")
    }

    /// 行级控件接线（Ruling W）：↺ → `resetTransformProperty`；‹ / ◇ / › →
    /// `jumpTransformKeyframe` / `toggleTransformKeyframe`；◇ 状态用
    /// `hasTransformKeyframe(atPlayhead:)`，‹ / › 可用性按关键帧时间与播放头严格比较。
    private func transformPropertyRow<Content: View>(
        _ property: EditKeyframe.Property,
        label: String,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        let times = model.transformKeyframeTimes(property)
        return PropertyRow(
            label: label,
            isDefault: model.isTransformPropertyDefault(property),
            keyframeAtPlayhead: model.hasTransformKeyframe(atPlayhead: property),
            hasPrevious: times.contains { $0 < model.playhead },
            hasNext: times.contains { $0 > model.playhead },
            onReset: { model.resetTransformProperty(property) },
            onToggleKeyframe: { model.toggleTransformKeyframe(property) },
            onPreviousKeyframe: { model.jumpTransformKeyframe(property, direction: -1) },
            onNextKeyframe: { model.jumpTransformKeyframe(property, direction: 1) },
            content: content)
    }

    private func transformSlider(_ title: String, value: Double,
                                 range: ClosedRange<Double>, suffix: String,
                                 onChange: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(String(format: "%.0f%@", value, suffix))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { value }, set: onChange), in: range)
        }
    }

    // MARK: 调整面板（亮度/对比度/饱和度）

    private var adjustPanel: some View {
        let current = model.adjust
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("调整").font(.subheadline.weight(.semibold))
                Spacer()
                Button("重置") { model.resetAdjust() }
                    .disabled(current.isIdentity)
                    .font(.caption)
            }
            transformSlider("亮度",
                            value: current.brightness * 200, range: -100...100, suffix: "") {
                var next = current; next.brightness = $0 / 200; model.setAdjust(next)
            }
            transformSlider("对比度",
                            value: (current.contrast - 1) * 200, range: -100...100, suffix: "") {
                var next = current; next.contrast = 1 + $0 / 200; model.setAdjust(next)
            }
            transformSlider("饱和度",
                            value: (current.saturation - 1) * 100, range: -100...100, suffix: "") {
                var next = current; next.saturation = 1 + $0 / 100; model.setAdjust(next)
            }
            Text("调整作用于整条成片，导出时应用。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: 变速面板

    @ViewBuilder
    private var speedPanel: some View {
        if let index = model.selectedClipIndex, model.clips.indices.contains(index) {
            let clip = model.clips[index]
            VStack(alignment: .leading, spacing: 8) {
                Text("片段 \(index + 1)").font(.subheadline.weight(.semibold))
                if let frozenDuration = clip.frozenDuration {
                    // 定格段（Task 16）：速度恒为 1×，调速无意义 → 隐藏速度 Picker，
                    // 改为「定格时长」编辑（0.5…10s，0.5s 步进，直接钳进文档写入口）。
                    HStack(spacing: 8) {
                        Text("定格时长").font(.caption)
                        CapcutNumberField(
                            value: frozenDuration, range: 0.5...10, step: 0.5, format: "%.1fs"
                        ) { model.setFrozenDuration(at: index, duration: $0) }
                    }
                    Text("速度 1×（定格段不参与变速）")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    Picker("速度", selection: Binding(
                        get: { clip.speed },
                        set: { model.setClipSpeed(at: index, speed: $0) })) {
                        Text("0.5×").tag(0.5)
                        Text("1×").tag(1.0)
                        Text("1.25×").tag(1.25)
                        Text("1.5×").tag(1.5)
                        Text("2×").tag(2.0)
                        Text("3×").tag(3.0)
                    }
                }
                Text("时长 \(String(format: "%.1f", clip.displayDuration))s")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("⌘+点击时间线选中片段后调速（0.5–3×，音高保持）")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 底部时间线

    private var timelinePane: some View {
        VStack(alignment: .leading, spacing: 4) {
            timelineToolbar
            HStack(alignment: .top, spacing: 4) {
                // 封面（剪映 02.png：轨道左缘的小按钮）
                Button {
                    model.saveCoverFrame()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "pencil.and.scribble")
                            .font(.caption)
                        Text("封面").font(.caption2)
                    }
                    .frame(width: 44, height: 52)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .controlBackgroundColor)))
                }
                .buttonStyle(.plain)
                .help("抓播放头当前帧存为封面 PNG")
                ZoomTimelineStrip(model: model)
                    .frame(height: 120)
            }
            Spacer(minLength: 0)
            Text("空白拖选=波纹删除 · 拖白线=修剪接缝 · ⌘+点击=选段调速 · 双击音频道=音量关键帧 · 接缝右键/⇧⌘T=转场 · 空格播放 ←→ 逐帧 · ⌘B 分割")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(8)
        .background(panelBackground)
    }

    /// 时间线编辑工具栏（剪映 02.png 底部那一排，图标顺序逐一对齐）：
    /// +（添加素材）/ 选择▾ / 撤销 / 重做 / 分割 / 向左裁剪 / 向右裁剪 / 删除，
    /// 随后按 02.png 的功能组（文本/遮挡/裁剪置灰；倒放/变速/定格/镜像/旋转/导出片段做活，
    /// 复制片段因时间线暂不支持同素材重复出现而保持置灰），右端收编 − / 缩放滑杆 / ＋ / ⋮
    /// （统计文本移入 ⋮ 菜单的 disabled 项）。窗口族为手建 NSHostingView：只用手势无关的
    /// Button / Menu / Slider / `.help`。
    private var timelineToolbar: some View {
        HStack(spacing: 10) {
            Button {
                model.importMusic() // 「+」= 添加素材（离线应用可导入的即配乐）
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "plus")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(OmiStyle.accent)
                    Circle()
                        .fill(OmiStyle.accent)
                        .frame(width: 4, height: 4)
                        .offset(x: 4, y: -3)
                }
            }
            .help("添加素材（导入音频到配乐轨）")
            Menu {
                Button("指针选择") {}
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "cursorarrow")
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("选择工具")
            Divider().frame(height: 16)
            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!model.canUndo).help("撤销（⌘Z）")
            Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!model.canRedo).help("重做（⇧⌘Z）")
            Divider().frame(height: 16)
            Button { model.splitAtPlayhead() } label: {
                Image(systemName: "rectangle.split.2x1")
            }.help("分割（⌘B）：播放头处一分为二")
            Button { model.trimLeftAtPlayhead() } label: {
                Image(systemName: "arrow.left.to.line")
            }.help("向左裁剪：裁掉播放头左侧")
            Button { model.trimRightAtPlayhead() } label: {
                Image(systemName: "arrow.right.to.line")
            }.help("向右裁剪：裁掉播放头右侧")
            Button { model.deleteSelectedClip() } label: {
                Image(systemName: "trash")
            }.help("删除选中片段（未选中 = 播放头所在片段）")
            Divider().frame(height: 16)

            // —— 功能组（02.png 左起：文本 / 遮挡 / 裁剪 / 倒放 / 镜像 / 旋转 …） ——
            // 未实现的仍置灰并写明原因（裁剪不复刻、复制片段需时间线支持同素材多次出现）。
            // 文本（C-2 Task 4 解锁）：点击切左栏文本页签（02.png 序位不变）。
            Button { sideTab = .text } label: {
                Image(systemName: "textformat.characters")
            }.help("文本")
            disabledTool("shield", "遮挡/马赛克：未实现")
            disabledTool("crop", "裁剪：未实现")
            // 倒放 / 变速 / 定格（Task 10b 模型接线）
            Button { model.toggleReversedAtPlayhead() } label: {
                Image(systemName: "gobackward")
            }.help("倒放播放头所在片段（音频反转播放）")
            Button {
                // 选中片段是进入速度面板的前提；播放头处无片段时不改选择，只切页签。
                if let index = model.clipIndex(atOutputTime: model.playhead) {
                    model.selectedClipIndex = index
                }
                inspectorTab = .speed
            } label: {
                Image(systemName: "speedometer")
            }.help("变速")
            Button { model.freezeAtPlayhead() } label: {
                Image(systemName: "pause.rectangle")
            }.help("在播放头处定格 3 秒（可在速度面板改时长）")
            // 镜像 / 旋转 90°（Task 13 画面模型）
            Button { model.toggleFlipH() } label: {
                Image(systemName: "arrow.left.and.right.square")
            }.help("水平镜像")
            Button { model.rotate90Clockwise() } label: {
                Image(systemName: "rotate.right")
            }.help("顺时针旋转 90°")
            // 其余未实现占位（保持置灰 + 悬停说明）。
            disabledTool("pencil", "编辑：未实现")
            disabledTool("rectangle.dashed", "选中工具：未实现")
            // 02.png 尾部收紧（Task 16）：特效 / 复制片段紧邻智能裁剪，剪刀收在
            // 麦克风之前（02.png 的顺序是智能裁剪靠尾）。
            disabledTool("sparkles", "特效：未实现")
            disabledTool("square.on.square", "复制片段：需要时间线支持同一素材多次出现，本版未实现")
            disabledTool("scissors", "智能裁剪：未实现")
            // 导出片段（Task 10c 独立入口：不删原片、不清草稿）。
            Button { model.exportSelectedClip() } label: {
                Image(systemName: "rectangle.portrait.and.arrow.right")
            }.help("导出选中片段为独立文件（不删原片、不清草稿）")
            Spacer()
            // 配音（Task 11）：录制中切换为红色停止键。
            Button {
                if model.isRecordingVoiceover {
                    model.stopVoiceoverRecording()
                } else {
                    Task { await model.startVoiceoverRecording() }
                }
            } label: {
                Image(systemName: model.isRecordingVoiceover ? "stop.circle.fill" : "mic.circle")
                    .foregroundStyle(model.isRecordingVoiceover ? Color.red : OmiStyle.accent)
            }
            .help(LocalizedStringKey(model.isRecordingVoiceover
                ? "停止配音录制"
                : "开始配音录制（从播放头所在位置开始，到片尾自动停止）"))
            Divider().frame(height: 16)
            // 右端：缩小 / 既有滑杆 / 放大 / ⋮（1…200，×÷1.2；滑动与 ± 同步钳制）。
            Button {
                model.timelineZoom = min(200, max(1, model.timelineZoom / 1.2))
            } label: {
                Image(systemName: "minus")
            }.help("缩小时间线（÷1.2）")
            Slider(
                value: Binding(get: { model.timelineZoom }, set: { model.timelineZoom = $0 }),
                in: 1...200)
                .frame(width: 90)
                .help("时间线缩放（⌘+滚轮）")
            Button {
                model.timelineZoom = min(200, max(1, model.timelineZoom * 1.2))
            } label: {
                Image(systemName: "plus")
            }.help("放大时间线（×1.2）")
            Menu {
                Button("适应时间线") {
                    model.timelineZoom = 1
                    model.timelineOffset = 0
                }
                Divider()
                // 统计文本从工具栏移入菜单（disabled，不可点）。
                Button {
                } label: {
                    Text("共 \(model.clips.count) 段 · 源裁切 \(String(format: "%.1f", model.totalCutSeconds))s · 成片 ≈ \(String(format: "%.1f", model.exportDuration))s")
                }
                .disabled(true)
            } label: {
                Text("⋮").font(.callout)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden) // 02.png 是纯 ⋮，不带下拉箭头
            .fixedSize()
            .help("更多：适应时间线 · 片段统计")
        }
        .buttonStyle(.plain)
        .font(.callout)
    }

    /// 工具栏置灰占位（未实现功能统一样式 + 悬停说明）。
    private func disabledTool(_ symbol: String, _ help: String) -> some View {
        Button {} label: {
            Image(systemName: symbol)
        }
        .disabled(true)
        .help(LocalizedStringKey(help))
    }

    // MARK: 播放行

    private var playControlRow: some View {
        HStack(spacing: 12) {
            Button {
                model.togglePlay()
            } label: {
                Label(model.isPlaying ? "暂停" : "播放",
                      systemImage: model.isPlaying ? "pause.fill" : "play.fill")
            }
            // 时间码（剪映同款 HH:MM:SS:FF @30）。
            Text("\(model.playheadTimecode) / \(model.durationTimecode)")
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(OmiStyle.subtleText)
            Spacer()
            // 撤销/重做（剪映对齐·⌘Z / ⇧⌘Z）。
            Button {
                model.undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .disabled(!model.canUndo)
            .help("撤销（⌘Z）")
            Button {
                model.redo()
            } label: {
                Image(systemName: "arrow.uturn.forward")
            }
            .disabled(!model.canRedo)
            .help("重做（⇧⌘Z）")
            // 封面（剪映 01.png 左侧按钮复刻）：抓播放头当前帧存 PNG
            Button {
                model.saveCoverFrame()
            } label: {
                Label("封面", systemImage: "photo.on.rectangle.angled")
            }
            .help("抓取播放头当前帧存为封面图（PNG）")
            // 转场循环按钮（剪映对齐·无鼠标通道）：对播放头最近接缝 无→黑场→溶解→无
            Button {
                _ = model.cycleTransitionNearPlayhead()
            } label: {
                Text(model.transitionLabelAtPlayhead.map { "转场：\($0)" } ?? "转场")
                    .font(.callout)
            }
            .disabled(model.clips.count < 2)
            .help("循环切换播放头最近接缝的转场：无 → 黑场 → 溶解（⇧⌘T）")
            Button("在播放头添加分段") {
                model.addSegment(at: model.playhead)
            }
        }
    }

    // MARK: 分段列表（增/选/调档位/删；原生 NSTableView——SwiftUI 手势/菜单层不可用）

    @ViewBuilder
    private var segmentSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("缩放分段").font(.headline)
                Text("\(model.segments.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(OmiStyle.subtleText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
            }
            if model.segments.isEmpty {
                Text("暂无分段——播放到目标位置后点「在播放头添加分段」，或在时间线上拖段块两端调整入出点。")
                    .font(.footnote)
                    .foregroundStyle(OmiStyle.subtleText)
            } else {
                ZoomSegmentTable(model: model)
                    .frame(height: CGFloat(model.segments.count) * ZoomSegmentTable.rowHeight)
            }
        }
    }

    // MARK: 选中段细节（九宫格中心）

    @ViewBuilder
    private var selectedSegmentSection: some View {
        if let index = model.selectedIndex, model.segments.indices.contains(index) {
            OmiCard {
                HStack(alignment: .top, spacing: 16) {
                NinePatchGrid(currentCenter: model.segments[index].center) { row, column in
                    model.setCenter(atIndex: index, ninePatchRow: row, column: column)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("缩放中心（九宫格）").font(.subheadline)
                    Text("点选九宫格设定「段 \(index + 1)」的缩放中心；与点击自动缩放同一画面口径（格中心 ±1/6 归一化）。")
                        .font(.footnote)
                        .foregroundStyle(OmiStyle.subtleText)
                }
                Spacer()
                }
            }
        }
    }

    // MARK: 选中 clip 速度面板（剪映对齐·⌘+点击选中）

    @ViewBuilder
    private var selectedClipSection: some View {
        if let index = model.selectedClipIndex, model.clips.indices.contains(index) {
            OmiCard {
                HStack(spacing: 16) {
                    Text("片段 \(index + 1)")
                        .font(.subheadline.weight(.semibold))
                    // Binding get 防御过期下标（差分更新可能在 body 守卫重评前触达）
                    Picker("速度", selection: Binding(
                        get: { model.clips.indices.contains(index) ? model.clips[index].speed : 1.0 },
                        set: { model.setClipSpeed(at: index, speed: $0) })) {
                        Text("0.5×").tag(0.5)
                        Text("1×").tag(1.0)
                        Text("1.25×").tag(1.25)
                        Text("1.5×").tag(1.5)
                        Text("2×").tag(2.0)
                        Text("3×").tag(3.0)
                    }
                    .frame(width: 120)
                    Text("时长 \(model.clips.indices.contains(index) ? String(format: "%.1f", model.clips[index].displayDuration) : "—")s")
                        .font(.footnote)
                        .foregroundStyle(OmiStyle.subtleText)
                    Spacer()
                    Button("取消选中") { model.selectedClipIndex = nil }
                        .buttonStyle(.plain)
                        .font(.footnote)
                }
            }
        }
    }

    // MARK: 音轨卡（批次 4b：原声音量 + 配乐）

    private var audioTracksSection: some View {
        OmiCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("音轨").font(.headline)
                HStack(spacing: 8) {
                    Text("原声").frame(width: 44, alignment: .leading)
                        .font(.callout)
                    Slider(value: Binding(
                        get: { model.sourceVolume },
                        set: { model.setSourceVolume($0) }), in: 0...1)
                        .help("0% = 消除原声，导出与预览一致")
                    Text("\(Int((model.sourceVolume * 100).rounded()))%")
                        .font(.system(.footnote, design: .monospaced))
                        .frame(width: 44, alignment: .trailing)
                }
                HStack(spacing: 8) {
                    Text("配乐").frame(width: 44, alignment: .leading)
                        .font(.callout)
                    if let music = model.backgroundMusic {
                        Slider(value: Binding(
                            get: { music.volume },
                            set: { model.setMusicVolume($0) }), in: 0...1)
                        Text(music.name)
                            .font(.caption)
                            .lineLimit(1)
                            .frame(maxWidth: 110, alignment: .leading)
                        Button {
                            model.removeMusic()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .help("移除配乐")
                    } else {
                        Button("导入音频…") { model.importMusic() }
                        Text("预览与导出均生效，循环铺满成片")
                            .font(.caption)
                            .foregroundStyle(OmiStyle.faintText)
                    }
                }
                Text("配乐音量建议 ≤50%——盖过人声是常见事故。")
                    .font(.caption2)
                    .foregroundStyle(OmiStyle.faintText)
                voiceoverRow
            }
        }
    }

    /// 配音行（Task 17）：四态 = 无配音未录制 / 录制中 / 已有配音 / 启动失败提示。
    /// 录制中整行只留红点 +「录制中…」+ 停止：删除 / 音量 / 重录一律不渲染——`removeVoiceover()`
    /// 不中止录制，录制结束会把新录音以音量 1 落库，等于把用户的删除又撤销了（Task 11 评审发现）。
    @ViewBuilder
    private var voiceoverRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.isRecordingVoiceover {
                HStack(spacing: 8) {
                    Text("配音").frame(width: 44, alignment: .leading)
                        .font(.callout)
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                    Text("录制中…")
                        .font(.caption)
                        .foregroundStyle(Color.red)
                    Spacer()
                    Button {
                        model.stopVoiceoverRecording()
                    } label: {
                        Label("停止", systemImage: "stop.circle.fill")
                    }
                    .help("停止配音录制")
                }
            } else if let voiceover = model.voiceover {
                HStack(spacing: 8) {
                    Text("配音").frame(width: 44, alignment: .leading)
                        .font(.callout)
                    Slider(value: Binding(
                        get: { voiceover.volume },
                        set: { model.setVoiceoverVolume($0) }), in: 0...1)
                    Text("\(Int((voiceover.volume * 100).rounded()))%")
                        .font(.system(.footnote, design: .monospaced))
                        .frame(width: 44, alignment: .trailing)
                    Button {
                        model.removeVoiceover()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .help("从时间线移除（录音文件保留）")
                    // 重录 = 直接重开录制，**不先删除**：录制器用临时文件 + 安全替换，
                    // 录制失败 / 中途取消时现有配音仍在（Ruling N）。
                    Button("重录") {
                        Task { await model.startVoiceoverRecording() }
                    }
                    .help("从播放头重新录制（停止后用新录音覆盖）")
                }
                Text("\(voiceover.fileName) · 起点 \(String(format: "%.1f", voiceover.startOutputTime))s")
                    .font(.caption)
                    .foregroundStyle(OmiStyle.subtleText)
                    .lineLimit(1)
            } else {
                HStack(spacing: 8) {
                    Text("配音").frame(width: 44, alignment: .leading)
                        .font(.callout)
                    Button {
                        Task { await model.startVoiceoverRecording() }
                    } label: {
                        Label("录制配音", systemImage: "mic.circle")
                    }
                    Text("从播放头开始录，到片尾自动停；导出时与原声、配乐混音")
                        .font(.caption)
                        .foregroundStyle(OmiStyle.faintText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let failure = model.voiceoverStartFailure {
                Text(failure)
                    .font(.caption2)
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Ruling M 已知限制：必须上屏（本批已告知用户的设计限制，不是可选文案）。
            Text("配音从录制时的播放头位置开始；之后删减/插入片段或拖动接缝，配音不会跟着移动，需要重录。")
                .font(.caption2)
                .foregroundStyle(OmiStyle.faintText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 导出参数 + 预估 + 进度

    private var exportSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("导出").font(.headline)
            Text("输出：\(viewModel.suggestedEditedDestinationName(for: model.item, hasEdits: model.hasEdits))（与源同目录）")
                .font(.footnote)
                .foregroundStyle(OmiStyle.subtleText)
            HStack(spacing: 16) {
                Picker("帧率", selection: $model.fpsChoice) {
                    Text("沿用源").tag(ZoomEditorModel.FPSChoice.source)
                    Text("24 fps").tag(ZoomEditorModel.FPSChoice.fps24)
                    Text("30 fps").tag(ZoomEditorModel.FPSChoice.fps30)
                    Text("60 fps").tag(ZoomEditorModel.FPSChoice.fps60)
                }
                .frame(width: 130)
                Picker("分辨率", selection: $model.heightChoice) {
                    Text("源分辨率").tag(ZoomEditorModel.HeightChoice.source)
                    Text("1080p").tag(ZoomEditorModel.HeightChoice.h1080)
                    Text("720p").tag(ZoomEditorModel.HeightChoice.h720)
                }
                .frame(width: 130)
                Picker("编码", selection: $model.codec) {
                    Text("H.264").tag(VideoCodec.h264)
                    Text("HEVC").tag(VideoCodec.hevc)
                }
                .frame(width: 110)
                Spacer()
                Text("预估大小：\(model.estimatedSizeText)（近似值）")
                    .font(.footnote)
                    .foregroundStyle(OmiStyle.subtleText)
            }
            progressArea
            HStack {
                Spacer()
                Button {
                    model.export()
                } label: {
                    Label("开始导出", systemImage: "square.and.arrow.up")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(OmiStyle.accent))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(viewModel.zoomRenderProgress != nil)
            }
        }
    }

    @ViewBuilder
    private var progressArea: some View {
        if let progress = viewModel.zoomRenderProgress {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: progress)
                Text("正在渲染成片…\(Int((progress * 100).rounded()))%")
                    .font(.footnote)
                    .foregroundStyle(OmiStyle.subtleText)
            }
        }
    }
}

/// 源片预览容器（Task 15）：底层原生 `AVPlayerView`（悬浮传输控件，悬停出现）+
/// 顶层 `NSImageView` 覆盖层（倒放段逐帧 CGImage；默认隐藏）。播放/跳播真源仍是
/// `ZoomEditorModel` 的 AVPlayer；覆盖层帧经 `previewOverlayHandler` 由模型投递。
private struct PlayerPreview: NSViewRepresentable {
    let model: ZoomEditorModel

    /// 记录已挂载的容器：`updateNSView` 每次 SwiftUI 重绘都会调，只在容器更替时重挂
    /// handler（重复赋值会层层累积闭包）。
    final class Coordinator {
        weak var container: PlayerPreviewContainerView?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PlayerPreviewContainerView {
        let container = PlayerPreviewContainerView()
        container.playerView.player = model.activePlayer
        container.previewOverlayView.model = model
        context.coordinator.container = container
        model.previewOverlayHandler = { [weak container] image in
            container?.setOverlay(image)
        }
        // 活动播放器重绑推送（镜像 previewOverlayHandler；updateNSView 只走一次的窗口族）。
        model.activePlayerHandler = { [weak container] player in
            container?.playerView.player = player
        }
        return container
    }

    func updateNSView(_ view: PlayerPreviewContainerView, context: Context) {
        // 多源（Phase B-1）：合成播放器就绪/重建换人时由 @Published 驱动本更新。
        // ⚠️ 本窗口族 SwiftUI 桥 updateNSView 实际只走一次（手建 NSHostingView 病理），
        // 换绑必须依赖下方 activePlayerHandler 推送，不能指望这里的重评估。
        if view.playerView.player !== model.activePlayer {
            view.playerView.player = model.activePlayer
            // 换播放器可能换视频尺寸 → 内容矩形随变（C-1 Task 3），补一拍重绘。
            view.previewOverlayView.needsDisplay = true
        }
        if context.coordinator.container !== view {
            context.coordinator.container = view
            view.previewOverlayView.model = model
            model.previewOverlayHandler = { [weak view] image in
                view?.setOverlay(image)
            }
            model.activePlayerHandler = { [weak view] player in
                view?.playerView.player = player
            }
        }
    }
}

/// 预览容器：AVPlayerView 铺满 + 覆盖层图像视图铺满 + 叠层视图（后加 = 在上层；
/// C-1 Task 3 第三层：模型叠层按视频内容矩形绘制，压倒放帧覆盖层与视频本体之上）。
private final class PlayerPreviewContainerView: NSView {
    let playerView = AVPlayerView()
    private let overlayView = PassthroughImageView()
    let previewOverlayView = PreviewOverlayView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        playerView.controlsStyle = .floating
        playerView.videoGravity = .resizeAspect
        overlayView.imageScaling = .scaleProportionallyUpOrDown
        overlayView.isHidden = true
        // 内容矩形映射的视频尺寸源（容器注入，读活动播放器当前条目；零值由
        // `overlayContentRect` 回退视图全幅）。weak self：视图持闭包、闭包不持容器。
        previewOverlayView.videoSizeProvider = { [weak self] in
            self?.playerView.player?.currentItem?.presentationSize ?? .zero
        }
        for subview in [playerView, overlayView, previewOverlayView] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
            NSLayoutConstraint.activate([
                subview.leadingAnchor.constraint(equalTo: leadingAnchor),
                subview.trailingAnchor.constraint(equalTo: trailingAnchor),
                subview.topAnchor.constraint(equalTo: topAnchor),
                subview.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
    }

    required init?(coder: NSCoder) {
        fatalError("PlayerPreviewContainerView 只经代码创建")
    }

    /// 投递/清除覆盖帧（nil → 隐藏）。
    func setOverlay(_ image: CGImage?) {
        if let image {
            overlayView.image = NSImage(cgImage: image, size: .zero)
            overlayView.isHidden = false
        } else {
            overlayView.image = nil
            overlayView.isHidden = true
        }
    }
}

/// 覆盖层图像视图：可见时仍放行鼠标（穿透到下层 AVPlayerView 的悬浮传输控件）。
private final class PassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 预览叠层视图（C-1 Task 3）：预览容器第三层，按视频内容矩形（aspectFit 居中——
/// 信箱/左右黑边时归一化叠层对齐**视频**而非视图矩形）绘制 `OverlayCanvasRenderer`
/// 真源帧。模型变化驱动重绘走自持 objectWillChange 订阅（镜像 `ZoomTimelineCanvas
/// .observeModel` 纪律——本窗口族 SwiftUI 桥只走一次，视图自持订阅绕过宿主桥）；
/// `hitTest` nil 鼠标穿透到下层 AVPlayerView 悬浮传输控件。
final class PreviewOverlayView: NSView {
    /// 绘制输入（overlays + playhead；weak——模型持有窗口层级，视图不反向持锚）。
    weak var model: ZoomEditorModel? {
        didSet { observeModel() }
    }

    /// 视频尺寸提供器（容器 init 注入：读活动播放器当前条目 presentationSize；
    /// 零/无效值由 `overlayContentRect` 回退视图全幅）。
    var videoSizeProvider: (() -> CGSize)?

    /// 模型变化 → 重绘订阅（hop 纪律同 `ZoomTimelineCanvas.observeModel`）。
    private var changeObservation: AnyCancellable?

    /// 视频内容矩形（aspectFit 居中于视图；videoSize 零/无效 → 视图全幅）。镜像
    /// `ZoomTimelineGeometry.aspectFitRect` 的 fit 语义，但输入输出为 CGSize/CGRect
    ///（既有函数不动）。纯函数：钉测与 draw 共用（Review Focus 2 钉定点）。
    nonisolated static func overlayContentRect(viewSize: CGSize, videoSize: CGSize) -> CGRect {
        guard viewSize.width > 0, viewSize.height > 0,
              videoSize.width > 0, videoSize.height > 0,
              viewSize.width.isFinite, viewSize.height.isFinite,
              videoSize.width.isFinite, videoSize.height.isFinite
        else { return CGRect(origin: .zero, size: viewSize) }
        let scale = min(viewSize.width / videoSize.width, viewSize.height / videoSize.height)
        let size = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        return CGRect(x: (viewSize.width - size.width) / 2,
                      y: (viewSize.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let model else { return }
        let videoSize = videoSizeProvider?() ?? .zero
        let contentRect = Self.overlayContentRect(viewSize: bounds.size, videoSize: videoSize)
        guard let image = OverlayCanvasRenderer.cgImage(
            for: model.overlays, at: model.playhead, canvasSize: contentRect.size) else { return }
        NSImage(cgImage: image, size: contentRect.size).draw(in: contentRect)
    }

    /// 模型变化 → 重绘订阅（镜像 `ZoomTimelineCanvas.observeModel`：objectWillChange
    /// 先于变更落地——hop 一拍再重绘）。
    private func observeModel() {
        changeObservation?.cancel()
        guard let model else { return }
        changeObservation = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.needsDisplay = true
                self.displayIfNeeded()
            }
        }
    }
}

/// 九宫格中心选择（3×3；当前中心所在格高亮，`ZoomEditorLogic.ninePatchCell` 逆映射）。
private struct NinePatchGrid: View {
    let currentCenter: CGPoint
    let onSelect: (_ row: Int, _ column: Int) -> Void

    var body: some View {
        let current = ZoomEditorLogic.ninePatchCell(for: currentCenter)
        VStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { column in
                        Button {
                            onSelect(row, column)
                        } label: {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(current.row == row && current.column == column
                                      ? OmiStyle.accent
                                      : Color.secondary.opacity(0.25))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help("缩放中心：\(row == 0 ? "上" : row == 1 ? "中" : "下")\(column == 0 ? "左" : column == 1 ? "中" : "右")")
                    }
                }
            }
        }
    }
}

// MARK: - 编辑器窗口管理（AppKit 面缺口：SwiftUI 行菜单开独立 NSWindow）

/// 编辑器窗打开器（P9/T18）：文件列表行菜单「编辑…」入口。按成片 URL 键控单实例
///（重复「编辑…」前置既有窗，不叠开第二个编辑器编辑同片）；关闭仅隐藏内容释放语义
///（`isReleasedWhenClosed = false` 复用窗口惯例），willClose 时停播/摘观察器并摘出
/// 登记表——再开即全新模型（草稿已即时落盘，无状态丢失）。LSUIElement 激活前置同
/// 文件列表窗（`openRecordingList`）惯例。
@MainActor
enum ZoomEditorWindowOpener {
    private static var controllers: [URL: NSWindowController] = [:]
    private static var closeObservers: [URL: NSObjectProtocol] = [:]

    // MARK: 键盘路由（剪映对齐·批次 1；SwiftUI 控件激活存活但键盘层不可依赖——本窗口
    // 族病理；本地 keyDown 监听按「key 窗 = 编辑器窗」路由到对应模型，文本编辑中放行）
    /// 监听器与路由表跨 actor 缝：`addLocalMonitorForEvents(matching: .keyDown)` 恒主
    /// 线程投递（文档契约），nonisolated(unsafe) 静态仅作线程契约载体；动作一律 Task hop
    /// 回主 actor 执行。键按下时同步返回 nil 吞键（异步 hop 不影响吞键决策）。
    nonisolated(unsafe) private static var keyMonitor: Any?
    nonisolated(unsafe) private static var keyTargets: [ObjectIdentifier: ZoomEditorModel] = [:]

    private static func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let window = event.window, window === NSApp.keyWindow,
                  let model = keyTargets[ObjectIdentifier(window)] else { return event }
            if window.firstResponder is NSTextView { return event } // 文本编辑中不劫持
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch event.keyCode {
            case 49 where mods.isEmpty: // 空格 = 播放/暂停
                Task { @MainActor in model.togglePlay() }
                return nil
            case 123 where mods == .shift: // ⇧← = 后退 1s
                Task { @MainActor in model.stepSeconds(-1) }
                return nil
            case 123 where mods.isEmpty: // ← = 后退 1 帧
                Task { @MainActor in model.stepFrames(-1) }
                return nil
            case 124 where mods == .shift: // ⇧→ = 前进 1s
                Task { @MainActor in model.stepSeconds(1) }
                return nil
            case 124 where mods.isEmpty: // → = 前进 1 帧
                Task { @MainActor in model.stepFrames(1) }
                return nil
            case 115 where mods.isEmpty: // Home = 跳到片头
                Task { @MainActor in model.seek(to: 0) }
                return nil
            case 119 where mods.isEmpty: // End = 跳到片尾
                Task { @MainActor in model.seek(to: model.sourceDuration) }
                return nil
            case 6 where mods.contains(.command): // ⌘Z / ⇧⌘Z = 撤销/重做
                let isRedo = mods.contains(.shift)
                Task { @MainActor in isRedo ? model.redo() : model.undo() }
                return nil
            case 11 where mods == .command: // ⌘B = 播放头处分割
                Task { @MainActor in model.splitAtPlayhead() }
                return nil
            case 17 where mods == [.command, .shift]: // ⇧⌘T = 循环最近接缝转场
                Task { @MainActor in _ = model.cycleTransitionNearPlayhead() }
                return nil
            case 51 where mods.isEmpty && model.selectedOverlayID != nil: // ⌫ = 删除选中叠层（C-1 Task 5）
                Task { @MainActor in
                    guard let id = model.selectedOverlayID else { return }
                    model.removeOverlay(id: id)
                }
                return nil
            default:
                return event
            }
        }
    }

    static func open(for item: RecordingFileMetadata, viewModel: RecordingListViewModel) {
        if let existing = controllers[item.url] {
            NSApp.activate(ignoringOtherApps: true)
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let model = ZoomEditorModel(item: item, listViewModel: viewModel)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(format: NSLocalizedString("编辑 — %@", comment: "Editor window title"), item.name)
        // 剪映 02.png 复刻：整窗深色观感（面板/检查器/时间线同一色阶）
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ZoomEditorView(model: model, viewModel: viewModel))
        window.center()
        let controller = NSWindowController(window: window)
        controllers[item.url] = controller
        // 键盘路由登记 + 全局监听恰一次安装（多编辑器窗并存按 key 窗分发）。
        keyTargets[ObjectIdentifier(window)] = model
        installKeyMonitorIfNeeded()
        // 关闭登记摘除（NSWindowDelegate 的 Swift 隔离桥接在此工具链不可用——通知惯例，
        // RecordingListWindowController didBecomeKey 同款）：所有隔离状态访问都在
        // `Task { @MainActor }` 内。
        closeObservers[item.url] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak model] _ in
            Task { @MainActor in
                model?.prepareForClose()
                controllers[item.url] = nil
                keyTargets[ObjectIdentifier(window)] = nil
                if let observer = closeObservers[item.url] {
                    NotificationCenter.default.removeObserver(observer)
                    closeObservers[item.url] = nil
                }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }
}
