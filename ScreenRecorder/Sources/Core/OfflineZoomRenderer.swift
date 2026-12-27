import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation

/// 离线缩放导出参数（P9）：nil = 沿用源（fps 沿用源全帧直通；maxHeight 沿用源分辨率）。
/// 钳制在渲染时进行（`fps <= 0` 视同沿用源全帧；maxHeight 经
/// `ExportCore.scaledRenderSize` 只降不升、宽取偶）——本结构不做构造期钳制
///（与 GIFExportOptions 的差异：brief 只钉字段面，档位语义由渲染侧收敛）。
struct ExportVideoOptions: Equatable {
    /// 目标帧率（nil = 沿用源；设定 > 0 时按源时间轴等隔丢帧——PTS 原样保留，时长不动）。
    var fps: Int?
    /// 输出最大高度（nil = 沿用源分辨率；设定且源更高时等比只降不升、宽取偶——
    /// `ExportCore.scaledRenderSize` 同一缩放真源）。
    var maxHeight: Int?
    var codec: VideoCodec
}

/// 离线缩放渲染引擎（P9 核心）：AVAssetReader 逐帧 → 该时刻所在 segment 的
/// `ZoomTransforms.contentTransform`（与实时合成**同一变换真源**——Task 1/17 钉定，
/// 离线侧零复制零变体）→ CI 重投影 → AVAssetWriter 写 MP4。几何与实时
/// `PiPCompositor` 同一 CI 画布口径（CIImage y 向上、bounds = 底帧像素空间）。
///
/// 时间线纪律（「音画时间线不动」）：
/// - 视频逐帧**同 PTS 回写**；音轨经 reader PCM 解码 → writer AAC 重编码（采样率/
///   声道按源、与一期 `AssetWriterSession.addAudioInput` 同档口径），PTS 原样透传
///   ——重编码不改 PTS；两条轨首个到轨样本锚定 `startSession`（同款纪律）；
/// - fps 档丢帧只删视频帧、不动 PTS（等隔采样，时长不变）。
///
/// 写盘纪律（控制器裁定）：导出派生物**不走 .claim**（claim 是录制现场的排他面，
/// 与 T15 GIF/压缩一致无此需求；并发由 T16 导出单飞门防）——直用 AVAssetWriter，
/// 目标经冲突惯例命名保证不覆盖既有文件；失败路径删除半截成片不留垃圾。
/// `expectsMediaDataInRealTime = true` + isReady 轮询后追加：macOS 27 实测非实时档
/// 多轨写入会被跨轨配速饿死（isReadyForMoreMediaData 永不复位）；离线**无丢帧**
/// 由「轮询到受理再追加」保证（与实时「宁丢帧不阻塞」相反——离线丢帧即时间线缺帧）。
///
/// 进度契约（对齐 T15 消费惯例）：0…1、单调到顶恰一次 1.0、主线程外调用（async
/// 主体在协作池线程），经 `ExportCore.deduplicatedProgress` 去重；帧推进按源时间
/// 占比推到 0.95，finishWriting 完成恰推一次 1.0。
/// 真实渲染链路（GPU CI、长片吞吐）归批次真机验收；headless 测试经 `context:` 缝
/// 注入软件渲染上下文（PiPCompositorTests 同纪律）。
///
/// R1 修复（审阅 F1/F2/F3）：
/// - **会话锚点 = 双轨首样本最小 PTS**（F1）——外部文件形态「某轨首样本晚于另一轨」
///   下，锚单轨首样本会让早到轨的样本以早于会话起点的 PTS 追加：macOS 27 静默钳到
///   成片起点压扁片头时间线，旧平台直接追加失败。锚点在装配期（startWriting 前）
///   一次性确定；appenders 兜底跳过早于锚点的病态样本（B 帧源解码序首个样本 PTS
///   未必最小——正常源零行为变化）；
/// - **isReady 有界看门狗**（F2）——轮询 30s 不复位转类型化错误，不无限挂起
///   （`AssetWriterSession.finish` 有界等待同纪律）；
/// - **零可解码样本防线**（F3）——双轨均无可解码样本在 startWriting 前抛
///   `.noRenderableSamples`（损坏源不触达「未 startWriting 的 finishWriting」
///   ObjC 异常路径）；视频轨在但零帧解出（音轨在、视频零帧）在收尾前防线拦截。
enum OfflineZoomRenderer {
    /// 缓入窗口（秒）= 实时 attack 时长——`AutoZoomState.attackDuration` 单一真源
    ///（Task 17 钉定：离线侧不复制常量，与实时同窗）。
    static let easingInWindow: TimeInterval = AutoZoomState.attackDuration
    /// 缓出窗口（秒）= 实时 release 时长——`AutoZoomState.releaseDuration` 单一真源。
    static let easingOutWindow: TimeInterval = AutoZoomState.releaseDuration

    /// 渲染失败的可呈现错误（T16 导出面同族——文案简体中文）。
    enum RenderError: LocalizedError {
        case cannotAddVideoInput
        case cannotAddAudioInput
        case readerFailed(status: AVAssetReader.Status, underlying: Error?)
        case writerFailed(status: AVAssetWriter.Status, underlying: Error?)
        case appendFailedVideo(underlying: Error?)
        case appendFailedAudio(underlying: Error?)
        case cannotCreateOutputBuffer
        /// R1 F2：编码器输入长时间未就绪（isReady 看门狗超时——导出中止而非挂起）
        case appendInputStalled(mediaType: String)
        /// R1 F3：源不含可解码的媒体样本（视频轨在但零可解码帧等损坏源——
        /// 不产出无视频的半残成片，也不触达未启动会话的 finishWriting）
        case noRenderableSamples

        var errorDescription: String? {
            switch self {
            case .cannotAddVideoInput:
                return NSLocalizedString("缩放导出失败：编码器视频输入装配被拒绝", comment: "msg")
            case .cannotAddAudioInput:
                return NSLocalizedString("缩放导出失败：音频输入装配被拒绝", comment: "msg")
            case .readerFailed(let status, let underlying):
                return String(format: NSLocalizedString("缩放导出失败：读取源失败（status=%lld）：%@", comment: "msg"), status.rawValue, underlying.map(String.init(describing:)) ?? NSLocalizedString("无底层错误", comment: "msg"))
            case .writerFailed(let status, let underlying):
                return String(format: NSLocalizedString("缩放导出失败：写入成片失败（status=%lld）：%@", comment: "msg"), status.rawValue, underlying.map(String.init(describing:)) ?? NSLocalizedString("无底层错误", comment: "msg"))
            case .appendFailedVideo(let underlying):
                return String(format: NSLocalizedString("缩放导出失败：视频帧写入失败：%@", comment: "msg"), underlying.map(String.init(describing:)) ?? NSLocalizedString("未知原因", comment: "msg"))
            case .appendFailedAudio(let underlying):
                return String(format: NSLocalizedString("缩放导出失败：音频样本写入失败：%@", comment: "msg"), underlying.map(String.init(describing:)) ?? NSLocalizedString("未知原因", comment: "msg"))
            case .cannotCreateOutputBuffer:
                return NSLocalizedString("缩放导出失败：无法创建输出像素缓冲", comment: "msg")
            case .appendInputStalled(let mediaType):
                return String(format: NSLocalizedString("缩放导出失败：%@编码器长时间未就绪，导出已中止", comment: "msg"), mediaType)
            case .noRenderableSamples:
                return NSLocalizedString("缩放导出失败：源不含可解码的媒体样本", comment: "msg")
            }
        }
    }

    /// segment 内部缩放进度 0…1（线性相位位置；easeInOut 由
    /// `ZoomTransforms.contentTransform` 内部施加——与实时 `AutoZoomState.progress`
    /// 同构：入点缓入、中段满档位、出点缓出、段外/端点 0（= 原始画面，对应
    /// contentTransform 的 progress 0 → nil 口径））。窗口与段长冲突（段短于缓入+
    /// 缓出之和）时窗口各收敛到段长一半：effIn = min(缓入窗, 段长/2)、
    /// effOut = min(缓出窗, 段长 − effIn)——两窗恒不重叠且恰铺满或短于段长。
    static func zoomProgress(for segment: ZoomSegment, at time: TimeInterval) -> Double {
        guard time >= segment.start, time < segment.end else { return 0 } // 半开区间
        let duration = segment.end - segment.start
        let effectiveIn = min(easingInWindow, duration / 2)
        let effectiveOut = min(easingOutWindow, duration - effectiveIn)
        let fromStart = time - segment.start
        if fromStart < effectiveIn { return fromStart / effectiveIn }
        let toEnd = segment.end - time
        if toEnd < effectiveOut { return toEnd / effectiveOut }
        return 1
    }

    // MARK: - 输出命名（nextFileURL 冲突惯例，与 ExportCore 对齐）

    /// 输出 URL：源同目录 `<原名>_缩放.mp4`，同名冲突追加 " (n)" 自 2 递增
    /// （复用 `ExportCore.conflictFreeURL`——冲突惯例单一事实源；不创建文件）。
    static func zoomedDestinationURL(for sourceURL: URL) -> URL {
        let target = sourceURL.deletingLastPathComponent().appendingPathComponent(
            "\(sourceURL.deletingPathExtension().lastPathComponent)\(NSLocalizedString("_缩放", comment: "Zoom export suffix")).mp4")
        return ExportCore.conflictFreeURL(for: target)
    }

    /// 剪辑输出 URL：源同目录 `<原名>_剪辑.mp4`（2026-11-21 剪辑 v1——文档含剪除段
    /// 时走本命名；纯缩放段维持 `_缩放.mp4` 既有惯例，裁决见编辑器导出命名）。
    static func editedDestinationURL(for sourceURL: URL) -> URL {
        let target = sourceURL.deletingLastPathComponent().appendingPathComponent(
            "\(sourceURL.deletingPathExtension().lastPathComponent)\(NSLocalizedString("_剪辑", comment: "Edit export suffix")).mp4")
        return ExportCore.conflictFreeURL(for: target)
    }

    /// 片段输出 URL（02.png Task 10c 导出片段）：源同目录 `<原名>_片段.mp4`，同名冲突追加
    /// " (n)"（复用 `ExportCore.conflictFreeURL`——与 `_缩放` / `_剪辑` 同一惯例与同一本地化
    /// 写法；不创建文件）。片段导出与整片导出各自独立命名——互不串名、互不占位。
    static func clipDestinationURL(for sourceURL: URL) -> URL {
        let target = sourceURL.deletingLastPathComponent().appendingPathComponent(
            "\(sourceURL.deletingPathExtension().lastPathComponent)\(NSLocalizedString("_片段", comment: "Clip export suffix")).mp4")
        return ExportCore.conflictFreeURL(for: target)
    }

