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

    /// 离线抽帧：[0, duration) 按 interval 网格逐时间点抽帧（±半间隔容差换速度）。
    /// 失败/无视频轨 → nil。逐张生成（调用方后台任务驱动；渐进上屏由调用方裁夺）。
    static func sampleFilmstrip(sourceURL: URL, interval: TimeInterval,
                                maxSize: CGSize) async -> Filmstrip? {
        guard interval.isFinite, interval > 0 else { return nil }
        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
        _ = videoTrack // 抽帧经 generator（track 存在性闸）
        let durationSeconds = (try? await asset.load(.duration).seconds) ?? 0
        guard durationSeconds.isFinite, durationSeconds > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maxSize
        let tolerance = CMTime(seconds: interval / 2, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var images: [TimeInterval: CGImage] = [:]
        var time: TimeInterval = 0
        while time < durationSeconds {
            if let result = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)) {
                images[time] = result.image
            }
            time += interval
        }
        return images.isEmpty ? nil : Filmstrip(interval: interval, images: images)
    }

    /// 变调不变声音频离线渲染（批次 4c）：AVAudioEngine manual rendering +
    /// AVAudioUnitTimePitch——各 clip 段按其速度经 timePitch 播放（音高保持），
    /// 顺序渲染拼接成整条成片音轨。返回交错 float32（L R L R…）@ targetRate 双声道。
    /// 失败抛错（调用方回退线性重采样路径）。
    /// 静音窗口（02png Task 8）：定格/倒放段追加 `displayDuration × targetRate` 帧**零**
    ///（音频倒放静音为设计既定；与 `EditDocument.mutedOutputWindows` 同口径）——逐段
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
        blackGain: @escaping (TimeInterval) -> Double = { _ in 1 }
    ) async throws -> PitchPreservedAudio {
        guard !clips.isEmpty else { throw RenderError.noRenderableSamples }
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
        let file = try AVAudioFile(forReading: sourceURL)
        let fileFrames = AVAudioFrameCount(file.length)
        let fileRate = file.processingFormat.sampleRate
        let fileChannels = max(Int(file.processingFormat.channelCount), 1)
        var output: [Float] = []
        output.reserveCapacity(Int((CMTimeGetSeconds(try await AVURLAsset(url: sourceURL).load(.duration)) * targetRate).rounded(.up)) * 2)
        try player.play()
        for clip in clips {
            // 定格/倒放段：音频静音（Task 8）——追加 displayDuration × targetRate 帧零，
            // 不排任何源段。**须先于下方 `clipSourceFrames > 0.05` 早退**：frozen 段源长
            // 为 0，若落到该 guard 会被整段跳过 → 不产出样本 → 音轨塌缩（成片短于视频）。
            // 逐段 `.rounded(.up)` 与正常段 expectedOutputFrames 同口径（勿改全局一次取整）。
            if clip.frozenDuration != nil || clip.reversed {
                guard clip.displayDuration.isFinite, clip.displayDuration > 0 else { continue }
                let silenceFrames = Int((clip.displayDuration * targetRate).rounded(.up))
                output.append(contentsOf: [Float](repeating: 0, count: silenceFrames * 2))
                continue
            }
            let clipSourceFrames = clip.sourceEnd - clip.sourceStart
            guard clipSourceFrames > 0.05 else { continue }
            let startFrame = AVAudioFramePosition(max(clip.sourceStart, 0) * fileRate)
            let frameCount = AVAudioFrameCount(min(clipSourceFrames * fileRate, Double(fileFrames) - Double(startFrame)))
            guard frameCount > 0 else { continue }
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

    // MARK: - 渲染

    /// 录像 → 缩放/剪辑成片 MP4（剪辑 v2 片段流）。`segments`/`clips` 各先经 validate
    /// 规整；clips 空 = 全程恒等直通转码。折叠语义：clips 定义成品轨——源帧 PTS t 经
    /// `EditDocument.outputTime(t)` 映射（裁掉区间 nil = 跳帧；速度 ≠ 1 由映射折算），
    /// 缩放段照常在源时间轴上查找变换（映射不动源坐标语义）。含剪辑痕迹 → 输出命名
    /// `_剪辑.mp4`，否则 `_缩放.mp4`。画面变换逐帧取 `effectiveTransform(atOutputTime:)`
    ///（变换关键帧插值覆盖，无关键帧 = 静态原样）；`blendMode`（02.png 混合）走
    /// applyingFrameTransform 尾部分派（normal = 既有填黑合成不变）。
    /// 定格/倒放（02.png Task 7）：reader 顺序读不到逆序帧、也读不到定格段——两者经
    /// `synthesizedFramePlan` 按源帧率铺成合成帧计划，渲染循环在每个将写入的 reader 帧前
    /// 与 reader 耗尽后 `flushSynthFrames` 穿插写入（generator 取源帧 → 同一 CI 变换/混合/
    /// 调整链 → adaptor）；倒放段的 reader 样本由 `isSynthesizedSourceTime` 丢弃闸拦下
    ///（否则降序 PTS 喂 writer 会失败/花屏——本任务正确性核心）。含定格/倒放的文档音轨
    /// 整条走离线渲染器（定格/倒放段静音窗口由 `renderPitchPreservedAudio` 内落地，Task 8）；
    /// 无定格/倒放时计划为空、渲染路径零变化。
    /// `destinationURL`（02.png Task 10c 导出片段）：nil → 既有命名分流逐位不变（含剪辑痕迹
    /// `_剪辑.mp4` / 纯缩放段 `_缩放.mp4`）；非 nil → 直接用该地址（调用方负责保证不冲突，
    /// 片段导出经 `clipDestinationURL` 取无冲突地址）——只换落盘位置，渲染语义不变。
    /// `sourceVolume`（Task 18b 原声音量接线）：0…1，构造 `editDocument` 时传入——两条音频
    /// 路径按各自既有机制消费（pitch 离线路径逐帧增益、reader PCM 路径 `scaledAudioSample`
    /// 逐包缩放），默认 1 = 既有调用零改动，0 = 消除原声。
    /// `context` 供 headless 测试注入软件渲染上下文。
    static func render(sourceURL: URL, segments: [ZoomSegment], clips: [EditClip]? = nil,
                       keyframes: [EditKeyframe] = [], transitions: [Int: EditTransition] = [:],
                       transform: EditTransform = .identity,
                       adjust: EditAdjust = .identity,
                       blendMode: EditBlendMode = .normal,
                       sourceVolume: Double = 1,
                       destinationURL: URL? = nil,
                       mediaSources: [EditMediaSource] = [],
                       poolSourceURLs: [String: URL] = [:],
                       options: ExportVideoOptions,
                       progress: @escaping (Double) -> Void,
                       context: CIContext = CIContext(options: [.useSoftwareRenderer: false])) async throws -> URL {
        let timeline = ZoomSegment.validate(segments)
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
        let validatedClips = validatedDocument?.clips
        let validatedTransitions = validatedDocument?.transitions ?? [:]
        let push = ExportCore.deduplicatedProgress(progress)
        let asset = AVURLAsset(url: sourceURL)

        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.emptySource
        }
        let durationSeconds = CMTimeGetSeconds(try await asset.load(.duration))
        guard durationSeconds.isFinite, durationSeconds > 0 else { throw ExportError.emptySource }
        let editDocument = EditDocument(
            clips: validatedClips ?? EditDocument.initial(duration: durationSeconds).clips,
            zoomSegments: [], sourceVolume: sourceVolume, keyframes: keyframes,
            transitions: validatedTransitions, transform: transform, adjust: adjust,
            blendMode: blendMode, mediaSources: mediaSources)

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        // 输出画布：源可视尺寸（preferredTransform 归位后）为准；maxHeight 只降不升
        //（ExportCore.scaledRenderSize 同一缩放真源，宽取偶）。旋转归位做平移补偿
        //（本应用成片恒 identity——ScreenCaptureKit/AVCaptureSession 出帧即横正向；
        // 归位链为外部文件兜底）。
        let orientedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let orientedSize = CGSize(width: abs(orientedRect.width), height: abs(orientedRect.height))
        let outputSize = ExportCore.scaledRenderSize(
            sourceSize: orientedSize, maxHeight: options.maxHeight) ?? orientedSize
        var orientedTransform = preferredTransform
        orientedTransform.tx -= orientedRect.minX
        orientedTransform.ty -= orientedRect.minY
        let canvasScale = CGAffineTransform(
            scaleX: outputSize.width / orientedSize.width,
            y: outputSize.height / orientedSize.height)
        let outputWidth = Int(outputSize.width.rounded())
        let outputHeight = Int(outputSize.height.rounded())

        // 音轨路径裁决（批次 4c）：任一 clip 速度 ≠ 1 → 整条音轨走变调不变声离线渲染
        //（AVAudioUnitTimePitch，音高保持）；否则沿用 reader PCM 包路径（原速透传）。
        // 含定格/倒放的文档同样整条走离线渲染器（Task 7）：reader 包路径按源 PTS 线性
        // 透传，无法表达倒放段的输出镜像；定格/倒放段静音窗口在离线渲染器内落地
        //（renderPitchPreservedAudio 追加零帧，Task 8——与 mutedOutputWindows 同口径）。
        // 无音轨（纯视频录制：系统声关闭 + 麦克风关闭/混音失败的「仅视频轨」形态）→
        // 完全不进离线音频渲染器（评审 I3：`AVAudioFile(forReading:)` 对无音轨源抛错，
        // 定格/倒放/变速按钮在纯视频源上 100% 导出失败）。视频侧时序不受影响。
        let needsPitchPreservedAudio = !audioTracks.isEmpty && editDocument.clips.contains {
            abs($0.speed - 1) > 1e-6 || $0.frozenDuration != nil || $0.reversed
        }
        let fadeSeconds: TimeInterval = 0.5

        // reader：视频 BGRA 像素缓冲；音轨 PCM 解码（AAC 重编码的源口径）
        let reader = try AVAssetReader(asset: asset)
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)
        var audioOutput: AVAssetReaderAudioMixOutput?
        if let audioTrack = audioTracks.first, !needsPitchPreservedAudio {
            let output = AVAssetReaderAudioMixOutput(audioTracks: [audioTrack], audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            reader.add(output)
            audioOutput = output
        }

        // writer（不 claim；冲突惯例命名保证目标不存在）。输出地址：调用方显式指定
        //（Task 10c 导出片段，经 `clipDestinationURL` 取无冲突地址）→ 直接用；否则既有
        // 剪辑命名分流逐位不变（含剪辑痕迹 → `_剪辑`；纯缩放段 → 既有 `_缩放`）。
        let outputURL = destinationURL
            ?? (editDocument.hasEdits(sourceDuration: durationSeconds)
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

        // 音频输入须在 startWriting 前装配（AVAssetWriter 硬约束）——首个 PCM 样本
        // 在 reader.startReading 后拉取取解码格式建 AAC 输入（copyNextSampleBuffer
        // 须待 reader 进入 reading；该样本暂存）。视频首样本同步装配期拉取：会话锚点
        // 须取**双轨最小首 PTS**（R1 F1——见类注释）。音轨存在但零样本时 audioInput
        // 保持 nil：音轨侧拉到 nil 即收尾，按纯视频装配。
        var audioInput: AVAssetWriterInput?
        /// 变调不变声渲染缓冲（待分包追加；nil = 走 reader 包路径）。
        var stretchAudioAppender: (samples: [Float], frames: Int, channels: Int,
                                   rate: Double, description: CMFormatDescription, appendedFrames: Int)?
        var pendingVideoSample: CMSampleBuffer?
        var pendingAudioSample: CMSampleBuffer?
        /// 会话锚点（双轨最小首 PTS——**折叠后**口径；appenders 据此兜底跳过早于锚点的
        /// 病态样本）
        var sessionAnchor: CMTime = .invalid
        /// 已写入视频帧数（R1 F3 零可解码视频帧防线）
        var appendedVideoFrames = 0

        // MARK: 片段流映射缝（剪辑 v2）：源时间 → 输出时间（EditDocument 映射真源）
        /// 源时间的输出 PTS（裁掉区间调用方先跳；60000 网格误差 ≤8µs；速度已折算）。
        let outDuration = editDocument.outputDuration
        func outputPTS(_ t: Double) -> CMTime? {
            editDocument.outputTime(forSourceTime: t).map {
                CMTime(seconds: $0, preferredTimescale: 60000)
            }
        }
        /// 装配期拉取首个**存活**样本（裁掉区间样本逐个跳过；轨耗尽 → nil）。
        /// 倒放段样本同样视为不存活（Task 7）：其输出 PTS 是镜像值，若被取作会话锚点
        /// 会把锚点抬到段中段，令早于它的合成帧被「早于锚点兜底」误跳——闸与
        /// appendVideo 的丢弃口径一致。
        func firstKeptSample(from output: AVAssetReaderOutput) -> CMSampleBuffer? {
            while let sample = output.copyNextSampleBuffer() {
                let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                guard t.isFinite, editDocument.outputTime(forSourceTime: t) != nil,
                      !editDocument.isSynthesizedSourceTime(t) else { continue }
                return sample
            }
            return nil
        }

        /// 离线无丢帧：轮询到受理再追加（取消感知、writer 失败即抛——不吞错误空转）。
        /// 看门狗主体在 `waitForInputReady`（R1 F2 有界等待；timeout/poll 测试缝
        /// 单一事实源，生产默认 30s / 5ms）。
        func waitForReady(_ input: AVAssetWriterInput, mediaType: String) async throws {
            try await OfflineZoomRenderer.waitForInputReady(
                mediaType: mediaType,
                isReady: { input.isReadyForMoreMediaData },
                writerStatus: { writer.status },
                writerError: { writer.error })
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

        /// zoom 查表（快赢批 Q1 提为局部函数——reader 帧与合成帧**同一函数**，不留第二份
        /// 拷贝）：该源时刻所在 segment 的进度 → contentTransform（CI 画布 y 向上，
        /// bounds = 源可视尺寸；源时间轴查找——zoom 段锚在源时间轴，片段流映射不改源坐标）。
        func zoomTransform(atSourceTime t: Double) -> CGAffineTransform? {
            timeline.first(where: { $0.start <= t && t < $0.end }).flatMap { segment in
                ZoomTransforms.contentTransform(
                    center: segment.center,
                    level: CGFloat(segment.level),
                    progress: zoomProgress(for: segment, at: t),
                    in: CGRect(origin: .zero, size: orientedSize))
            }
        }

        // 转场窗口 + 溶解取帧器（对侧帧经独立 generator 取；容差 1/60 保可靠）
        let transitionWindows = OfflineZoomRenderer.transitionWindows(
            clips: editDocument.clips, transitions: editDocument.transitions)
        let crossfadeGenerator: AVAssetImageGenerator? = transitionWindows.contains { $0.kind == .crossfade }
            ? {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: orientedSize.width, height: orientedSize.height)
                generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 60)
                generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 60)
                return generator
            }()
            : nil

        // 合成帧计划（Task 7 定格/倒放）：fps 取导出档位 `options.fps`（快赢批 Q2——用户选了
        // 24/60fps 档时合成帧按档位节奏铺，成片不再是变帧率；nil/≤0 = 沿用源——帧率取源
        // 视频轨 nominalFrameRate（回退 30——无帧率元数据/非有限/≤0 的外部文件））。
        // 计划为空 = 无定格/倒放，渲染路径零变化。
        let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
        let sourceFPS = nominalFrameRate.isFinite && nominalFrameRate > 0 ? Double(nominalFrameRate) : 30
        let synthesizedFPS = options.fps.flatMap { $0 > 0 ? Double($0) : nil } ?? sourceFPS
        let synthPlan = OfflineZoomRenderer.synthesizedFramePlan(
            clips: editDocument.clips, framesPerSecond: synthesizedFPS)
        /// 合成帧取帧器（定格/倒放帧经独立 generator 按源时刻取；容差 1/60 同 crossfadeGenerator）
        let synthGenerator: AVAssetImageGenerator? = synthPlan.isEmpty ? nil : {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: orientedSize.width, height: orientedSize.height)
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 60)
            generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 60)
            return generator
        }()
        /// 合成帧计划游标（已写入的 plan 帧数——plan 按输出时刻升序，flush 只前进）
        var synthCursor = 0

        /// 冲刷合成帧（Task 7）：把计划中 `outputTime < beforeOutput` 的尚未写入帧按序经
        /// generator 取源帧 → 输出像素缓冲（CI：zoom 查表（快赢批 Q1——合成帧按其
        /// `sourceTime` 与 reader 帧同一查表/concat 顺序：zoom 段锚在源时间轴、内容锚定，
        /// 定格/倒放经过缩放段画面同样缩放）+ 画面变换 + 混合 + 调整，与 reader 帧同
        /// 路径）→ adaptor 追加。调用时机：每个**将写入**的 reader 样本前（保证成品 PTS
        /// 单调递增——合成帧先于其后继的 reader 帧）、reader 耗尽后（尾段剩余）。
        /// 合成帧恒走渲染路径（generator 出 CGImage 须转像素缓冲，无直通可言）；取帧
        /// 失败 → 跳过该帧（不中断整片导出——定格/倒放为锦上添花，缺一帧不致花屏，
        /// PTS 仍单调）。
        func flushSynthFrames(before beforeOutput: TimeInterval) async throws {
            guard let generator = synthGenerator else { return }
            while synthCursor < synthPlan.count, synthPlan[synthCursor].outputTime < beforeOutput {
                let frame = synthPlan[synthCursor]
                synthCursor += 1
                guard let cgImage = try? await generator.image(
                    at: CMTime(seconds: frame.sourceTime, preferredTimescale: 600)).image else { continue }
                var image = CIImage(cgImage: cgImage)
                // 归位到源可视尺寸：generator（appliesPreferredTrackTransform）已施加
                // preferredTransform 旋转——此处只做 reader 侧 orientedTransform 的**min 补偿**
                // 对应物（平移到原点），不再叠 orientedTransform（否则双重变换）；maximumSize
                // 对奇数宽会向下取整 → 等比放大到 ≥ orientedSize 后裁到画布（放大后覆盖
                // 全画布，无需补边）。随后与 reader 帧同序叠 zoom（`zoomTransform(
                // atSourceTime:)`，oriented → zoom → canvasScale）与 canvasScale 到输出
                // 尺寸——合成帧与 reader 帧同一几何口径（本应用成片恒 identity，两路径等价）。
                let width = image.extent.width
                let height = image.extent.height
                if width > 0, height > 0, width < orientedSize.width || height < orientedSize.height {
                    let fit = max(orientedSize.width / width, orientedSize.height / height)
                    image = image.transformed(by: CGAffineTransform(scaleX: fit, y: fit))
                }
                if image.extent.origin != .zero {
                    image = image.transformed(by: CGAffineTransform(
                        translationX: -image.extent.origin.x, y: -image.extent.origin.y))
                }
                image = image.cropped(to: CGRect(origin: .zero, size: orientedSize))
                image = image.transformed(by: zoomTransform(atSourceTime: frame.sourceTime) ?? .identity)
                image = image.transformed(by: canvasScale)
                let frameTransform = editDocument.effectiveTransform(atOutputTime: frame.outputTime)
                if !frameTransform.isIdentity || blendMode != .normal {
                    image = OfflineZoomRenderer.applyingFrameTransform(
                        image, transform: frameTransform, blend: blendMode)
                }
                if !editDocument.adjust.isIdentity {
                    image = OfflineZoomRenderer.applyingAdjust(image, adjust: editDocument.adjust)
                }
                let rendered = try makeOutputBuffer()
                context.render(image, to: rendered)
                let outPTS = CMTime(seconds: frame.outputTime, preferredTimescale: 60000)
                guard CMTimeCompare(outPTS, sessionAnchor) >= 0 else { continue } // 同 reader 帧兜底
                try await waitForReady(videoInput, mediaType: "视频")
                guard adaptor.append(rendered, withPresentationTime: outPTS) else {
                    throw RenderError.appendFailedVideo(underlying: writer.error)
                }
                appendedVideoFrames += 1
                pushFrameProgress(frame.outputTime)
            }
        }

        var lastKeptTick: Int?
        var videoDone = false
        var audioDone = audioOutput == nil || stretchAudioAppender != nil
        do {
            guard reader.startReading() else {
                throw RenderError.readerFailed(status: reader.status, underlying: reader.error)
            }
            // 变调不变声路径：整条成片音轨离线渲染（含裁切/速度/原声音量/淡入淡出），
            // AAC 输入从渲染格式装配；audioOutput 关闭（不再走 reader 包路径）。
            if needsPitchPreservedAudio {
                let stretched = try await renderPitchPreservedAudio(
                    sourceURL: sourceURL, clips: editDocument.clips,
                    sourceVolume: editDocument.sourceVolume,
                    fadeIn: fadeSeconds, fadeOut: fadeSeconds,
                    keyframes: editDocument.keyframes,
                    blackGain: { editDocument.blackTransitionGain(atOutputTime: $0) })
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
                guard asbdStatus == noErr, let audioDescription = descriptionOut else {
                    throw RenderError.cannotAddAudioInput
                }
                let channels = Int(asbd.mChannelsPerFrame)
                let input = AVAssetWriterInput(
                    mediaType: .audio,
                    outputSettings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: stretched.sampleRate,
                        AVNumberOfChannelsKey: channels,
                        AVEncoderBitRateKey: channels >= 2 ? 128_000 : 96_000,
                        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                    ],
                    sourceFormatHint: audioDescription)
                input.expectsMediaDataInRealTime = true
                guard writer.canAdd(input) else { throw RenderError.cannotAddAudioInput }
                writer.add(input)
                audioInput = input
                // 渲染缓冲分包追加（progressive；锚点 = 0——音轨从成片 0 起且覆盖全片）
                stretchAudioAppender = (samples: stretched.samples, frames: stretched.frameCount,
                                        channels: stretched.channelCount,
                                        rate: stretched.sampleRate, description: audioDescription,
                                        appendedFrames: 0)
            } else if let audioOutput, let first = firstKeptSample(from: audioOutput) {
                guard let description = CMSampleBufferGetFormatDescription(first),
                      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
                else { throw RenderError.cannotAddAudioInput }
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
                guard writer.canAdd(input) else { throw RenderError.cannotAddAudioInput }
                writer.add(input)
                audioInput = input
                pendingAudioSample = first
            }
            // 视频首样本装配期拉取（存活样本；锚点取双轨折叠后最小 PTS）
            if let first = firstKeptSample(from: videoOutput) {
                pendingVideoSample = first
            }

            // 会话锚点 = 双轨首存活样本**折叠后** PTS 的最小值（剪辑 v1 改口径——锚点
            // 与 appends 同一折叠缝，「早于锚点兜底跳过」语义不变）；双轨均无存活样本
            //（全片被剪/损坏源）→ R1 F3 防线抛类型化错误，不触达未启动会话的
            // finishWriting
            let videoFirst = pendingVideoSample.flatMap {
                outputPTS(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)))
            }
            let audioFirst = pendingAudioSample.flatMap {
                outputPTS(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)))
            }
            switch (videoFirst, audioFirst) {
            case let (v?, a?):
                sessionAnchor = CMTimeCompare(v, a) <= 0 ? v : a
            case let (v?, nil):
                sessionAnchor = v
            case let (nil, a?):
                sessionAnchor = a
            case (nil, nil) where stretchAudioAppender != nil:
                sessionAnchor = .zero // 变调路径：音轨从 0 起整条追加，锚点取视频首帧后置 0
            case (nil, nil):
                // 全合成帧文档（全片倒放/定格，reader 无存活样本；无音轨时 stretch 也为
                // nil）——先不抛错，交给下方计划首帧兜底（评审 I3）。
                sessionAnchor = .invalid
            }
            // 锚点纳入合成帧计划首帧（Task 7 评审修复 #1；评审 I3 移到兜底判定前）：
            // firstKeptSample 跳过全部合成样本后，首个存活 reader 帧可能属**后继**普通段
            //（前导定格/倒放形态），其折叠 PTS 会让锚点抬到前导段之后——flushSynthFrames
            // 的「早于锚点兜底」会把前导段整段静默丢弃。计划首帧即成片最早帧，取 min 把
            // 锚点钉回前导段起点；全合成帧文档则直接用它（`.zero` 兜底无可行性判断）。
            if let firstPlan = synthPlan.first {
                let planFirst = CMTime(seconds: firstPlan.outputTime, preferredTimescale: 60000)
                if sessionAnchor.isValid == false || CMTimeCompare(planFirst, sessionAnchor) < 0 {
                    sessionAnchor = planFirst
                }
            } else if sessionAnchor.isValid == false {
                throw RenderError.noRenderableSamples
            }
            writer.startWriting()
            writer.startSession(atSourceTime: sessionAnchor)

            // 双轨首样本按折叠后 PTS 序入轨（均 ≥ 锚点）
            switch (pendingVideoSample, pendingAudioSample) {
            case let (v?, a?):
                let vOut = outputPTS(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(v))) ?? .positiveInfinity
                let aOut = outputPTS(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(a))) ?? .positiveInfinity
                if CMTimeCompare(vOut, aOut) <= 0 {
                    try await appendVideo(v)
                    try await appendAudio(a)
                } else {
                    try await appendAudio(a)
                    try await appendVideo(v)
                }
            case let (v?, nil):
                try await appendVideo(v)
            case let (nil, a?):
                try await appendAudio(a)
            default:
                break
            }
            pendingVideoSample = nil
            pendingAudioSample = nil

            while !videoDone || !audioDone {
                if Task.isCancelled { throw CancellationError() }

                if !videoDone {
                    if let sample = videoOutput.copyNextSampleBuffer() {
                        try await appendVideo(sample)
                    } else {
                        videoDone = true
                    }
                }
                if !audioDone, let audioOutput {
                    if let sample = audioOutput.copyNextSampleBuffer() {
                        try await appendAudio(sample)
                    } else {
                        audioDone = true
                    }
                }
            }
            // reader 耗尽：冲刷计划尾部剩余合成帧（定格/倒放段收尾——其后已无 reader 帧
            // 触发插入点；before = +∞ 即全部写入，仍按输出时刻升序）
            try await flushSynthFrames(before: .infinity)
            // 变调不变声音轨分包追加（视频流结束后统一写；锚点 0 起PTS 连续递进）
            if let appender = stretchAudioAppender, let audioInput {
                let chunkFrames = 4096
                var appended = 0
                while appended < appender.frames {
                    let count = min(chunkFrames, appender.frames - appended)
                    let pts = CMTime(value: CMTimeValue(appended), timescale: CMTimeScale(appender.rate))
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
            }
        } catch {
            reader.cancelReading()
            try? FileManager.default.removeItem(at: outputURL) // 不留半截成片
            throw error
        }
        guard reader.status == .completed else {
            try? FileManager.default.removeItem(at: outputURL)
            throw RenderError.readerFailed(status: reader.status, underlying: reader.error)
        }
        guard appendedVideoFrames > 0 else {
            // 零可解码视频帧防线（R1 F3）：视频轨在但一帧都解不出（无音轨的损坏源
            // 已在装配期锚点防线拦截；此处拦「音轨在、视频零帧」形态）——不产出
            // 无视频的半残成片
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

        // MARK: 逐帧处理（闭包内嵌，共享 reader/writer/时间线状态）

        func appendVideo(_ sample: CMSampleBuffer) async throws {
            let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            // 裁掉区间的帧直接跳过（片段流映射 nil = 不进成品）
            guard let outSeconds = editDocument.outputTime(forSourceTime: t) else {
                pushFrameProgress(nil)
                return
            }
            // 早于会话锚点的病态样本兜底跳过（R1 F1——B 帧源解码序首个样本 PTS 未必
            // 最小；不给「早于会话起点的追加」留门。正常源零行为变化）
            let outPTS = CMTime(seconds: outSeconds, preferredTimescale: 60000)
            guard CMTimeCompare(outPTS, sessionAnchor) >= 0 else { return }
            // 倒放段丢弃闸（Task 7 正确性核心）：reader 顺序样本落进 reversed 段 → 不写
            //（其输出 PTS 为镜像降序，直写会让 writer 收到降序时间戳而失败/花屏）；
            // 倒放帧改由合成帧计划按镜像源时间经 generator 取帧写入。
            guard !editDocument.isSynthesizedSourceTime(t) else {
                pushFrameProgress(nil)
                return
            }
            guard let sourceBuffer = CMSampleBufferGetImageBuffer(sample) else { return } // 无像素载荷：跳过

            // fps 档（nil/≤0 = 沿用源全帧）：按**源时间轴**等隔丢帧——同一 tick 只保留
            // 首帧，输出 PTS 经片段流映射平移/折算速度；首帧恒保留。
            if let fps = options.fps, fps > 0 {
                let tick = Int((t * Double(fps)).rounded(.down))
                if tick == lastKeptTick {
                    pushFrameProgress(t)
                    return
                }
                lastKeptTick = tick
            }

            // 缩放变换（与实时同一真源，源时间轴查找——片段流映射不改源坐标；查表在
            // `zoomTransform(atSourceTime:)`——reader 帧与合成帧同一函数）。
            let total = orientedTransform
                .concatenating(zoomTransform(atSourceTime: t) ?? .identity)
                .concatenating(canvasScale)

            // 画面变换（剪映 02.png「画面」面板）：缩放/位置/旋转/圆角——画布不变、余处填黑。
            // 变换关键帧（Task 6）：逐属性按成品时间插值覆盖静态值；无关键帧时恰为
            // 静态变换（直通判定与变换路径行为逐位不变）。
            let frameTransform = editDocument.effectiveTransform(atOutputTime: outSeconds)
            let hasFrameTransform = !frameTransform.isIdentity
            let adjustValue = editDocument.adjust
            let hasAdjust = !adjustValue.isIdentity
            var outputBuffer: CVPixelBuffer
            if total == .identity && !hasFrameTransform && !hasAdjust && blendMode == .normal {
                outputBuffer = sourceBuffer // 无缩放/变换/混合且画布同尺寸：零渲染直通
            } else {
                var image = CIImage(cvPixelBuffer: sourceBuffer).transformed(by: total)
                if hasFrameTransform || blendMode != .normal {
                    image = OfflineZoomRenderer.applyingFrameTransform(image, transform: frameTransform,
                                                                       blend: blendMode)
                }
                if hasAdjust {
                    image = OfflineZoomRenderer.applyingAdjust(image, adjust: adjustValue)
                }
                let rendered = try makeOutputBuffer()
                context.render(image, to: rendered)
                outputBuffer = rendered
            }

            // 转场合成（批次 4c-2）：窗口内二次渲染——黑场乘增益 / 溶解混对侧帧。
            if let window = transitionWindows.first(where: { outSeconds >= $0.start && outSeconds < $0.end }) {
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
                    if let generator = crossfadeGenerator,
                       let otherSource = OfflineZoomRenderer.crossfadeOtherSourceTime(
                        t: outSeconds, window: window, clips: editDocument.clips),
                       let otherCG = try? await generator.image(
                        at: CMTime(seconds: otherSource, preferredTimescale: 600)).image {
                        var other = CIImage(cgImage: otherCG)
                        let scale = baseImage.extent.width / max(other.extent.width, 1)
                        other = other.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                        let half = window.boundary
                        // 前半：main=A → target=B（time=progress）；后半：main=B → target=A
                        //（time=1−progress）——中点两侧皆 50/50 连续。
                        let linear = outSeconds < half ? progress : 1 - progress
                        let eased = linear * linear * (3 - 2 * linear) // smoothstep：两端驻留更久
                        composed = baseImage.applyingFilter("CIDissolveTransition", parameters: [
                            "inputTargetImage": other.clampedToExtent(),
                            "inputTime": eased,
                        ])
                    }
                }
                if let composed {
                    let rendered = try makeOutputBuffer()
                    let finalImage = hasAdjust
                        ? OfflineZoomRenderer.applyingAdjust(composed, adjust: adjustValue)
                        : composed
                    context.render(finalImage, to: rendered)
                    outputBuffer = rendered
                }
            }

            // 写入本 reader 帧前先冲刷早于它的合成帧（Task 7：定格/倒放帧按输出时刻穿插，
            // 保证成品 PTS 单调递增；无合成计划时为空操作）
            try await flushSynthFrames(before: outSeconds)
            try await waitForReady(videoInput, mediaType: "视频")
            guard adaptor.append(outputBuffer, withPresentationTime: outPTS) else {
                throw RenderError.appendFailedVideo(underlying: writer.error)
            }
            appendedVideoFrames += 1
            pushFrameProgress(outSeconds)
        }

        func appendAudio(_ sample: CMSampleBuffer) async throws {
            let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            // 裁掉区间的样本直接跳过（音轨跟随片段流同缝剪除）
            guard let outSeconds = editDocument.outputTime(forSourceTime: t) else { return }
            let outPTS = CMTime(seconds: outSeconds, preferredTimescale: 60000)
            guard CMTimeCompare(outPTS, sessionAnchor) >= 0 else { return } // 同 appendVideo 兜底
            guard let input = audioInput else { throw RenderError.cannotAddAudioInput }
            try await waitForReady(input, mediaType: "音频")
            // 速度 ≠ 1 → 线性重采样（最近邻抽帧/复制——变调 v1，声调保持归 4c）；
            // 速度 = 1 → PTS 平移原样透传。重写失败转类型化错误（正常源不可达）。
            let speed = editDocument.speed(atSourceTime: t) ?? 1
            // 关键帧插值优先，回退自动淡入淡出（包中点粒度 ≈23ms 不可感知）
            var sourceVolume = Float(editDocument.sourceVolume)
            sourceVolume *= Float(editDocument.sourceGain(
                atOutputTime: outSeconds + CMTimeGetSeconds(CMSampleBufferGetDuration(sample)) / 2,
                fadeSeconds: fadeSeconds))
            sourceVolume *= Float(editDocument.blackTransitionGain(atOutputTime: outSeconds))
            var outgoing = sample
            if abs(speed - 1) > 1e-6,
               let resampled = OfflineZoomRenderer.resampledAudioSample(
                sample, speed: speed, outputPTS: outPTS) {
                outgoing = resampled
            }
            if abs(sourceVolume - 1) > 1e-4,
               let scaled = OfflineZoomRenderer.scaledAudioSample(outgoing, volume: sourceVolume) {
                outgoing = scaled
            }
            guard let remapped = OfflineZoomRenderer.sampleBuffer(outgoing, withPresentationTime: outPTS) else {
                throw RenderError.appendFailedAudio(underlying: writer.error)
            }
            guard input.append(remapped) else {
                throw RenderError.appendFailedAudio(underlying: writer.error)
            }
        }

        /// 进度按**成品时间**推进（速度/裁切折算后；nil = 裁掉区间帧不计）。
        func pushFrameProgress(_ outputSecond: Double?) {
            guard let second = outputSecond else { return }
            push(max(0, min(0.95, 0.95 * second / max(outDuration, 0.001))))
        }

    }
}