    /// 重写样本 PTS（音轨 PTS 平移专用——视频走 adaptor 的 presentationTime 直传）：
    /// 保留原 duration/decodeTime，仅换 presentationTimeStamp。
    static func sampleBuffer(_ sample: CMSampleBuffer, withPresentationTime pts: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr else { return nil }
        timing.presentationTimeStamp = pts
        var output: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: sample,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &output) == noErr
        else { return nil }
        return output
    }

    // MARK: - 轨道缩略图（剪映对齐·批次 3：时间线 filmstrip 的抽帧真源）

    /// 抽帧产物（进程级缓存载体；@unchecked Sendable——CGImage 不可变，跨线程只读）。
    struct Filmstrip: @unchecked Sendable {
        /// 相邻缩略图的时间间隔（秒；槽位网格锚定源时间，随缩放重排宽度）。
        let interval: TimeInterval
        /// 请求时间 → 抽帧（请求时间为键——actualTime 有容差漂移，不作为键）。
        let images: [TimeInterval: CGImage]
    }

    /// 槽位间隔（纯函数）：默认 0.5s 下限；超长片按 ≤240 张自适应放大间隔
    ///（240 × 128×72×4B ≈ 8.8MB 内存上限）。
    static func filmstripInterval(forDuration duration: TimeInterval) -> TimeInterval {
        guard duration.isFinite, duration > 0 else { return 1 }
        return max(duration / 240, 0.5)
    }

    /// 离线抽帧：[0, duration) 按 `filmstripInterval(forDuration:)` 自适应网格逐时间点
    /// 抽帧（±半间隔容差换速度）。失败/无视频轨 → nil。逐张生成（调用方后台任务驱动；
    /// 渐进上屏由调用方裁夺）。多源（2026-12-19）：池来源各自调用（间隔按**各来源**时长
    /// 自适应）；槽位键 = k × interval 整数乘——此前累积加法在大 k 下与乘法相差 ulp 级，
    /// 字典键查找会 miss、槽位静默丢失。
    static func sampleFilmstrip(sourceURL: URL,
                                maxSize: CGSize) async -> Filmstrip? {
        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
        _ = videoTrack // 抽帧经 generator（track 存在性闸）
        let durationSeconds = (try? await asset.load(.duration).seconds) ?? 0
        guard durationSeconds.isFinite, durationSeconds > 0 else { return nil }
        let interval = filmstripInterval(forDuration: durationSeconds)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maxSize
        let tolerance = CMTime(seconds: interval / 2, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var images: [TimeInterval: CGImage] = [:]
        let slotCount = Int((durationSeconds / interval).rounded(.up))
        for slot in 0..<max(slotCount, 0) {
            let time = TimeInterval(slot) * interval
            if let result = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)) {
                images[time] = result.image
            }
        }
        return images.isEmpty ? nil : Filmstrip(interval: interval, images: images)
    }

    /// 变调不变声音频离线渲染（批次 4c）：AVAudioEngine manual rendering +
    /// AVAudioUnitTimePitch——各 clip 段按其速度经 timePitch 播放（音高保持），
    /// 顺序渲染拼接成整条成片音轨。返回交错 float32（L R L R…）@ targetRate 双声道。
    /// 失败抛错（调用方回退线性重采样路径）。
    /// 静音窗口（02png Task 8）：定格段追加 `displayDuration × targetRate` 帧**零**
    ///（静音窗语义收窄为仅定格——倒放段自 E 批 Task 6 起消费离线反转音频出声，与
    /// `EditDocument.mutedOutputWindows` 同口径）——逐段
    /// 向上取整与正常段 `expectedOutputFrames` 一致，总帧数 == outputDuration × targetRate。
    struct PitchPreservedAudio {
        let sampleRate: Double
        let channelCount: Int
        /// 交错 float32 样本（L R L R…）。
        let samples: [Float]
        /// 总帧数（每帧 = channelCount 个样本）。
        let frameCount: Int
    }

    static func renderPitchPreservedAudio(
        sourceURL: URL, clips: [EditClip], targetRate: Double = 48000,
        sourceVolume: Double,
        fadeIn: TimeInterval, fadeOut: TimeInterval,
        keyframes: [EditKeyframe] = [],
        blackGain: @escaping (TimeInterval) -> Double = { _ in 1 },
        poolSourceURLs: [String: URL] = [:],
        reversedAudioCacheDirectory: URL? = nil
    ) async throws -> PitchPreservedAudio {
        guard !clips.isEmpty else { throw RenderError.noRenderableSamples }
        let resolution = EditSourceResolution(mainURL: sourceURL, poolURLs: poolSourceURLs)
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        engine.attach(player)
        engine.attach(timePitch)
        guard let renderFormat = AVAudioFormat(
            standardFormatWithSampleRate: targetRate, channels: 2) else {
            throw RenderError.cannotAddAudioInput
        }
        engine.connect(player, to: timePitch, format: renderFormat)
        engine.connect(timePitch, to: engine.mainMixerNode, format: renderFormat)
        let maximumFrameCount: AVAudioFrameCount = 4096
        try engine.enableManualRenderingMode(
            .offline, format: renderFormat, maximumFrameCount: maximumFrameCount)
        engine.prepare()
        try engine.start()
        // 多源（Phase A-2）：逐来源打开 AVAudioFile，同源连续片段复用文件句柄。
        var audioFiles: [String?: AVAudioFile] = [:]
        var unavailableSources = Set<String?>()
        func audioFile(for sourceID: String?) -> AVAudioFile? {
            if let cached = audioFiles[sourceID] { return cached }
            if unavailableSources.contains(sourceID) { return nil }
            guard let url = resolution.url(for: sourceID) else {
                NSLog("OfflineZoomRenderer: 变调音轨来源解析失败，片段按静音处理（%@）",
                      sourceID ?? "主源")
                unavailableSources.insert(sourceID)
                return nil
            }
            guard let file = try? AVAudioFile(forReading: url) else {
                NSLog("OfflineZoomRenderer: 变调音轨打开失败（无音轨/不可读），片段按静音处理（%@）",
                      url.lastPathComponent)
                unavailableSources.insert(sourceID)
                return nil
            }
            audioFiles[sourceID] = file
            return file
        }
        var output: [Float] = []
        let expectedDuration = clips.reduce(0) { $0 + $1.displayDuration }
        output.reserveCapacity(Int((expectedDuration * targetRate).rounded(.up)) * 2)
        try player.play()
        for clip in clips {
            // 每段补齐/截平到恰 displayDuration × targetRate（Important 3）：来源音频文件
            // 短于片段源区间时，`frameCount` 被文件长度截断——若不补齐，变调路径把逐段样本
            // 顺序拼接，后续片段音频会整体前移（音画不同步）。分支 `continue` 亦经 defer 收口。
            let segmentStart = output.count
            defer {
                if clip.displayDuration.isFinite, clip.displayDuration > 0 {
                    let targetFrames = Int((clip.displayDuration * targetRate).rounded(.up))
                    let currentFrames = (output.count - segmentStart) / 2
                    if currentFrames < targetFrames {
                        output.append(contentsOf: [Float](
                            repeating: 0, count: (targetFrames - currentFrames) * 2))
                    } else if currentFrames > targetFrames {
                        output.removeLast((currentFrames - targetFrames) * 2)
                    }
                }
            }
            // 定格段：音频静音（Task 8 静音窗语义收窄为仅定格）——追加
            // displayDuration × targetRate 帧零，不排任何源段。**须先于下方
            // `clipSourceFrames > 0.05` 早退**：frozen 段源长为 0，若落到该 guard 会被
            // 整段跳过 → 不产出样本 → 音轨塌缩（成片短于视频）。逐段 `.rounded(.up)`
            // 与正常段 expectedOutputFrames 同口径（勿改全局一次取整）。
            func appendSegmentSilence() {
                let silenceFrames = Int((clip.displayDuration * targetRate).rounded(.up))
                output.append(contentsOf: [Float](repeating: 0, count: silenceFrames * 2))
            }
            if clip.frozenDuration != nil {
                guard clip.displayDuration.isFinite, clip.displayDuration > 0 else { continue }
                appendSegmentSilence()
                continue
            }
            // 本段播放来源解析：普通段 = 原声文件片段；倒放段 = 离线反转音频文件全量
            // （E 批 Task 6——反转音频与普通段走同一 scheduleSegment + timePitch 通路，
            // 按 clip.speed 变调播放，时长即 displayDuration；生成失败回退静音占位，
            // 黑场逻辑同级，不阻塞导出）。
            var sourceFile: AVAudioFile?
            var startFrame: AVAudioFramePosition = 0
            var frameCount: AVAudioFrameCount = 0
            if clip.reversed {
                guard clip.displayDuration.isFinite, clip.displayDuration > 0 else { continue }
                if let url = resolution.url(for: clip.sourceID),
                   let reversedURL = try? await ReversedAudioGenerator.reversedAudioFile(
                       for: url,
                       range: CMTimeRange(
                           start: CMTime(seconds: max(clip.sourceStart, 0),
                                         preferredTimescale: 600),
                           duration: CMTime(seconds: max(clip.sourceEnd - max(clip.sourceStart, 0), 0),
                                            preferredTimescale: 600)),
                       cacheDirectory: reversedAudioCacheDirectory
                           ?? ReversedAudioGenerator.defaultCacheDirectory),
                   let file = try? AVAudioFile(forReading: reversedURL) {
                    let fileFrames = AVAudioFramePosition(file.length)
                    let fileRate = file.processingFormat.sampleRate
                    let rangeFrames = AVAudioFramePosition(
                        (max(clip.sourceEnd - max(clip.sourceStart, 0), 0) * fileRate).rounded(.up))
                    frameCount = AVAudioFrameCount(min(rangeFrames, fileFrames))
                    if frameCount > 0 { sourceFile = file }
                }
                if sourceFile == nil {
                    NSLog("OfflineZoomRenderer: 倒放段反转音频不可用，片段按静音处理（%@）",
                          clip.sourceID ?? "主源")
                }
            } else {
                let clipSourceFrames = clip.sourceEnd - clip.sourceStart
                guard clipSourceFrames > 0.05 else { continue }
                // 来源不可用（解析失败 / 视频纯文件无音轨）：按片段显示时长补静音，保持
                // 整条音轨与成片等长（不因一个来源塌缩整轨）。
                guard let file = audioFile(for: clip.sourceID) else {
                    appendSegmentSilence()
                    continue
                }
                let fileFrames = AVAudioFrameCount(file.length)
                let fileRate = file.processingFormat.sampleRate
                startFrame = AVAudioFramePosition(max(clip.sourceStart, 0) * fileRate)
                guard startFrame < AVAudioFramePosition(fileFrames) else {
                    appendSegmentSilence()
                    continue
                }
                frameCount = AVAudioFrameCount(min(clipSourceFrames * fileRate, Double(fileFrames) - Double(startFrame)))
                guard frameCount > 0 else {
                    appendSegmentSilence()
                    continue
                }
                sourceFile = file
            }
            guard let file = sourceFile else {
                appendSegmentSilence()
                continue
            }
            let fileRate = file.processingFormat.sampleRate
            timePitch.rate = Float(clip.speed)
            let expectedOutputFrames = AVAudioFrameCount((Double(frameCount) / fileRate / clip.speed * targetRate).rounded(.up))
            player.scheduleSegment(
                file, startingFrame: startFrame, frameCount: frameCount, at: nil,
                completionHandler: {})
            let buffer = AVAudioPCMBuffer(pcmFormat: renderFormat, frameCapacity: AVAudioFrameCount(maximumFrameCount))!
            var rendered: AVAudioFrameCount = 0
            while rendered < expectedOutputFrames {
                let framesToRender = min(AVAudioFrameCount(maximumFrameCount), expectedOutputFrames - rendered)
                let status = try engine.renderOffline(framesToRender, to: buffer)
                guard status == .success else { throw RenderError.cannotAddAudioInput }
                let frames = Int(buffer.frameLength)
                guard frames > 0 else { break }
                rendered += AVAudioFrameCount(frames)
                let left = buffer.floatChannelData![0]
                let right = buffer.floatChannelData![1]
                for frame in 0..<frames {
                    output.append(left[frame])
                    output.append(right[frame])
                }
            }
        }
        player.stop()
        engine.stop()
        // 总帧数按 clips 期望截齐（引擎渲染末尾可能多出尾巴）
        let totalFrames = output.count / 2
        // 音量 + 关键帧/淡入淡出（按输出时间逐帧增益：关键帧插值优先，无帧回退自动曲线）
        let secondsPerFrame = 1.0 / targetRate
        for frame in 0..<totalFrames {
            let t = Double(frame) * secondsPerFrame
            var gain = Float(sourceVolume)
            if let keyframed = EditKeyframe.volume(atOutputTime: t, keyframes: keyframes) {
                gain *= Float(keyframed)
            } else {
                if fadeIn > 0, t < fadeIn {
                    gain *= Float(t / fadeIn)
                }
                let fromEnd = Double(totalFrames - frame) * secondsPerFrame
                if fadeOut > 0, fromEnd < fadeOut {
                    gain *= Float(fromEnd / fadeOut)
                }
            }
            gain *= Float(blackGain(t)) // 黑场转场压暗（溶解 v1 声音硬切）
            output[frame * 2] *= gain
            output[frame * 2 + 1] *= gain
        }
        return PitchPreservedAudio(
            sampleRate: targetRate, channelCount: 2,
            samples: output, frameCount: totalFrames)
    }

    /// 交错 float32 音频 → CMSampleBuffer 包（帧数 chunkFrames；PTS 递进）。
    static func interleavedFloatSample(
        samples: [Float], chunkStartFrame: Int, chunkFrames: Int,
        channelCount: Int, sampleRate: Double, description: CMFormatDescription,
        pts: CMTime) -> CMSampleBuffer? {
        let byteCount = chunkFrames * channelCount * 4
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
            flags: 0, blockBufferOut: &blockBuffer) == kCMBlockBufferNoErr,
            let blockBuffer else { return nil }
        let base = chunkStartFrame * channelCount // 元素索引（Float 数组，非字节）
        let slice = samples[base..<(base + chunkFrames * channelCount)]
        let copied = slice.withUnsafeBytes { raw -> OSStatus in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!, blockBuffer: blockBuffer,
                offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: CMTimeValue(chunkFrames), timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var output: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: description,
            sampleCount: chunkFrames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &output) == noErr,
            let output else { return nil }
        return output
    }

    /// 音量缩放（原声音量·批次 4b）：PCM 逐帧乘 volume（16-bit int / 32-bit float），
    /// 非 1 音量返回重写后的样本；volume == 1 返回 nil（调用方透传原样本，零拷贝）。
    /// 格式不支持 → nil（透传，尽力而为）。
    static func scaledAudioSample(_ sample: CMSampleBuffer, volume: Float) -> CMSampleBuffer? {
        guard abs(volume - 1) > 1e-4,
              let blockBuffer = CMSampleBufferGetDataBuffer(sample),
              let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                         totalLengthOut: &length, dataPointerOut: &pointer) == kCMBlockBufferNoErr,
              let raw = pointer, length > 0 else { return nil }
        let bytesPerFrame = max(Int(asbd.mBytesPerFrame), 1)
        let sourceFrames = length / bytesPerFrame
        guard sourceFrames > 0 else { return nil }
        let targetBytes = sourceFrames * bytesPerFrame
        var outBlock: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: targetBytes,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: targetBytes,
            flags: 0, blockBufferOut: &outBlock) == kCMBlockBufferNoErr, let outBlock else { return nil }
        let source = UnsafeMutableRawPointer(raw)
        let channels = max(Int(asbd.mChannelsPerFrame), 1)
        if asbd.mBitsPerChannel == 16 {
            let typed = source.bindMemory(to: Int16.self, capacity: sourceFrames * channels)
            var scratch = [Int16](repeating: 0, count: sourceFrames * channels)
            for index in 0..<(sourceFrames * channels) {
                scratch[index] = Int16(clamping: Int(Float(typed[index]) * volume))
            }
            scratch.withUnsafeBytes { rawScratch in
                _ = CMBlockBufferReplaceDataBytes(
                    with: rawScratch.baseAddress!, blockBuffer: outBlock,
                    offsetIntoDestination: 0, dataLength: targetBytes)
            }
        } else if asbd.mBitsPerChannel == 32, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
            let typed = source.bindMemory(to: Float.self, capacity: sourceFrames * channels)
            var scratch = [Float](repeating: 0, count: sourceFrames * channels)
            for index in 0..<(sourceFrames * channels) {
                scratch[index] = typed[index] * volume
            }
            scratch.withUnsafeBytes { rawScratch in
                _ = CMBlockBufferReplaceDataBytes(
                    with: rawScratch.baseAddress!, blockBuffer: outBlock,
                    offsetIntoDestination: 0, dataLength: targetBytes)
            }
        } else {
            return nil
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        var timing = CMSampleTimingInfo()
        if CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) != noErr {
            timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        }
        var output: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: outBlock, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: description,
            sampleCount: sourceFrames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &output) == noErr,
            let output else { return nil }
        return output
    }

    /// 配乐混音导出（批次 4b）——薄壳：`muxAudioTracks(tracks: [AdditionalTrack(music, loop: true)])`
    ///（配乐短于成片时循环铺满）。签名不变（既有调用点/测试零改动）。沙盒书签访问由
    /// 调用方负责包起。
    static func muxBackgroundMusic(editedURL: URL, musicURL: URL, volume: Float,
                                   outputURL: URL) async throws {
        try await muxAudioTracks(
            editedURL: editedURL,
            tracks: [AdditionalTrack(url: musicURL, volume: volume, loop: true)],
            outputURL: outputURL)
    }

    /// 附加音轨（混音输入描述）：url / volume / loop / start（成品时间轴上的起始秒，默认 0）。
    /// 非 loop 轨从 `start` 起一次直插（Task 11 Ruling L：配音跟随播放头）；loop 轨 start 须为 0。
    struct AdditionalTrack {
        var url: URL
        var volume: Float
        var loop: Bool
        var start: TimeInterval = 0

        init(url: URL, volume: Float, loop: Bool, start: TimeInterval = 0) {
            self.url = url
            self.volume = volume
            self.loop = loop
            self.start = start
        }
    }

    /// 通用多轨混音导出（02png Task 8）：成片（已含原声）+ N 条附加音轨 → AVMutableComposition
    ///（视频轨直插 + 原声轨直插 + 每条 track 一条音轨）+ audioMix（原声 1.0 / 各 track 各自
    /// volume，每轨一参数）→ AVAssetExportSession 重编码写 outputURL。
    /// - `loop = true`：循环铺满成片时长（重复插入轨段，每段不超轨自身时长——配乐口径）；
    ///   `start` 须为 0（非 0 按 0 处理并记日志）；
    /// - `loop = false`：从 `start` 起一次直插 min(轨长, max(成片时长 − start, 0))（配音口径——
    ///   超出成片部分不进成品，不依赖 exportSession 裁切）；`start >= 成片时长` → 跳过该轨
    ///   （记日志）。
    /// 附加轨**预检跳过**（评审修复 round 1）：装配前取首音轨 + 时长，不可用（无法读取 /
    /// 无音轨 / 时长 ≤ 0.05s——「存在但不可用」：录制未收尾、录完立刻停、空文件等）→ NSLog
    /// 注明跳过哪条轨及原因，**跳过该轨继续**其余轨（好轨保全：坏配音不连带吞掉配乐）；
    /// 全部跳过 → 不抛，按无附加轨正常导出（视频 + 原声直插）。原声轨逻辑不变。
    /// 沙盒书签访问由调用方负责包起。
    static func muxAudioTracks(editedURL: URL, tracks: [AdditionalTrack],
                               outputURL: URL) async throws {
        let editedAsset = AVURLAsset(url: editedURL)
        let composition = AVMutableComposition()
        // 视频轨直插
        guard let editedVideo = try await editedAsset.loadTracks(withMediaType: .video).first,
              let compositionVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw RenderError.cannotAddVideoInput }
        let editedDuration = try await editedAsset.load(.duration)
        try compositionVideo.insertTimeRange(
            CMTimeRange(start: .zero, duration: editedDuration), of: editedVideo, at: .zero)
        let totalSeconds = CMTimeGetSeconds(editedDuration)
        // 原声轨直插（compositionAudio 提出外层——音量参数段引用）
        var compositionAudio: AVMutableCompositionTrack?
        if let editedAudio = try await editedAsset.loadTracks(withMediaType: .audio).first {
            compositionAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            try compositionAudio?.insertTimeRange(
                CMTimeRange(start: .zero, duration: editedDuration), of: editedAudio, at: .zero)
        }
        // 音量：原声 1.0 / 各 track 各自 volume（audioMix 每轨一参数）
        let mix = AVMutableAudioMix()
        var parameters: [AVMutableAudioMixInputParameters] = []
        if let compositionAudio {
            let p = AVMutableAudioMixInputParameters(track: compositionAudio)
            p.trackID = compositionAudio.trackID
            p.setVolume(1.0, at: .zero)
            parameters.append(p)
        }
        // 附加音轨：每条 track 一条 composition 音轨。装配前预检——无法读取/无音轨/时长
        // ≤ 0.05s → 跳过该轨（NSLog 注明轨与原因）继续其余轨；不抛、不中断整次混音。
        for track in tracks {
            let trackAsset = AVURLAsset(url: track.url)
            let sourceTracks = try? await trackAsset.loadTracks(withMediaType: .audio)
            guard let sourceTrack = sourceTracks?.first else {
                NSLog("OfflineZoomRenderer: 混音轨无法读取或无音轨，跳过（%@）", track.url.lastPathComponent)
                continue
            }
            let trackSeconds = CMTimeGetSeconds((try? await trackAsset.load(.duration)) ?? .zero)
            guard trackSeconds > 0.05 else {
                NSLog("OfflineZoomRenderer: 混音轨时长 %.3fs ≤ 0.05s，跳过（%@）",
                      trackSeconds, track.url.lastPathComponent)
                continue
            }
            // 起点归一（Task 11）：负/非有限 → 0；loop 轨非 0 起点按 0 处理并记日志（配乐铺满口径不变）。
            var startSeconds = track.start.isFinite ? max(track.start, 0) : 0
            if track.loop, startSeconds != 0 {
                NSLog("OfflineZoomRenderer: 循环混音轨起点 %.3fs 非 0，按 0 处理（%@）",
                      startSeconds, track.url.lastPathComponent)
                startSeconds = 0
            }
            // 非 loop 轨起点 ≥ 成片时长 → 整轨在成片之外，跳过（记日志）。
            if !track.loop, startSeconds >= totalSeconds {
                NSLog("OfflineZoomRenderer: 混音轨起点 %.3fs ≥ 成片时长 %.3fs，跳过（%@）",
                      startSeconds, totalSeconds, track.url.lastPathComponent)
                continue
            }
            guard let compositionTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw RenderError.cannotAddAudioInput }
            if track.loop {
                // 循环铺满成片时长（每段不超轨自身时长，从 0 起铺）。
                let fillSeconds = totalSeconds
                var cursor: TimeInterval = 0
                while cursor < fillSeconds - 0.05 {
                    let remaining = fillSeconds - cursor
                    let segment = CMTimeRange(
                        start: .zero,
                        duration: CMTime(seconds: min(trackSeconds, remaining), preferredTimescale: 600))
                    try compositionTrack.insertTimeRange(segment, of: sourceTrack, at: CMTime(seconds: cursor, preferredTimescale: 600))
                    cursor += min(trackSeconds, remaining)
                }
            } else {
                // 一次直插：从 start 起，长度 min(轨长, 成片时长 − start)（恰一段；start = 0 即原口径）。
                let insertSeconds = min(trackSeconds, totalSeconds - startSeconds)
                let segment = CMTimeRange(
                    start: .zero, duration: CMTime(seconds: insertSeconds, preferredTimescale: 600))
                try compositionTrack.insertTimeRange(
                    segment, of: sourceTrack, at: CMTime(seconds: startSeconds, preferredTimescale: 600))
            }
            let p = AVMutableAudioMixInputParameters(track: compositionTrack)
            p.trackID = compositionTrack.trackID
            p.setVolume(track.volume, at: .zero)
            parameters.append(p)
        }
        mix.inputParameters = parameters
        guard let exportSession = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality) else {
            throw RenderError.cannotAddVideoInput
        }
        // 全部附加轨被跳过且无原声 → 无任何音轨可混，audioMix 置 nil（空参数混音器无意义）
        exportSession.audioMix = parameters.isEmpty ? nil : mix
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .mp4
        try? FileManager.default.removeItem(at: outputURL)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exportSession.exportAsynchronously { continuation.resume() }
        }
        guard exportSession.status == .completed else {
            throw RenderError.writerFailed(status: .failed, underlying: exportSession.error)
        }
    }

    /// 转场窗口（纯函数，渲染/钉测共用）：成品时间窗口 + 边界 + 类型 + 右 clip 下标。
    struct TransitionWindow: Equatable {
        let start: TimeInterval
        let end: TimeInterval
        let boundary: TimeInterval
        let kind: EditTransition.Kind
        let seam: Int
    }

    static func transitionWindows(clips: [EditClip],
                                  transitions: [Int: EditTransition]) -> [TransitionWindow] {
        var boundaries: [TimeInterval] = []
        var cursor: TimeInterval = 0
        for clip in clips {
            cursor += clip.displayDuration
            boundaries.append(cursor)
        }
        return transitions.compactMap { seam, transition -> TransitionWindow? in
            guard seam >= 1, seam <= boundaries.count, seam < clips.count else { return nil }
            let boundary = boundaries[seam - 1]
            let half = transition.duration / 2
            return TransitionWindow(
                start: boundary - half, end: boundary + half,
                boundary: boundary, kind: transition.kind, seam: seam)
        }.sorted { $0.start < $1.start }
    }

    /// 溶解对侧取帧的源时间（纯函数）：窗口前半取右 clip 头部、后半取左 clip 尾部
    ///（各自把窗口内进度映射回其素材区）。
    static func crossfadeOtherSourceTime(t: TimeInterval, window: TransitionWindow,
                                         clips: [EditClip]) -> TimeInterval? {
        guard window.seam >= 1, window.seam < clips.count else { return nil }
        let left = clips[window.seam - 1]
        let right = clips[window.seam]
        let half = (window.end - window.start) / 2
        if t < window.boundary {
            let source = right.sourceStart + (t - (window.boundary - half)) * right.speed
            return min(max(source, right.sourceStart), right.sourceEnd)
        }
        let source = left.sourceEnd - ((window.boundary + half) - t) * left.speed
        return min(max(source, left.sourceStart), left.sourceEnd)
    }

    // MARK: - 合成帧计划（剪映 02png Task 7：定格/倒放的导出铺帧真源）

    /// 合成帧计划的一帧：成品输出时刻 + 取帧用的源时刻。
    struct SynthFramePlanFrame: Equatable {
        /// 成品时间轴上的输出时刻（秒）。
        let outputTime: TimeInterval
        /// 取帧源时刻（秒；frozen 恒 sourceStart，reversed 为镜像源时间）。
        let sourceTime: TimeInterval
    }

    /// 合成帧计划（纯函数）：定格段（源恒 sourceStart）与倒放段（镜像
    /// sourceEnd − (t − 段起点) × speed）的输出区间按 framesPerSecond 节拍铺帧——
    /// `outputTime` 从段起点步进 1/fps 至段尾（含首不含尾），与 `sourceTime(forOutputTime:)`
    /// 映射同口径；按 clips 顺序（= 成品升序）返回。无 frozen/reversed → 空。
    /// 渲染循环据此在 reader 样本间按输出时刻穿插写入合成帧（reader 顺序读不到
    /// 逆序帧、也读不到定格段——两者的像素均经 generator 按源时刻取）。
    /// framesPerSecond 非有限/≤ 0 → 空（调用方回退 30 的闸在此兜底）。
    static func synthesizedFramePlan(clips: [EditClip],
                                     framesPerSecond: Double) -> [SynthFramePlanFrame] {
        guard framesPerSecond.isFinite, framesPerSecond > 0 else { return [] }
        let step = 1 / framesPerSecond
        var plan: [SynthFramePlanFrame] = []
        var outputCursor: TimeInterval = 0
        for clip in clips {
            let span = clip.displayDuration
            defer { outputCursor += span }
            guard clip.frozenDuration != nil || clip.reversed else { continue }
            // 含首不含尾：offset = index/fps < span（步进用乘法不累加——免浮点漂移；
            // 边界 ε 容 1/30 这类非精确二进制步长在整倍处差 1 ulp 误判）
            var index = 0
            while Double(index) * step < span - 1e-9 {
                let offset = Double(index) * step
                let source = clip.frozenDuration != nil
                    ? clip.sourceStart
                    : clip.sourceEnd - offset * clip.speed // 镜像（sourceTime(forOutputTime:) 同式）
                plan.append(SynthFramePlanFrame(outputTime: outputCursor + offset, sourceTime: source))
                index += 1
            }
        }
        return plan
    }

    /// 跳过来源片段后的关键帧重映射（多源 Phase A-2 修复 round 1）：按**原输出时间轴**
    /// 的片段落位，把关键帧搬到跳过片段被移除后的有效输出时间轴——跳过区间内的帧丢弃、
    /// 其后帧按累计跳过的 `displayDuration` 前移（与波纹删除半开口径一致：恰在跳过区间
    /// 右边界 `end` 的帧保留并平移）。空跳过集 → 原样（仅过 validate，既有行为不变）。
    /// 关键帧属性（变换/音量）共用同一时间轴，一并重映射。
    static func remappedKeyframes(
        _ keyframes: [EditKeyframe],
        placements: [CompositionPlacement],
        keptClipIndices: Set<Int>
    ) -> [EditKeyframe] {
        let skipped = placements
            .filter { !keptClipIndices.contains($0.clipIndex) }
            .map { (start: $0.outputStart, end: $0.outputStart + $0.outputDuration) }
        guard !skipped.isEmpty else { return EditKeyframe.validate(keyframes) }
        var remapped: [EditKeyframe] = []
        remapped.reserveCapacity(keyframes.count)
        for var frame in keyframes {
            let t = frame.outputTime
            var shift: TimeInterval = 0
            var dropped = false
            for interval in skipped {
                if t < interval.start - 1e-9 { break }
                if t < interval.end - 1e-9 { dropped = true; break }
                shift += interval.end - interval.start
            }
            if dropped { continue }
            frame.outputTime = max(0, t - shift)
            remapped.append(frame)
        }
        return EditKeyframe.validate(remapped)
    }

    /// 画面调整（剪映 02.png「调整」面板）：亮度/对比度/饱和度 → CIColorControls。
    static func applyingAdjust(_ image: CIImage, adjust: EditAdjust) -> CIImage {
        let clean = adjust.validated
        return image.applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: clean.brightness,
            kCIInputContrastKey: clean.contrast,
            kCIInputSaturationKey: clean.saturation,
        ])
    }

    /// 画面变换（剪映 02.png 画面面板，纯函数）：以画布中心为基准旋转+缩放、按画布
    /// 比例平移，余处填黑；圆角用 CIRoundedRectangleGenerator 生成 alpha 掩膜。
    /// scaleY 非 nil → 纵向独立缩放（非等比）；flipH → 水平翻转（中心镜像，并进
    /// x 缩放符号）。尾部合成按 `blend` 分派（02.png「混合」面板，Task 6 接线）：
    /// normal = `composited(over: black)`（逐位不变）；其余五模式走对应 `CIBlendMode*`
    /// 滤镜对黑底画布混合（黑底 = 内容下方图层）。
    static func applyingFrameTransform(_ image: CIImage,
                                       transform: EditTransform,
                                       blend: EditBlendMode = .normal) -> CIImage {
        let clean = transform.validated
        let extent = image.extent
        let width = extent.width
        let height = extent.height
        // 位置偏移必须在**画布坐标系**（镜像/旋转/缩放之后）施加，与预览的 `.offset`
        // 修饰符（最外层）同口径。CGAffineTransform 的 rotated/scaledBy/translatedBy 是
        // 后乘（点映射按调用逆序），故偏移放在构造序列**最前**：点先做居中/缩放/旋转/
        // 回中，最后才平移 offset——否则 offset 会被 scale/rotate/镜像带偏（评审 E：
        // flipH 下同一 offsetX 方向相反、幅度也变）。
        var affine = CGAffineTransform(translationX: width * CGFloat(clean.offsetX),
                                       y: height * CGFloat(clean.offsetY))
        affine = affine.translatedBy(x: extent.midX, y: extent.midY)
        affine = affine.rotated(by: CGFloat(clean.rotationDegrees) * .pi / 180)
        // scaleY 非等比纵向独立（nil = 等比跟随 scale）；flipH 以中心负 x 缩放镜像。
        // 等比 + 不翻转时与旧式 scaledBy(x: scale, y: scale) 同式逐位一致。
        affine = affine.scaledBy(x: CGFloat(clean.scale) * (clean.flipH ? -1 : 1),
                                 y: CGFloat(clean.scaleY ?? clean.scale))
        affine = affine.translatedBy(x: -extent.midX, y: -extent.midY)
        var transformed = image.transformed(by: affine)
        if clean.cornerRadius > 0 {
            let radius = CGFloat(clean.cornerRadius) * min(width, height)
            if let generator = CIFilter(name: "CIRoundedRectangleGenerator") {
                generator.setValue(CIVector(cgRect: extent), forKey: "inputExtent")
                generator.setValue(radius, forKey: "inputRadius")
                generator.setValue(CIColor(red: 1, green: 1, blue: 1, alpha: 1), forKey: "inputColor")
                if let mask = generator.outputImage?.cropped(to: extent) {
                    let black = CIImage(color: .black).cropped(to: extent)
                    transformed = transformed.applyingFilter("CIBlendWithAlphaMask", parameters: [
                        kCIInputBackgroundImageKey: black,
                        kCIInputMaskImageKey: mask,
                    ])
                }
            }
        }
        // 收束回画布（旋转/平移可能超出 extent——多余部分裁掉、空处由黑底合成）
        let black = CIImage(color: .black).cropped(to: extent)
        let cropped = transformed.cropped(to: extent)
        switch blend {
        case .normal:
            return cropped.composited(over: black)
        case .screen:
            return cropped.applyingFilter("CIScreenBlendMode",
                                          parameters: [kCIInputBackgroundImageKey: black])
        case .multiply:
            return cropped.applyingFilter("CIMultiplyBlendMode",
                                          parameters: [kCIInputBackgroundImageKey: black])
        case .overlay:
            return cropped.applyingFilter("CIOverlayBlendMode",
                                          parameters: [kCIInputBackgroundImageKey: black])
        case .darken:
            return cropped.applyingFilter("CIDarkenBlendMode",
                                          parameters: [kCIInputBackgroundImageKey: black])
        case .lighten:
            return cropped.applyingFilter("CILightenBlendMode",
                                          parameters: [kCIInputBackgroundImageKey: black])
        }
    }

    /// 音频线性重采样（变速·v1 变调）：按 speed 对源 PCM 帧最近邻抽帧/复制，构造新
    /// CMSampleBuffer（同格式描述；新时长 = 原时长 ÷ speed）。仅支持 LPCM（渲染器
    /// 音轨解码输出恒 LPCM——16-bit int 或 32-bit float），其他格式返回 nil（调用方
    /// 回退 PTS 平移透传）。
    static func resampledAudioSample(_ sample: CMSampleBuffer, speed: Double,
                                     outputPTS pts: CMTime) -> CMSampleBuffer? {
        guard speed > 0, abs(speed - 1) > 1e-6,
              let blockBuffer = CMSampleBufferGetDataBuffer(sample),
              let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                         totalLengthOut: &length, dataPointerOut: &pointer) == kCMBlockBufferNoErr,
              let raw = pointer, length > 0 else { return nil }
        let bytesPerFrame = max(Int(asbd.mBytesPerFrame), 1)
        let sourceFrames = length / bytesPerFrame
        guard sourceFrames > 0 else { return nil }
        let targetFrames = max(Int((Double(sourceFrames) / speed).rounded(.down)), 1)
        let targetBytes = targetFrames * bytesPerFrame
        var outBlock: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: targetBytes,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: targetBytes,
            flags: 0, blockBufferOut: &outBlock) == kCMBlockBufferNoErr, let outBlock else { return nil }
        let source = UnsafeMutableRawPointer(raw)
        for frame in 0..<targetFrames {
            let sourceFrame = min(Int((Double(frame) * speed).rounded(.down)), sourceFrames - 1)
            let sourceOffset = sourceFrame * bytesPerFrame
            let destinationOffset = frame * bytesPerFrame
            let status = CMBlockBufferReplaceDataBytes(
                with: source.advanced(by: sourceOffset), blockBuffer: outBlock,
                offsetIntoDestination: destinationOffset, dataLength: bytesPerFrame)
            guard status == kCMBlockBufferNoErr else { return nil }
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: CMTimeValue(targetFrames), timescale: CMTimeScale(asbd.mSampleRate)),
            presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var output: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: outBlock, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: description,
            sampleCount: targetFrames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &output) == noErr,
            let output else { return nil }
        return output
    }

    // MARK: - 波形数据（剪映对齐·批次 2：音频波形轨的采样真源）

    /// 波形采样配置（每 bucket 的最小/最大 RMS 对；bucketSeconds 由调用方按目标像素率定）。
    struct WaveformBucket: Equatable {
        /// bucket 起始时间（秒）。
        let start: TimeInterval
        /// 该 bucket 内样本绝对值的最大值（0…1 归一化；静音 bucket = 0）。
        let minimum: Float
        let maximum: Float
    }

    /// 从 PCM 样本缓冲提取 min/max（16-bit 整型或 32-bit 浮点 interleaved；
    /// CoreAudio Float32 的 ±1 口径即归一化）。返回 nil = 格式不支持/无载荷。
    static func waveformExtremes(of sample: CMSampleBuffer) -> (minimum: Float, maximum: Float)? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var length = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                         totalLengthOut: &length, dataPointerOut: &dataPointer) == kCMBlockBufferNoErr,
              let rawPointer = dataPointer, length > 0 else { return nil }
        let pointer = UnsafeMutableRawPointer(rawPointer)
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { return nil }
        var minimum = Float.greatestFiniteMagnitude
        var maximum = -Float.greatestFiniteMagnitude
        let channels = max(Int(asbd.mChannelsPerFrame), 1)
        switch asbd.mFormatID {
        case kAudioFormatLinearPCM where asbd.mBitsPerChannel == 16:
            // 16-bit 整型：归一化除以 32768（interleaved 按首声道取样）。
            let stride = channels * 2
            let usable = length - length % stride
            let typed = pointer.bindMemory(to: Int16.self, capacity: usable / 2)
            let frames = usable / stride
            for frame in 0..<frames {
                let value = Float(typed[frame * channels]) / 32768.0
                minimum = min(minimum, value)
                maximum = max(maximum, value)
            }
        case kAudioFormatLinearPCM where asbd.mBitsPerChannel == 32 && asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0:
            let stride = channels * 4
            let usable = length - length % stride
            let typed = pointer.bindMemory(to: Float.self, capacity: usable / 4)
            let frames = usable / stride
            for frame in 0..<frames {
                let value = typed[frame * channels]
                minimum = min(minimum, value)
                maximum = max(maximum, value)
            }
        default:
            return nil // 其他位深/格式暂不支持（波形尽力而为副通道）
        }
        guard minimum <= maximum else { return nil }
        // 钳进归一化口径：minimum ∈ [-1, 0]、maximum ∈ [0, 1]（正半周样本 min 恒 0 起画）。
        return (max(min(minimum, 0), -1), min(max(maximum, 0), 1))
    }

    /// 波形采样（离线全曲一次）：AVAssetReader PCM 解码 → 按 bucketSeconds 聚合
    /// min/max → 桶数组。失败/无音轨 → 空数组（调用方显示空波形或占位）。
    /// 两遍法（2026-11-21）：解码器会合并出 8192 帧大包（PTS 步进 0.186s/包）——
    /// 一遍法按 PTS 打戳会把整包数据全落进第一个桶；先收包（PTS+时长+极值），再按
    /// 桶网格双指针扫掠聚合，包的时长跨越多少桶就喂多少桶。
    /// - parameter bucketSeconds: 每桶时长（秒）——采样一次按最细桶采（0.02s），
    ///   缩放时聚合，避免重复解码。
    static func sampleWaveform(sourceURL: URL, bucketSeconds: TimeInterval = 0.02) async -> [WaveformBucket] {
        guard bucketSeconds > 0 else { return [] }
        let asset = AVURLAsset(url: sourceURL)
        guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first else { return [] }
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        do {
            reader = try AVAssetReader(asset: asset)
            output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            output.alwaysCopiesSampleData = false
            reader.add(output)
        } catch {
            return []
        }
        guard reader.startReading() else { return [] }
        // 第一遍：收包（纯 copyNextSampleBuffer 驱动——macOS 上 reader.status 会提前翻
        // .completed，带状态门的循环被掐断只剩首包数据）。
        struct Packet {
            let start: TimeInterval
            let duration: TimeInterval
            let minimum: Float
            let maximum: Float
        }
        var packets: [Packet] = []
        while let sample = output.copyNextSampleBuffer() {
            let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            guard seconds.isFinite, seconds >= 0, CMSampleBufferIsValid(sample) else { continue }
            var duration = CMTimeGetSeconds(CMSampleBufferGetDuration(sample))
            if !(duration.isFinite) || duration <= 0 { duration = bucketSeconds }
            if let extremes = waveformExtremes(of: sample) {
                packets.append(Packet(
                    start: seconds, duration: duration,
                    minimum: extremes.minimum, maximum: extremes.maximum))
            }
        }
        guard let last = packets.last else { return [] }
        let bucketCount = max(Int(((last.start + last.duration) / bucketSeconds).rounded(.up)), 1)
        // 第二遍：桶网格 × 双指针扫掠（包按 PTS 升序——reader 产出序即时间序）。
        var buckets: [WaveformBucket] = []
        buckets.reserveCapacity(bucketCount)
        var packetIndex = 0
        for index in 0..<bucketCount {
            let start = TimeInterval(index) * bucketSeconds
            let end = start + bucketSeconds
            while packetIndex < packets.count,
                  packets[packetIndex].start + packets[packetIndex].duration <= start {
                packetIndex += 1 // 完全在本桶之前的包淘汰
            }
            var minimum = Float(1)
            var maximum = Float(-1)
            var scan = packetIndex
            while scan < packets.count, packets[scan].start < end {
                let packet = packets[scan]
                if packet.start + packet.duration > start { // 与本桶相交
                    minimum = min(minimum, packet.minimum)
                    maximum = max(maximum, packet.maximum)
                }
                scan += 1
            }
            if maximum >= minimum {
                buckets.append(WaveformBucket(start: start, minimum: minimum, maximum: maximum))
            } else {
                buckets.append(WaveformBucket(start: start, minimum: 0, maximum: 0)) // 空桶 = 静音
            }
        }
        reader.cancelReading()
        return buckets
    }

    // MARK: - R1 F2 有界看门狗（appenders 共用；timeout/poll 提参为无头钉测缝）

    /// 等输入受理（离线无丢帧轮询）：isReady 翻真即返回；取消感知、writer 失败即抛
    /// 类型化 `writerFailed`——不吞错误空转；isReady 长时间不复位（编码器停摆/
    /// macOS 27 跨轨饿死形态）超时转 `appendInputStalled`，不无限挂起
    /// （AssetWriterSession.finish 有界等待同纪律）。timeout/poll 提参（生产默认
    /// 30s / 5ms）供 headless 毫秒级档钉测。
    static func waitForInputReady(
        mediaType: String,
        isReady: () -> Bool,
        writerStatus: () -> AVAssetWriter.Status,
        writerError: () -> Error?,
        timeout: TimeInterval = 30,
        pollIntervalNanoseconds: UInt64 = 5_000_000
    ) async throws {
        var waited: TimeInterval = 0
        while !isReady() {
            if Task.isCancelled { throw CancellationError() }
            guard writerStatus() != .failed else {
                throw RenderError.writerFailed(status: writerStatus(), underlying: writerError())
            }
            guard waited < timeout else {
                throw RenderError.appendInputStalled(mediaType: mediaType)
            }
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
            waited += TimeInterval(pollIntervalNanoseconds) / 1_000_000_000
        }
    }

    // MARK: - 来源解析（多源拼接 Phase A-2）

    /// 来源解析结果：`sourceID → 可读 URL`（nil 键 = 隐式主源）。由模型侧解析书签后
    /// 传入渲染；池中某来源解析失败 → 该来源的片段在导出时跳过并记日志（不整次失败）。
    struct EditSourceResolution {
        /// 打开编辑器的那条录屏（`sourceID == nil` 的片段恒取它）。
        let mainURL: URL
        /// 媒体池来源（sourceID → security-scoped 可访问 URL）。
        let poolURLs: [String: URL]

        /// 片段来源 URL：nil → 主源；池 id 缺失 → nil（调用方按解析失败跳过）。
        func url(for sourceID: String?) -> URL? {
            guard let sourceID else { return mainURL }
            return poolURLs[sourceID]
        }
    }

    /// 单个来源的几何/轨道上下文（多源 Phase A-2）：逐片段 reader 按片段来源取用；
    /// preferredTransform 归位口径与单源既有实现逐项一致（本应用成片恒 identity）。
    private struct SourceContext {
        let sourceID: String?
        let url: URL
        let asset: AVURLAsset
        let duration: TimeInterval
        let videoTrack: AVAssetTrack
        let orientedSize: CGSize
        let orientedTransform: CGAffineTransform
        let audioTracks: [AVAssetTrack]
        let nominalFrameRate: Double
    }

    /// 多源 PCM 归一：首条可解码音轨的采样率/声道（各来源 reader 输出统一到该格式，
    /// 才能喂给同一个 AAC 写输入）。无可用音轨 → nil（沿用来源原格式）。
    private static func firstDecodableAudioFormat(
        contexts: [SourceContext]
    ) async -> (rate: Double, channels: Int)? {
        for context in contexts {
            for track in context.audioTracks {
                guard let descriptions = try? await track.load(.formatDescriptions),
                      let description = descriptions.first,
                      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                      asbd.mSampleRate > 0 else { continue }
                return (Double(asbd.mSampleRate), max(Int(asbd.mChannelsPerFrame), 1))
            }
        }
        return nil
    }

    /// 音轨 reader 输出设置（LPCM 16-bit 交错）。多源时追加采样率/声道让 reader 统一
    /// 重采样；单源（commonFormat nil）与既有设置逐位一致。
    private static func audioReaderSettings(
        commonFormat: (rate: Double, channels: Int)?
    ) -> [String: Any] {
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        if let commonFormat {
            settings[AVSampleRateKey] = commonFormat.rate
            settings[AVNumberOfChannelsKey] = commonFormat.channels
        }
        return settings
    }

    // MARK: - 渲染

    /// 录像 → 缩放/剪辑成片 MP4（剪辑 v2 片段流）。`segments`/`clips` 各先经 validate
    /// 规整；clips 空 = 全程恒等直通转码。
    /// **逐片段驱动（多源拼接 Phase A-2）**：按 `compositionPlacements` 顺序为每个片段
    /// 打开其来源（`sourceID` → `poolSourceURLs`；nil = 主源）的 `AVAssetReader`，读取
    /// `[sourceStart, sourceEnd)`；输出的 PTS = `outputStart + (源时间 − sourceStart)/speed`。
    /// 同一来源的连续片段复用 reader（源区间回跳/换源才重开）。来源解析失败（池 URL 缺失）
    /// 的片段跳过并记日志——其余片段正常导出、输出时间线前移。缩放段仍锚在**主源时间轴**
    ///（池来源片段不套主源缩放段——两套源时间轴不可混用）。含剪辑痕迹 → `_剪辑.mp4`，
    /// 否则 `_缩放.mp4`。画面变换逐帧取 `effectiveTransform(atOutputTime:)`
    ///（变换关键帧插值覆盖，无关键帧 = 静态原样）；`blendMode`（02.png 混合）走
    /// applyingFrameTransform 尾部分派（normal = 既有填黑合成不变）。
    /// 定格/倒放（02.png Task 7）：经 `synthesizedFramePlan` 铺成合成帧计划，渲染循环按
    /// 输出时刻穿插写入；generator **按片段来源**取帧（跨源合成段取对应来源 asset）。
    /// 含定格/倒放的文档音轨整条走离线渲染器（`renderPitchPreservedAudio` 逐来源打开
    /// AVAudioFile；定格段静音窗 + 倒放段反转音频消费同函数内落地——Task 8 / E 批 Task 6）。
    /// `destinationURL`（02.png Task 10c 导出片段）：nil → 既有命名分流逐位不变（含剪辑痕迹
    /// `_剪辑.mp4` / 纯缩放段 `_缩放.mp4`）；非 nil → 直接用该地址（调用方负责保证不冲突，
    /// 片段导出经 `clipDestinationURL` 取无冲突地址）——只换落盘位置，渲染语义不变。
    /// `sourceVolume`（Task 18b 原声音量接线）：0…1，构造有效文档时传入——两条音频路径按
    /// 各自既有机制消费（pitch 离线路径逐帧增益、reader PCM 路径 `scaledAudioSample` 逐包
    /// 缩放），默认 1 = 既有调用零改动，0 = 消除原声。
    /// `mediaSources` / `poolSourceURLs`（多源 Phase A-2）：媒体池用于 re-validate 不丢
    /// 带 sourceID 的片段；解析结果供逐片段打开来源。默认空 = 主源行为逐位不变。
    /// `context` 供 headless 测试注入软件渲染上下文。
    static func render(sourceURL: URL, segments: [ZoomSegment], clips: [EditClip]? = nil,
                       keyframes: [EditKeyframe] = [], transitions: [Int: EditTransition] = [:],
                       transform: EditTransform = .identity,
                       adjust: EditAdjust = .identity,
                       blendMode: EditBlendMode = .normal,
                       overlays: [EditOverlay] = [],
                       sourceVolume: Double = 1,
                       destinationURL: URL? = nil,
                       mediaSources: [EditMediaSource] = [],
                       poolSourceURLs: [String: URL] = [:],
                       options: ExportVideoOptions,
                       progress: @escaping (Double) -> Void,
                       context: CIContext = CIContext(options: [.useSoftwareRenderer: false])) async throws -> URL {
        let timeline = ZoomSegment.validate(segments)
        let resolution = EditSourceResolution(mainURL: sourceURL, poolURLs: poolSourceURLs)
        // clips nil = 未剪辑（全程直通，纯缩放渲染兼容）；[] = 无内容保留（全删 →
        // noRenderableSamples）；非空 = 片段流成品轨。
        // 多源（Phase A-2）：re-validate 必须携带 mediaSources——漏带会让带 sourceID 的
        // 片段被当悬空丢弃，多源导出直接为空。
        let validatedDocument = clips.map { request in
            EditDocument.validate(EditDocument(clips: request, zoomSegments: [],
                                               sourceVolume: sourceVolume, keyframes: keyframes,
                                               transitions: transitions, transform: transform,
                                               adjust: adjust, blendMode: blendMode,
                                               mediaSources: mediaSources))
        }
        let push = ExportCore.deduplicatedProgress(progress)

        // 主源存在性/时长（既有防线；输出画布在多源下取首个有效片段的来源）。
        let mainAsset = AVURLAsset(url: sourceURL)
        guard try await mainAsset.loadTracks(withMediaType: .video).first != nil else {
            throw ExportError.emptySource
        }
        let durationSeconds = CMTimeGetSeconds(try await mainAsset.load(.duration))
        guard durationSeconds.isFinite, durationSeconds > 0 else { throw ExportError.emptySource }

        let namingDocument = EditDocument(
            clips: validatedDocument?.clips ?? EditDocument.initial(duration: durationSeconds).clips,
            zoomSegments: [], sourceVolume: sourceVolume, keyframes: keyframes,
            transitions: validatedDocument?.transitions ?? [:], transform: transform,
            adjust: adjust, blendMode: blendMode, mediaSources: mediaSources)

        // MARK: 来源上下文（逐来源几何/轨道；解析失败 → nil，其片段跳过并记日志）

        var contextCache: [String?: SourceContext] = [:]
        var contextAttempted = Set<String?>()
        func loadSourceContext(_ sourceID: String?) async -> SourceContext? {
            if contextAttempted.contains(sourceID) { return contextCache[sourceID] }
            contextAttempted.insert(sourceID)
            guard let url = resolution.url(for: sourceID) else {
                NSLog("OfflineZoomRenderer: 来源解析失败，该来源片段跳过（%@）",
                      sourceID ?? "主源")
                return nil
            }
            let asset = AVURLAsset(url: url)
            guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first else {
                NSLog("OfflineZoomRenderer: 来源无视频轨，该来源片段跳过（%@）",
                      url.lastPathComponent)
                return nil
            }
            let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
            let preferredTransform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
            let orientedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
            let orientedSize = CGSize(
                width: abs(orientedRect.width), height: abs(orientedRect.height))
            guard orientedSize.width > 0, orientedSize.height > 0 else {
                NSLog("OfflineZoomRenderer: 来源可视尺寸无效，该来源片段跳过（%@）",
                      url.lastPathComponent)
                return nil
            }
            var orientedTransform = preferredTransform
            orientedTransform.tx -= orientedRect.minX
            orientedTransform.ty -= orientedRect.minY
            let assetDuration = CMTimeGetSeconds((try? await asset.load(.duration)) ?? .zero)
            let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            let nominal = (try? await videoTrack.load(.nominalFrameRate)) ?? 0
            let context = SourceContext(
                sourceID: sourceID, url: url, asset: asset,
                duration: assetDuration.isFinite ? assetDuration : 0,
                videoTrack: videoTrack, orientedSize: orientedSize,
                orientedTransform: orientedTransform, audioTracks: audioTracks,
                nominalFrameRate: Double(nominal))
            contextCache[sourceID] = context
            return context
        }

        // 未剪辑（clips nil）→ 主源全程单片段；显式 clips → 逐片段解析来源。
        let requestedDocument = validatedDocument
            ?? EditDocument.initial(duration: durationSeconds)

        var kept: [(placement: CompositionPlacement, context: SourceContext)] = []
        for placement in EditDocument.compositionPlacements(requestedDocument) {
            guard let context = await loadSourceContext(placement.sourceID) else {
                NSLog("OfflineZoomRenderer: 片段来源不可达，跳过（sourceID=%@，源 %.3f–%.3fs）",
                      placement.sourceID ?? "主源", placement.sourceStart, placement.sourceEnd)
                continue
            }
            kept.append((placement, context))
        }
        guard !kept.isEmpty else { throw RenderError.noRenderableSamples }

        // 有效片段 / 接缝映射：跳过片段后输出时间线前移（brief 测试 5）；两侧都存活
        // 且仍相邻的接缝保留其转场，其余丢弃。
        var effectiveClips: [EditClip] = []
        var effectiveTransitions: [Int: EditTransition] = [:]
        var newIndexByOld: [Int: Int] = [:]
        for (placement, _) in kept {
            newIndexByOld[placement.clipIndex] = effectiveClips.count
            effectiveClips.append(requestedDocument.clips[placement.clipIndex])
        }
        // 关键帧按跳过片段重映射（Important 1）：视频 effectiveTransform、PCM 音量增益、
        // 变调路径音量关键帧全部锚在有效输出时间轴，被跳过段之后的帧不得提前播放。
        let renderKeyframes = OfflineZoomRenderer.remappedKeyframes(
            keyframes,
            placements: EditDocument.compositionPlacements(requestedDocument),
            keptClipIndices: Set(kept.map { $0.placement.clipIndex }))
        for (seam, transition) in validatedDocument?.transitions ?? [:] {
            guard let leftNew = newIndexByOld[seam - 1],
                  let rightNew = newIndexByOld[seam], rightNew == leftNew + 1 else { continue }
            effectiveTransitions[rightNew] = transition
        }
        let renderDocument = EditDocument(
            clips: effectiveClips, zoomSegments: [], sourceVolume: sourceVolume,
            keyframes: renderKeyframes, transitions: effectiveTransitions, transform: transform,
            adjust: adjust, blendMode: blendMode, mediaSources: mediaSources)
        let placements = EditDocument.compositionPlacements(renderDocument)
        let outDuration = renderDocument.outputDuration

        // 输出画布：首片段来源可视尺寸（设计开放问题 1 定稿）；maxHeight 只降不升。
        let firstContext = kept[0].context
        let outputSize = ExportCore.scaledRenderSize(
            sourceSize: firstContext.orientedSize, maxHeight: options.maxHeight)
            ?? firstContext.orientedSize
        let outputWidth = Int(outputSize.width.rounded())
        let outputHeight = Int(outputSize.height.rounded())
        // 覆盖轨叠层（C-1 Task 4）：成品轴元素入渲染即 validate（空数组零开销）；帧级
        // 合成经 `overlayImage(at:)` 取当前活跃元素的画布帧——预览/导出同一渲染真源
        // `OverlayCanvasRenderer`，归一化左上原点翻转只在真源内写一次。
        let overlaysToRender = EditOverlay.validate(overlays, duration: outDuration)
        /// 帧级叠层帧（成品轴）：`outputTime` 活跃元素画到输出画布 → CIImage；
        /// 无活跃元素 → nil（调用方零开销跳过整帧合成）。
        func overlayImage(at outputTime: TimeInterval) -> CIImage? {
            guard !overlaysToRender.isEmpty,
                  let canvas = OverlayCanvasRenderer.cgImage(
                    for: overlaysToRender, at: outputTime,
                    canvasSize: CGSize(width: CGFloat(outputWidth), height: CGFloat(outputHeight)))
            else { return nil }
            return CIImage(cgImage: canvas)
        }
        func canvasScale(for context: SourceContext) -> CGAffineTransform {
            CGAffineTransform(
                scaleX: outputSize.width / context.orientedSize.width,
                y: outputSize.height / context.orientedSize.height)
        }
        // R2（2026-12-19 媒体池平权）：主源条目 id **集合**从来源解析结果按 **URL 身份**
        // 推导——resolveSourceURLs 对与 sourceURL 同文件的条目直供 item.url（身份直供）。
        // 同文件重复导入的每个条目 id 都算主源域（deferred 清理 #4：原「取首个」漏掉
        // 后续条目）；身份键全缺 → 回落 {nil}（legacy 单源调用口径不变）。
        let mainSourceIDs: Set<String?> = {
            let keys = poolSourceURLs.filter {
                $0.value.standardizedFileURL == sourceURL.standardizedFileURL }.map(\.key)
            return keys.isEmpty ? [nil] : Set(keys)
        }()
        let mainContext = mainSourceIDs.compactMap { contextCache[$0] }.first

        // 音轨路径裁决（既有语义 + 多源）：任一非合成片段速度 ≠ 1 → 整条走变调不变声
        // 离线渲染器；含定格/倒放同样走离线渲染器（reader PCM 包路径表达不了合成段，
        // 定格静音窗与倒放反转音频在离线渲染器内落地——E 批 Task 6）。无任何来源含音轨
        // → 纯视频。
        let anySourceHasAudio = kept.contains { !$0.context.audioTracks.isEmpty }
        let needsPitchPreservedAudio = anySourceHasAudio && placements.contains {
            abs($0.speed - 1) > 1e-6 || $0.isFrozen || $0.isReversed
        }
        let fadeSeconds: TimeInterval = 0.5

        // 多源 PCM 音轨归一：不同来源采样率/声道可能不同，逐片段 reader 的 PCM 输出须
        // 落到同一格式才能喂同一个 AAC 写输入。单源（无池来源片段）保持既有设置。
        let needsCommonAudioFormat = placements.contains { $0.sourceID != nil }
        let commonAudioFormat: (rate: Double, channels: Int)?
        if needsCommonAudioFormat {
            commonAudioFormat = await OfflineZoomRenderer.firstDecodableAudioFormat(
                contexts: kept.map(\.context))
        } else {
            commonAudioFormat = nil
        }

        // writer（不 claim；冲突惯例命名保证目标不存在）。输出地址：调用方显式指定
        //（Task 10c 导出片段，经 `clipDestinationURL` 取无冲突地址）→ 直接用；否则既有
        // 剪辑命名分流逐位不变（含剪辑痕迹 → `_剪辑`；纯缩放段 → 既有 `_缩放`）。
        let outputURL = destinationURL
            ?? (namingDocument.hasEdits(sourceDuration: durationSeconds)
                ? editedDestinationURL(for: sourceURL)
                : zoomedDestinationURL(for: sourceURL))
        let writer = try AVAssetWriter(url: outputURL, fileType: .mp4)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: options.codec.avCodecKey,
            AVVideoWidthKey: outputWidth,
            AVVideoHeightKey: outputHeight,
        ])
        videoInput.expectsMediaDataInRealTime = true // macOS 27 非实时档跨轨配速饿死坑（类注释）
        guard writer.canAdd(videoInput) else { throw RenderError.cannotAddVideoInput }
        writer.add(videoInput)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outputWidth,
                kCVPixelBufferHeightKey as String: outputHeight,
            ])

        push(0)

        /// 会话锚点 = 输出时间线 0（A-2 逐片段输出的 PTS 由片段落位直接给出，恒 ≥ 0；
        /// 病态负 PTS 由 append 兜底跳过）。
        let sessionAnchor: CMTime = .zero

        // MARK: 音频输入装配（AVAssetWriter 硬约束：startWriting 前）

        /// 由 PCM 格式描述建 AAC 写输入（两条音频路径共用——单一真源）。
        func makeAudioInput(from description: CMFormatDescription) -> AVAssetWriterInput? {
            guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
            else { return nil }
            let channels = Int(asbd.mChannelsPerFrame)
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: asbd.mSampleRate,
                    AVNumberOfChannelsKey: channels,
                    AVEncoderBitRateKey: channels >= 2 ? 128_000 : 96_000,
                    AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                ],
                sourceFormatHint: description)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
            return input
        }

        /// 片段的音轨 reader（独立于视频 reader；按来源 asset 打开，timeRange 精确到片段）。
        func makeAudioReader(
            context: SourceContext, sourceStart: TimeInterval, sourceEnd: TimeInterval
        ) throws -> (reader: AVAssetReader, output: AVAssetReaderAudioMixOutput) {
            let reader = try AVAssetReader(asset: context.asset)
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: sourceStart, preferredTimescale: 600),
                duration: CMTime(seconds: max(sourceEnd - sourceStart, 0),
                                 preferredTimescale: 600))
            let output = AVAssetReaderAudioMixOutput(
                audioTracks: context.audioTracks,
                audioSettings: OfflineZoomRenderer.audioReaderSettings(
                    commonFormat: commonAudioFormat))
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else {
                throw RenderError.readerFailed(status: reader.status, underlying: reader.error)
            }
            return (reader, output)
        }

        func firstAudioSample(
            from output: AVAssetReaderOutput, sourceStart: TimeInterval, sourceEnd: TimeInterval
        ) -> CMSampleBuffer? {
            while let sample = output.copyNextSampleBuffer() {
                let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                guard t.isFinite else { continue }
                if t < sourceStart - 1e-9 { continue }
                if t >= sourceEnd - 1e-9 { return nil }
                return sample
            }
            return nil
        }

        var audioInput: AVAssetWriterInput?
        /// 变调不变声渲染缓冲（待分包追加；nil = 走 reader PCM 路径）。
        var stretchAudioAppender: (samples: [Float], frames: Int, channels: Int,
                                   rate: Double, description: CMFormatDescription,
                                   appendedFrames: Int)?
        /// 预取的首个 PCM 音频样本 + 其 reader（主循环按片段下标复用，不重开）。
        var pendingAudio: (placementIndex: Int, reader: AVAssetReader,
                           output: AVAssetReaderAudioMixOutput, sample: CMSampleBuffer)?

        do {
            if needsPitchPreservedAudio {
                let stretched = try await OfflineZoomRenderer.renderPitchPreservedAudio(
                    sourceURL: sourceURL, clips: renderDocument.clips,
                    sourceVolume: renderDocument.sourceVolume,
                    fadeIn: fadeSeconds, fadeOut: fadeSeconds,
                    keyframes: renderDocument.keyframes,
                    blackGain: { renderDocument.blackTransitionGain(atOutputTime: $0) },
                    poolSourceURLs: poolSourceURLs)
                var asbd = AudioStreamBasicDescription(
                    mSampleRate: stretched.sampleRate, mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                    mBytesPerPacket: UInt32(stretched.channelCount * 4),
                    mFramesPerPacket: 1, mBytesPerFrame: UInt32(stretched.channelCount * 4),
                    mChannelsPerFrame: UInt32(stretched.channelCount),
                    mBitsPerChannel: 32, mReserved: 0)
                var descriptionOut: CMFormatDescription?
                let asbdStatus = CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                    magicCookieSize: 0, magicCookie: nil, extensions: nil,
                    formatDescriptionOut: &descriptionOut)
                guard asbdStatus == noErr, let audioDescription = descriptionOut,
                      let input = makeAudioInput(from: audioDescription) else {
                    throw RenderError.cannotAddAudioInput
                }
                audioInput = input
                stretchAudioAppender = (samples: stretched.samples, frames: stretched.frameCount,
                                        channels: stretched.channelCount,
                                        rate: stretched.sampleRate, description: audioDescription,
                                        appendedFrames: 0)
            } else if anySourceHasAudio {
                // 预取首个可解码 PCM 样本（跨来源扫描——输入格式/会话装配依赖它；
                // PCM 路径下不存在合成段，此处防御跳过）。
                for (index, placement) in placements.enumerated() {
                    guard !placement.isFrozen, !placement.isReversed,
                          let context = contextCache[placement.sourceID],
                          !context.audioTracks.isEmpty else { continue }
                    guard let made = try? makeAudioReader(
                        context: context, sourceStart: placement.sourceStart,
                        sourceEnd: placement.sourceEnd) else {
                        NSLog("OfflineZoomRenderer: 音轨 reader 打开失败，跳过该来源音轨（%@）",
                              context.url.lastPathComponent)
                        continue
                    }
                    if let first = firstAudioSample(
                        from: made.output, sourceStart: placement.sourceStart,
                        sourceEnd: placement.sourceEnd) {
                        pendingAudio = (index, made.reader, made.output, first)
                        break
                    }
                    made.reader.cancelReading()
                }
                if let first = pendingAudio?.sample {
                    guard let description = CMSampleBufferGetFormatDescription(first),
                          let input = makeAudioInput(from: description) else {
                        throw RenderError.cannotAddAudioInput
                    }
                    audioInput = input
                }
            }

            writer.startWriting()
            writer.startSession(atSourceTime: sessionAnchor)
        } catch {
            try? FileManager.default.removeItem(at: outputURL) // 装配失败不留残壳
            throw error
        }

        // MARK: 逐帧处理状态（闭包内嵌，共享 writer/时间线状态）

        /// 已写入视频帧数（R1 F3 零可解码视频帧防线）
        var appendedVideoFrames = 0
        /// fps 档丢帧的源时间 tick（同源 reader run 内有效；换 reader 重置）
        var lastKeptTick: Int?
        /// 当前视频 reader run（同源连续片段复用；源区间回跳/换源时重开）
        var activeReader: AVAssetReader?
        var activeOutput: AVAssetReaderTrackOutput?
        var activeContext: SourceContext?
        var activeSourceEnd: TimeInterval = 0
        var bufferedVideoSample: CMSampleBuffer?

        /// 逐来源图像 generator 缓存（合成帧 + 溶解对侧帧共用；按来源 asset 取帧）。
        var imageGenerators: [String?: AVAssetImageGenerator] = [:]
        func imageGenerator(for sourceID: String?) -> AVAssetImageGenerator? {
            if let cached = imageGenerators[sourceID] { return cached }
            guard let context = contextCache[sourceID] else { return nil }
            let generator = AVAssetImageGenerator(asset: context.asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = context.orientedSize
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 60)
            generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 60)
            imageGenerators[sourceID] = generator
            return generator
        }

        /// 输出像素缓冲（逐帧直建——离线非热路径，池化优化归真机验收注记）。
        func makeOutputBuffer() throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, outputWidth, outputHeight,
                kCVPixelFormatType_32BGRA, nil, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw RenderError.cannotCreateOutputBuffer
            }
            return buffer
        }

        /// 离线无丢帧：轮询到受理再追加（取消感知、writer 失败即抛——不吞错误空转）。
        func waitForReady(_ input: AVAssetWriterInput, mediaType: String) async throws {
            try await OfflineZoomRenderer.waitForInputReady(
                mediaType: mediaType,
                isReady: { input.isReadyForMoreMediaData },
                writerStatus: { writer.status },
                writerError: { writer.error })
        }

        /// 进度按**成品时间**推进（合成帧与 reader 帧统一口径）。
        func pushFrameProgress(_ outputSecond: Double?) {
            guard let second = outputSecond else { return }
            push(max(0, min(0.95, 0.95 * second / max(outDuration, 0.001))))
        }

        /// zoom 查表（reader 帧与合成帧**同一函数**）：zoom 段锚定**主源时间轴**——
        /// 池来源片段不套主源缩放段（两套源时间轴不可混用；A-2 范围口径）。
        func zoomTransform(atSourceTime t: Double, sourceID: String?) -> CGAffineTransform? {
            guard mainSourceIDs.contains(sourceID), let mainContext else { return nil }
            return timeline.first(where: { $0.start <= t && t < $0.end }).flatMap { segment in
                ZoomTransforms.contentTransform(
                    center: segment.center,
                    level: CGFloat(segment.level),
                    progress: zoomProgress(for: segment, at: t),
                    in: CGRect(origin: .zero, size: mainContext.orientedSize))
            }
        }

        // 转场窗口（成品时间轴；有效片段/接缝）
        let transitionWindows = OfflineZoomRenderer.transitionWindows(
            clips: renderDocument.clips, transitions: renderDocument.transitions)

        // 合成帧计划（定格/倒放）：fps 取导出档位，nil/≤0 沿用首片段来源帧率（回退 30）。
        let sourceFPS: Double = {
            let nominal = firstContext.nominalFrameRate
            return nominal.isFinite && nominal > 0 ? Double(nominal) : 30
        }()
        let synthesizedFPS = options.fps.flatMap { $0 > 0 ? Double($0) : nil } ?? sourceFPS
        let synthPlan = OfflineZoomRenderer.synthesizedFramePlan(
            clips: renderDocument.clips, framesPerSecond: synthesizedFPS)
        /// 计划游标（已写入帧数——计划按输出时刻升序，只前进）
        var synthCursor = 0
        /// 当前计划帧所属片段游标（输出时刻升序）
        var synthPlacementCursor = 0

        /// 冲刷合成帧：把计划中 `outputTime < beforeOutput` 的尚未写入帧按输出时刻升序
        /// 经**该片段来源**的 generator 取帧 → 输出像素缓冲（zoom/画面变换/混合/调整与
        /// reader 帧同一套函数）→ adaptor 追加。取帧失败跳过该帧（不中断整片导出）。
        func flushSynthFrames(before beforeOutput: TimeInterval) async throws {
            guard !synthPlan.isEmpty else { return }
            while synthCursor < synthPlan.count,
                  synthPlan[synthCursor].outputTime < beforeOutput {
                let frame = synthPlan[synthCursor]
                synthCursor += 1
                while synthPlacementCursor + 1 < placements.count,
                      placements[synthPlacementCursor + 1].outputStart
                        <= frame.outputTime + 1e-9 {
                    synthPlacementCursor += 1
                }
                guard placements.indices.contains(synthPlacementCursor) else { continue }
                let placement = placements[synthPlacementCursor]
                guard placement.isFrozen || placement.isReversed,
                      let sourceContext = contextCache[placement.sourceID],
                      let generator = imageGenerator(for: placement.sourceID),
                      let cgImage = try? await generator.image(
                        at: CMTime(seconds: frame.sourceTime, preferredTimescale: 600)).image
                else { continue }
                var image = CIImage(cgImage: cgImage)
                // 归位到该来源可视尺寸：generator（appliesPreferredTrackTransform）已施加
                // preferredTransform 旋转——此处只做平移到原点补偿；maximumSize 对奇数宽
                // 会向下取整 → 等比放大到 ≥ 可视尺寸后裁到画布。随后与 reader 帧同序叠
                // zoom（主源）与 canvasScale 到输出尺寸。
                let width = image.extent.width
                let height = image.extent.height
                if width > 0, height > 0,
                   width < sourceContext.orientedSize.width
                    || height < sourceContext.orientedSize.height {
                    let fit = max(sourceContext.orientedSize.width / width,
                                  sourceContext.orientedSize.height / height)
                    image = image.transformed(by: CGAffineTransform(scaleX: fit, y: fit))
                }
                if image.extent.origin != .zero {
                    image = image.transformed(by: CGAffineTransform(
                        translationX: -image.extent.origin.x, y: -image.extent.origin.y))
                }
                image = image.cropped(
                    to: CGRect(origin: .zero, size: sourceContext.orientedSize))
                image = image.transformed(by: zoomTransform(
                    atSourceTime: frame.sourceTime, sourceID: placement.sourceID) ?? .identity)
                image = image.transformed(by: canvasScale(for: sourceContext))
                let frameTransform = renderDocument.effectiveTransform(atOutputTime: frame.outputTime)
                if !frameTransform.isIdentity || blendMode != .normal {
                    image = OfflineZoomRenderer.applyingFrameTransform(
                        image, transform: frameTransform, blend: blendMode)
                }
                if !renderDocument.adjust.isIdentity {
                    image = OfflineZoomRenderer.applyingAdjust(
                        image, adjust: renderDocument.adjust)
                }
                if let overlay = overlayImage(at: frame.outputTime) {
                    image = overlay.composited(over: image) // 叠层压在合成静帧上（预览层级一致）
                }
                let rendered = try makeOutputBuffer()
                context.render(image, to: rendered)
                let outPTS = CMTime(seconds: frame.outputTime, preferredTimescale: 60000)
                guard CMTimeCompare(outPTS, sessionAnchor) >= 0 else { continue }
                try await waitForReady(videoInput, mediaType: "视频")
                guard adaptor.append(rendered, withPresentationTime: outPTS) else {
                    throw RenderError.appendFailedVideo(underlying: writer.error)
                }
                appendedVideoFrames += 1
                pushFrameProgress(frame.outputTime)
            }
        }

        /// 单个 reader 视频帧：输出 PTS = 片段落位 + (源时间 − 源入点)/速度；效果链
        /// （oriented 补偿 → zoom（主源）→ canvasScale → 画面变换/混合 → 调整 → 转场）
        /// 与既有单源实现同一套函数。
        func appendVideoFrame(
            _ sample: CMSampleBuffer, sourceTime t: Double,
            placement: CompositionPlacement, sourceContext: SourceContext
        ) async throws {
            guard let sourceBuffer = CMSampleBufferGetImageBuffer(sample) else { return }
            let outSeconds = placement.outputStart + (t - placement.sourceStart) / placement.speed
            // fps 档（nil/≤0 = 沿用源全帧）：按**源时间轴**等隔丢帧——同一 tick 只保首帧。
            if let fps = options.fps, fps > 0 {
                let tick = Int((t * Double(fps)).rounded(.down))
                if tick == lastKeptTick {
                    pushFrameProgress(outSeconds)
                    return
                }
                lastKeptTick = tick
            }
            let total = sourceContext.orientedTransform
                .concatenating(zoomTransform(
                    atSourceTime: t, sourceID: placement.sourceID) ?? .identity)
                .concatenating(canvasScale(for: sourceContext))
            let frameTransform = renderDocument.effectiveTransform(atOutputTime: outSeconds)
            let hasFrameTransform = !frameTransform.isIdentity
            let adjustValue = renderDocument.adjust
            let hasAdjust = !adjustValue.isIdentity
            var outputBuffer: CVPixelBuffer
            if total == .identity && !hasFrameTransform && !hasAdjust && blendMode == .normal
                && overlaysToRender.isEmpty {
                outputBuffer = sourceBuffer // 无缩放/变换/混合/叠层且画布同尺寸：零渲染直通（Review Focus 1：有叠层强制走渲染支）
            } else {
                var image = CIImage(cvPixelBuffer: sourceBuffer).transformed(by: total)
                if hasFrameTransform || blendMode != .normal {
                    image = OfflineZoomRenderer.applyingFrameTransform(
                        image, transform: frameTransform, blend: blendMode)
                }
                if hasAdjust {
                    image = OfflineZoomRenderer.applyingAdjust(image, adjust: adjustValue)
                }
                if let overlay = overlayImage(at: outSeconds) {
                    image = overlay.composited(over: image) // 叠层压在效果链之上（预览层级一致）
                }
                let rendered = try makeOutputBuffer()
                context.render(image, to: rendered)
                outputBuffer = rendered
            }
            // 转场合成：窗口内二次渲染——黑场乘增益 / 溶解混**对侧片段来源**的帧
            //（跨源接缝同样支持；对侧 generator 按对侧 clip.sourceID 取）。
            if let window = transitionWindows.first(where: {
                outSeconds >= $0.start && outSeconds < $0.end
            }) {
                let progress = (outSeconds - window.start) / max(window.end - window.start, 1e-9)
                let baseImage = CIImage(cvPixelBuffer: outputBuffer)
                var composed: CIImage?
                switch window.kind {
                case .black:
                    let factor = abs(progress - 0.5) * 2 // 中点 0 全黑、两端 1
                    composed = baseImage.applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: CGFloat(factor), y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 0, y: CGFloat(factor), z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(factor), w: 0),
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    ])
                case .crossfade:
                    let otherIndex = outSeconds < window.boundary
                        ? window.seam : window.seam - 1
                    if renderDocument.clips.indices.contains(otherIndex) {
                        let otherClip = renderDocument.clips[otherIndex]
                        if let otherSource = OfflineZoomRenderer.crossfadeOtherSourceTime(
                            t: outSeconds, window: window, clips: renderDocument.clips),
                           let otherContext = contextCache[otherClip.sourceID],
                           let generator = imageGenerator(for: otherClip.sourceID),
                           let otherCG = try? await generator.image(
                            at: CMTime(seconds: otherSource, preferredTimescale: 600)).image {
                            // 对侧帧按**其来源**的几何归一到输出画布（Important 2）：
                            // generator 已施 preferredTransform → 平移到原点 → 等比放大到
                            // ≥ 该来源可视尺寸后裁到它 → zoom（主源）→ 该来源 canvasScale。
                            // 与合成帧/基准帧同一几何口径；池来源宽高比与首来源不同时也不会
                            // 因「只按基准宽度等比缩放」而错位。
                            var other = CIImage(cgImage: otherCG)
                            let width = other.extent.width
                            let height = other.extent.height
                            if width > 0, height > 0,
                               width < otherContext.orientedSize.width
                                || height < otherContext.orientedSize.height {
                                let fit = max(otherContext.orientedSize.width / width,
                                              otherContext.orientedSize.height / height)
                                other = other.transformed(
                                    by: CGAffineTransform(scaleX: fit, y: fit))
                            }
                            if other.extent.origin != .zero {
                                other = other.transformed(by: CGAffineTransform(
                                    translationX: -other.extent.origin.x,
                                    y: -other.extent.origin.y))
                            }
                            other = other.cropped(
                                to: CGRect(origin: .zero, size: otherContext.orientedSize))
                            other = other.transformed(by: zoomTransform(
                                atSourceTime: otherSource,
                                sourceID: otherClip.sourceID) ?? .identity)
                            other = other.transformed(by: canvasScale(for: otherContext))
                            let half = window.boundary
                            // 前半：main=A → target=B（time=progress）；后半：main=B → target=A
                            //（time=1−progress）——中点两侧皆 50/50 连续。
                            let linear = outSeconds < half ? progress : 1 - progress
                            let eased = linear * linear * (3 - 2 * linear) // smoothstep
                            composed = baseImage.applyingFilter("CIDissolveTransition", parameters: [
                                "inputTargetImage": other.clampedToExtent(),
                                "inputTime": eased,
                            ])
                        }
                    }
                }
                if let composed {
                    let rendered = try makeOutputBuffer()
                    var finalImage = hasAdjust
                        ? OfflineZoomRenderer.applyingAdjust(composed, adjust: adjustValue)
                        : composed
                    if let overlay = overlayImage(at: outSeconds) {
                        finalImage = overlay.composited(over: finalImage) // 叠层压在黑场/溶解/调整之上（预览层级一致）
                    }
                    context.render(finalImage, to: rendered)
                    outputBuffer = rendered
                }
            }
            // 写入本 reader 帧前先冲刷早于它的合成帧（保证成品 PTS 单调递增）
            try await flushSynthFrames(before: outSeconds)
            let outPTS = CMTime(seconds: outSeconds, preferredTimescale: 60000)
            guard CMTimeCompare(outPTS, sessionAnchor) >= 0 else { return }
            try await waitForReady(videoInput, mediaType: "视频")
            guard adaptor.append(outputBuffer, withPresentationTime: outPTS) else {
                throw RenderError.appendFailedVideo(underlying: writer.error)
            }
            appendedVideoFrames += 1
            pushFrameProgress(outSeconds)
        }

        /// 关闭当前视频 reader run（失败态先留证据再由调用方统一抛出）。
        func closeActiveReader() {
            activeReader?.cancelReading()
            activeReader = nil
            activeOutput = nil
            activeContext = nil
            bufferedVideoSample = nil
        }

        do {
            // MARK: 视频：按 compositionPlacements 顺序逐片段推进
            for placement in placements {
                if Task.isCancelled {
                    closeActiveReader()
                    throw CancellationError()
                }
                if placement.isFrozen || placement.isReversed {
                    // 合成段（定格/倒放）不读源：按输出时刻补齐该段计划帧。
                    try await flushSynthFrames(
                        before: placement.outputStart + placement.outputDuration)
                    continue
                }
                guard let context = contextCache[placement.sourceID] else { continue }
                // 同源连续片段复用 reader（同源不重开）；源区间回跳或大间隔 → 新 reader
                // 重定位（间隙 > 2s 时复用 reader 会线性解码跳帧，改由 timeRange seek）。
                let gap = placement.sourceStart - activeSourceEnd
                let canReuse = activeReader != nil
                    && activeContext?.sourceID == placement.sourceID
                    && gap >= -1e-9 && gap <= 2.0
                if !canReuse {
                    closeActiveReader()
                    let reader = try AVAssetReader(asset: context.asset)
                    let remaining = max(context.duration - placement.sourceStart, 0.001)
                    reader.timeRange = CMTimeRange(
                        start: CMTime(seconds: placement.sourceStart, preferredTimescale: 600),
                        duration: CMTime(seconds: remaining, preferredTimescale: 600))
                    let output = AVAssetReaderTrackOutput(
                        track: context.videoTrack,
                        outputSettings: [
                            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                        ])
                    output.alwaysCopiesSampleData = false
                    reader.add(output)
                    guard reader.startReading() else {
                        throw RenderError.readerFailed(
                            status: reader.status, underlying: reader.error)
                    }
                    activeReader = reader
                    activeOutput = output
                    activeContext = context
                    lastKeptTick = nil
                }
                guard let output = activeOutput else { continue }
                while true {
                    if Task.isCancelled {
                        closeActiveReader()
                        throw CancellationError()
                    }
                    let sample: CMSampleBuffer?
                    if let buffered = bufferedVideoSample {
                        sample = buffered
                        bufferedVideoSample = nil
                    } else {
                        sample = output.copyNextSampleBuffer()
                    }
                    guard let sample else { break }
                    let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                    guard t.isFinite else { continue }
                    if t < placement.sourceStart - 1e-9 { continue }
                    if t >= placement.sourceEnd - 1e-9 {
                        bufferedVideoSample = sample
                        break
                    }
                    try await appendVideoFrame(
                        sample, sourceTime: t, placement: placement,
                        sourceContext: context)
                }
                activeSourceEnd = placement.sourceEnd
                if let reader = activeReader, reader.status == .failed {
                    let status = reader.status
                    let error = reader.error
                    closeActiveReader()
                    throw RenderError.readerFailed(status: status, underlying: error)
                }
            }
            // 收尾：尾段剩余合成帧（其后已无 reader 帧触发插入点）
            try await flushSynthFrames(before: .infinity)
            if let reader = activeReader, reader.status == .failed {
                let status = reader.status
                let error = reader.error
                closeActiveReader()
                throw RenderError.readerFailed(status: status, underlying: error)
            }
            closeActiveReader()

            // MARK: 音轨
            if let appender = stretchAudioAppender, let audioInput {
                // 变调不变声音轨分包追加（视频流结束后统一写；锚点 0 起 PTS 连续递进）
                let chunkFrames = 4096
                var appended = 0
                while appended < appender.frames {
                    let count = min(chunkFrames, appender.frames - appended)
                    let pts = CMTime(value: CMTimeValue(appended),
                                     timescale: CMTimeScale(appender.rate))
                    guard let packet = OfflineZoomRenderer.interleavedFloatSample(
                        samples: appender.samples, chunkStartFrame: appended, chunkFrames: count,
                        channelCount: appender.channels, sampleRate: appender.rate,
                        description: appender.description, pts: pts) else {
                        throw RenderError.appendFailedAudio(underlying: nil)
                    }
                    try await waitForReady(audioInput, mediaType: "音频")
                    guard audioInput.append(packet) else {
                        throw RenderError.appendFailedAudio(underlying: writer.error)
                    }
                    appended += count
                }
            } else if let audioInput {
                // PCM 路径：按片段逐一读取**其来源**音轨，掺入输出时间轴（速度换算同视频）。
                // PCM 路径下无合成段（有则整条已走变调离线路径）；无音轨来源留空档。
                for (index, placement) in placements.enumerated() {
                    if Task.isCancelled { throw CancellationError() }
                    guard !placement.isFrozen, !placement.isReversed,
                          let context = contextCache[placement.sourceID],
                          !context.audioTracks.isEmpty else { continue }
                    let reader: AVAssetReader
                    let output: AVAssetReaderAudioMixOutput
                    var firstSample: CMSampleBuffer?
                    if let pending = pendingAudio, pending.placementIndex == index {
                        reader = pending.reader
                        output = pending.output
                        firstSample = pending.sample
                        pendingAudio = nil
                    } else {
                        guard let made = try? makeAudioReader(
                            context: context, sourceStart: placement.sourceStart,
                            sourceEnd: placement.sourceEnd) else {
                            NSLog("OfflineZoomRenderer: 音轨 reader 打开失败，跳过该片段音轨（%@）",
                                  context.url.lastPathComponent)
                            continue
                        }
                        reader = made.reader
                        output = made.output
                    }
                    defer { reader.cancelReading() }
                    var sample = firstSample
                    while true {
                        if Task.isCancelled { throw CancellationError() }
                        let current: CMSampleBuffer?
                        if let held = sample {
                            current = held
                            sample = nil
                        } else {
                            current = output.copyNextSampleBuffer()
                        }
                        guard let current else { break }
                        let t = CMTimeGetSeconds(
                            CMSampleBufferGetPresentationTimeStamp(current))
                        guard t.isFinite else { continue }
                        if t < placement.sourceStart - 1e-9 { continue }
                        if t >= placement.sourceEnd - 1e-9 { break }
                        let outSeconds = placement.outputStart
                            + (t - placement.sourceStart) / placement.speed
                        let outPTS = CMTime(seconds: outSeconds, preferredTimescale: 60000)
                        guard CMTimeCompare(outPTS, sessionAnchor) >= 0 else { continue }
                        try await waitForReady(audioInput, mediaType: "音频")
                        // 关键帧插值优先，回退自动淡入淡出（包中点粒度 ≈23ms 不可感知）
                        var gain = Float(renderDocument.sourceVolume)
                        gain *= Float(renderDocument.sourceGain(
                            atOutputTime: outSeconds
                                + CMTimeGetSeconds(CMSampleBufferGetDuration(current)) / 2,
                            fadeSeconds: fadeSeconds))
                        gain *= Float(renderDocument.blackTransitionGain(
                            atOutputTime: outSeconds))
                        var outgoing = current
                        if abs(placement.speed - 1) > 1e-6,
                           let resampled = OfflineZoomRenderer.resampledAudioSample(
                            current, speed: placement.speed, outputPTS: outPTS) {
                            outgoing = resampled
                        }
                        if abs(gain - 1) > 1e-4,
                           let scaled = OfflineZoomRenderer.scaledAudioSample(
                            outgoing, volume: gain) {
                            outgoing = scaled
                        }
                        guard let remapped = OfflineZoomRenderer.sampleBuffer(
                            outgoing, withPresentationTime: outPTS) else {
                            throw RenderError.appendFailedAudio(underlying: writer.error)
                        }
                        guard audioInput.append(remapped) else {
                            throw RenderError.appendFailedAudio(underlying: writer.error)
                        }
                    }
                    if reader.status == .failed {
                        throw RenderError.readerFailed(
                            status: reader.status, underlying: reader.error)
                    }
                }
            }
        } catch {
            closeActiveReader()
            try? FileManager.default.removeItem(at: outputURL) // 不留半截成片
            throw error
        }

        guard appendedVideoFrames > 0 else {
            // 零可解码视频帧防线（R1 F3）：视频轨在但一帧都解不出——不产出无视频的
            // 半残成片。
            try? FileManager.default.removeItem(at: outputURL)
            throw RenderError.noRenderableSamples
        }

        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: outputURL)
            throw RenderError.writerFailed(status: writer.status, underlying: writer.error)
        }
        push(1.0)
        return outputURL
    }
}
