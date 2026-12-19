import AVFoundation
import CoreImage
import CryptoKit
import Foundation

// MARK: - 辅助片段（Phase B-1：定格 / 倒放 = 离线预生成的普通视频）

/// 辅助片段类型：定格（冻结单帧铺满时长）/ 倒放（源区间逆序播放）。
enum HelperSegmentKind: String, Hashable {
    case frozen
    case reversed
}

/// 辅助片段生成请求（缓存键的**内容真源**）。同 `sourceURL` + 区间 + 速度 + 类型 +
/// 时长 → 同一缓存文件；编辑改变任一要素即按新键重生成。
struct HelperSegmentRequest: Hashable {
    /// 已解析（可访问）的来源 URL。
    let sourceURL: URL
    /// 源区间入点（源时间轴秒）。
    let sourceStart: TimeInterval
    /// 源区间出点（定格段 == sourceStart）。
    let sourceEnd: TimeInterval
    /// 播放速度（倒放：输出时长 = 源区间长 / speed；定格恒 1）。
    let speed: Double
    let kind: HelperSegmentKind
    /// 输出时长（秒）：定格 = frozenDuration；倒放 = (sourceEnd − sourceStart) / speed。
    let duration: TimeInterval
}

/// 合成构造错误（预览侧只做「报告 + 回退旧播放器」，不崩）。
enum MultiSourceCompositionError: Error, CustomStringConvertible {
    case videoTrackAllocationFailed
    case placementDiscontinuity(expected: TimeInterval, actual: TimeInterval)
    case videoWriterFailed(String)
    case helperFrameUnavailable(TimeInterval)

    var description: String {
        switch self {
        case .videoTrackAllocationFailed:
            return "多源预览：无法创建视频合成轨"
        case let .placementDiscontinuity(expected, actual):
            return "多源预览：片段落位不连续（期望 \(expected)s，实际 \(actual)s）"
        case let .videoWriterFailed(detail):
            return "多源预览：辅助片段写入失败（\(detail)）"
        case let .helperFrameUnavailable(time):
            return "多源预览：辅助片段取帧失败（源 \(time)s）"
        }
    }
}

/// 辅助片段存储：内容寻址缓存（`temporaryDirectory/MultiSourceHelpers/<sha256>.mp4`）。
/// 命中直接返回；未命中离线生成后原子落盘。生成器可注入（测试假件/失败回退）。
final class HelperSegmentStore {
    /// 辅助片段统一帧率（定格/倒放预览近似；导出仍按导出档位重编码）。
    static let framesPerSecond: Double = 30

    typealias Producer = (HelperSegmentRequest, URL) async throws -> Void

    let cacheDirectory: URL
    private let producer: Producer?
    /// 实际生成次数（测试缝：缓存命中不得递增）。
    private(set) var generatedSegmentCount = 0

    init(cacheDirectory: URL? = nil, producer: Producer? = nil) {
        self.cacheDirectory = cacheDirectory
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("MultiSourceHelpers", isDirectory: true)
        self.producer = producer
    }

    /// 请求 → 缓存文件 URL（命中即返回；未命中离线生成后原子落盘）。
    func segmentURL(for request: HelperSegmentRequest) async throws -> URL {
        let url = cacheDirectory
            .appendingPathComponent(Self.hash(Self.cacheKey(for: request)))
            .appendingPathExtension("mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try FileManager.default.createDirectory(
            at: cacheDirectory, withIntermediateDirectories: true)
        let temporaryURL = cacheDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
        do {
            if let producer {
                try await producer(request, temporaryURL)
                guard FileManager.default.fileExists(atPath: temporaryURL.path) else {
                    throw MultiSourceCompositionError.videoWriterFailed("注入生成器未产出文件")
                }
            } else {
                try await Self.generate(request, to: temporaryURL)
            }
            try Self.commit(temporaryURL, to: url)
            generatedSegmentCount += 1
            return url
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    /// 黑场占位片段（辅助片段生成失败的**不阻塞播放**回退：该段占位时长、画面黑）。
    /// 与辅助请求分开缓存（键含尺寸与时长），生成失败抛错由调用方兜底跳过。
    func blackSegmentURL(duration: TimeInterval,
                         size: CGSize = CGSize(width: 640, height: 360)) async throws -> URL {
        let width = max(2, Int(size.width.rounded()) & ~1)
        let height = max(2, Int(size.height.rounded()) & ~1)
        let key = "black|\(width)x\(height)|\(String(format: "%.6f", duration))"
        let url = cacheDirectory
            .appendingPathComponent(Self.hash(key))
            .appendingPathExtension("mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try FileManager.default.createDirectory(
            at: cacheDirectory, withIntermediateDirectories: true)
        let temporaryURL = cacheDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
        do {
            let frameCount = max(1, Int((duration * Self.framesPerSecond).rounded()))
            try await Self.writeVideo(
                to: temporaryURL, width: width, height: height,
                frameCount: frameCount, framesPerSecond: Self.framesPerSecond
            ) { _ in
                try Self.cgImagePixelBuffer(Self.blackImage(width: width, height: height))
            }
            try Self.commit(temporaryURL, to: url)
            generatedSegmentCount += 1
            return url
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    // MARK: 缓存键 / 落盘

    /// 辅助片段缓存键版本（Phase B-2 评审顺手项：键结构变更需整体失效旧缓存）。
    static let cacheKeyVersion = "v2"

    /// 缓存键（Phase B-2：首段加版本号 `v2`——生成算法/编码参数变更时整体失效旧缓存；
    /// v1 遗留段落不再命中）。internal 供钉测直接断言版本段（`cacheKeyStartsWithVersion`）。
    static func cacheKey(for request: HelperSegmentRequest) -> String {
        // 来源文件 size + mtime 入键（评审 round 1 Minor 3）：同路径换文件不复用陈旧片段。
        let attributes = try? FileManager.default.attributesOfItem(
            atPath: request.sourceURL.path)
        let sourceSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let sourceMTime = (attributes?[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let parts: [String] = [
            Self.cacheKeyVersion,
            request.kind.rawValue,
            request.sourceURL.standardizedFileURL.path,
            "\(sourceSize)",
            String(format: "%.6f", sourceMTime),
            String(format: "%.9f", request.sourceStart),
            String(format: "%.9f", request.sourceEnd),
            String(format: "%.9f", request.speed),
            String(format: "%.9f", request.duration),
        ]
        return parts.joined(separator: "|")
    }

    private static func hash(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 原子落盘：目标已存在（并发生成/旧缓存）→ 替换；否则移动。
    private static func commit(_ temporaryURL: URL, to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporaryURL)
        } else {
            try FileManager.default.moveItem(at: temporaryURL, to: url)
        }
    }

    // MARK: 离线生成

    private static func generate(_ request: HelperSegmentRequest, to url: URL) async throws {
        let asset = AVURLAsset(url: request.sourceURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let tolerance = CMTime(value: 1, timescale: 60)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        // 源资产时长兜底钳制：定格点/倒放区间端点允许落在资产末尾（半开区间右界），
        // 取帧前退到最后一帧内，避免 image(at:) 在恰好 duration 处失败。
        let assetDuration = (try? await asset.load(.duration).seconds) ?? 0
        let effectiveEnd = assetDuration > 0
            ? min(request.sourceEnd, assetDuration) : request.sourceEnd
        let effectiveStart = max(0, min(request.sourceStart, effectiveEnd))
        let endClamp = assetDuration > 0 ? max(0, assetDuration - 1e-3) : effectiveStart

        let fps = framesPerSecond
        let frameCount = max(1, Int((request.duration * fps).rounded()))
        switch request.kind {
        case .frozen:
            let time = min(effectiveStart, endClamp)
            let image = try await generator.image(
                at: CMTime(seconds: time, preferredTimescale: 600)).image
            // 编码尺寸强制偶数（评审 round 1 Minor 2）：H.264 对奇数宽高编码失败，
            // 取帧按偶数画布等比填充。
            let width = max(2, image.width & ~1)
            let height = max(2, image.height & ~1)
            try await writeVideo(
                to: url, width: width, height: height,
                frameCount: frameCount, framesPerSecond: fps
            ) { _ in
                try cgImagePixelBuffer(image, width: width, height: height)
            }
        case .reversed:
            // 首帧单独取一次（确定输出尺寸，避免逐帧重建 writer 设置）。
            // 采样取帧中心（+半帧）：首帧贴近源区间**末帧**，同时不踩半开区间右界。
            let firstSource = clampedSourceTime(
                start: effectiveStart, end: effectiveEnd, speed: request.speed,
                outputTime: 0, framesPerSecond: fps)
            let firstImage = try await generator.image(
                at: CMTime(seconds: firstSource, preferredTimescale: 600)).image
            // 编码尺寸强制偶数（同定格路径）。
            let width = max(2, firstImage.width & ~1)
            let height = max(2, firstImage.height & ~1)
            try await writeVideo(
                to: url, width: width, height: height,
                frameCount: frameCount, framesPerSecond: fps
            ) { index in
                if index == 0 {
                    return try cgImagePixelBuffer(firstImage, width: width, height: height)
                }
                let source = clampedSourceTime(
                    start: effectiveStart, end: effectiveEnd, speed: request.speed,
                    outputTime: Double(index) / fps, framesPerSecond: fps)
                let image = try await generator.image(
                    at: CMTime(seconds: source, preferredTimescale: 600)).image
                return try cgImagePixelBuffer(image, width: width, height: height)
            }
        }
    }

    /// 倒放第 `outputTime` 帧对应的源时间：s = sourceEnd − (t + 半帧) × speed。
    private static func clampedSourceTime(start: TimeInterval, end: TimeInterval,
                                          speed: Double, outputTime: TimeInterval,
                                          framesPerSecond: Double) -> TimeInterval {
        let halfFrame = 0.5 / framesPerSecond
        let source = end - (outputTime + halfFrame) * speed
        let upper = max(start, end - 1e-4)
        return min(max(source, start), upper)
    }

    /// 写单视频轨 MP4（逐帧 provider；非实时档跨轨配速坑用 realtime + 就绪轮询规避）。
    private static func writeVideo(
        to url: URL, width: Int, height: Int, frameCount: Int, framesPerSecond: Double,
        frame: (Int) async throws -> CVPixelBuffer
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(url: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw MultiSourceCompositionError.videoWriterFailed("无法添加视频输入")
        }
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        guard writer.startWriting() else {
            throw MultiSourceCompositionError.videoWriterFailed(
                "startWriting 失败：\(String(describing: writer.error))")
        }
        writer.startSession(atSourceTime: .zero)
        let timescale = CMTimeScale(framesPerSecond)
        for index in 0..<frameCount {
            guard !Task.isCancelled else {
                input.markAsFinished()
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: url)
                throw CancellationError()
            }
            while !input.isReadyForMoreMediaData {
                guard writer.status != .failed else {
                    throw MultiSourceCompositionError.videoWriterFailed(
                        "写入中失败：\(String(describing: writer.error))")
                }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            let buffer = try await frame(index)
            guard adaptor.append(
                buffer,
                withPresentationTime: CMTime(value: CMTimeValue(index), timescale: timescale)
            ) else {
                throw MultiSourceCompositionError.videoWriterFailed(
                    "append 失败：\(String(describing: writer.error))")
            }
        }
        input.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            throw MultiSourceCompositionError.videoWriterFailed(
                "finish 失败：\(String(describing: writer.error))")
        }
    }

    // MARK: 像素缓冲

    /// 进程级 CI 上下文（离线生成串行调用；CIContext 线程安全）。
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private static func cgImagePixelBuffer(_ image: CGImage) throws -> CVPixelBuffer {
        try cgImagePixelBuffer(image, width: image.width, height: image.height)
    }

    /// 取帧 → 目标尺寸像素缓冲（等比缩放居中；目标尺寸可强制偶数）。
    private static func cgImagePixelBuffer(_ image: CGImage, width: Int,
                                           height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw MultiSourceCompositionError.videoWriterFailed("像素缓冲创建失败（\(status)）")
        }
        let ciImage = CIImage(cgImage: image)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let sourceRect = ciImage.extent
        if sourceRect.width > 0, sourceRect.height > 0,
           sourceRect.width != CGFloat(width) || sourceRect.height != CGFloat(height) {
            let scale = min(CGFloat(width) / sourceRect.width,
                            CGFloat(height) / sourceRect.height)
            let scaledWidth = sourceRect.width * scale
            let scaledHeight = sourceRect.height * scale
            let transformed = ciImage.transformed(by: CGAffineTransform(
                scaleX: scale, y: scale)).transformed(by: CGAffineTransform(
                    translationX: (CGFloat(width) - scaledWidth) / 2,
                    y: (CGFloat(height) - scaledHeight) / 2))
            // 黑底合成（偶尺寸裁掉 1px 时边缘不得是未初始化内存）。
            let canvas = CIImage(color: .black).cropped(to: bounds)
            ciContext.render(transformed.composited(over: canvas), to: buffer,
                             bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
        } else {
            ciContext.render(ciImage, to: buffer, bounds: bounds,
                             colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        return buffer
    }

    private static func blackImage(width: Int, height: Int) -> CGImage {
        let image = CIImage(color: .black).cropped(
            to: CGRect(x: 0, y: 0, width: width, height: height))
        return ciContext.createCGImage(image, from: image.extent)!
    }
}

// MARK: - 合成构造器（预览与成品时间线同形）

/// 多源拼接 Phase B-1：用 A-1 的 `compositionPlacements` 构造**可播放的合成**。
/// 普通片段按源区间插入并 `scaleTimeRange`（speed ≠ 1）；定格/倒放插入离线辅助片段；
/// 音轨插普通片段与倒放段（反转音频，E 批 Task 6；定格静音窗用空区间占位）。辅助生成
/// 失败 → 该段黑场占位，**不阻塞整条预览**。
enum MultiSourcePreviewComposition {
    /// 构建期量化精度（tick = 1/60000s ≈ 16.7µs）。曾用 600：`CMTime(seconds:)` 截断
    /// 逐段累计，`displayDuration × 600` 带小数的段每段丢小数部分一个 tick（真机
    /// 239.448250 → 239.446667，漂移 1.583ms 超过轨末自检 1e-3 阈值）；60000 下每段
    /// 误差 ≤ 1 tick = 16.7µs，十段累计 < 0.2ms ≪ 阈值，且音视频轨同精度对齐。
    /// 回归：testCompositionTrackDurationMatchesOutputDurationForFractionalTickDurations。
    static let buildTimescale: CMTimeScale = 60_000
    /// 合成构造（异步：需加载来源轨道与离线辅助片段）。
    /// - 时间轴单一真源：`EditDocument.compositionPlacements`；播放头 = 合成时间 = 成品时间。
    /// - `videoInsertFailureHook`：测试缝（Phase B-2 顺手项）——非 nil 时代替普通片段的
    ///   `insertVideo`，供注入「部分插入后抛错」以覆盖 catch 里的回滚分支；生产恒 nil。
    static func buildPreviewComposition(
        document: EditDocument,
        resolution: OfflineZoomRenderer.EditSourceResolution,
        helpers: HelperSegmentStore,
        videoInsertFailureHook: ((AVMutableCompositionTrack, EditClip) async throws -> Void)? = nil
    ) async throws -> AVMutableComposition {
        let document = EditDocument.validate(document)
        let placements = EditDocument.compositionPlacements(document)
        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw MultiSourceCompositionError.videoTrackAllocationFailed }
        var audioTrack: AVMutableCompositionTrack?
        /// 音轨预期末端游标（空区间也计入）。**自维护**：`AVMutableCompositionTrack
        /// .timeRange` 不含尾部空区间——读它会令合成窗（空区间占位）后的下一段音频
        /// 插到合成窗起点而非窗尾（E 批 Task 6 倒放反转音频钉测暴露）。插入位置一律
        /// 取本游标，不读 track.timeRange。
        var audioCursor: TimeInterval = 0
        var sourceCache: [String?: SourceInfo] = [:]
        var expectedStart: TimeInterval = 0
        var videoSize: CGSize?

        // 来源轨道加载缓存（同一来源连续片段复用 asset/轨道）。
        func sourceInfo(for sourceID: String?) async -> SourceInfo? {
            if let cached = sourceCache[sourceID] { return cached }
            guard let url = resolution.url(for: sourceID) else { return nil }
            let asset = AVURLAsset(url: url)
            let video = try? await asset.loadTracks(withMediaType: .video).first
            let audio = try? await asset.loadTracks(withMediaType: .audio).first
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            let info = SourceInfo(asset: asset, videoTrack: video,
                                  audioTrack: audio, duration: duration)
            sourceCache[sourceID] = info
            return info
        }

        /// 视频轨对齐到 `cursor`：正缺口以空区间补齐；负缺口（scaleTimeRange 取整后轨末
        /// 超出 placement）**记日志并按实际轨末继续插入**（评审 round 1 Minor 1：不允许
        /// 静默漂移）。返回后续插入实际起点。
        @discardableResult
        func alignVideo(to cursor: TimeInterval) -> TimeInterval {
            let current = videoTrack.timeRange.duration.seconds
            let gap = cursor - current
            if gap > 1e-6 {
                videoTrack.insertEmptyTimeRange(
                    CMTimeRange(start: videoTrack.timeRange.duration,
                                duration: CMTime(seconds: gap, preferredTimescale: Self.buildTimescale)))
                return cursor
            }
            if gap < -1e-6 {
                NSLog("多源预览：视频轨实际轨末 %.6fs 超出 placement 落位 %.6fs，按实际轨末继续",
                      current, cursor)
            }
            return max(cursor, current)
        }

        /// 视频轨追加一段（源轨 timeRange → 合成轨末尾，缩放至目标时长）。
        /// 源区间按来源资产时长钳制（评审 round 1 Important 2：越界不得拖垮整条合成）；
        /// 插入点取**轨末尾**（append 语义，避免浮点落位早于末尾时发生 ripple 插入）。
        func insertVideo(of track: AVAssetTrack, sourceStart: TimeInterval,
                         sourceEnd: TimeInterval, maxSourceEnd: TimeInterval,
                         cursor: TimeInterval, targetDuration: TimeInterval) throws -> Bool {
            let start = max(0, sourceStart)
            let requestedEnd = sourceEnd > start ? sourceEnd : start
            let end = maxSourceEnd > 0 ? min(requestedEnd, maxSourceEnd) : requestedEnd
            let range = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: Self.buildTimescale),
                duration: CMTime(seconds: max(0, end - start), preferredTimescale: Self.buildTimescale))
            guard range.duration.seconds > 0 else { return false }
            let insertionTime = alignVideo(to: cursor)
            try videoTrack.insertTimeRange(
                range, of: track,
                at: CMTime(seconds: insertionTime, preferredTimescale: Self.buildTimescale))
            scaleLastInsertion(of: videoTrack, sourceStart: insertionTime,
                               sourceDuration: range.duration.seconds,
                               targetDuration: targetDuration)
            return true
        }

        /// 辅助/黑场视频整段插入（helper 的时长按目标时长精确重定）。
        func insertHelperVideo(url: URL, cursor: TimeInterval,
                               targetDuration: TimeInterval) async throws -> Bool {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first,
                  let helperDuration = try? await asset.load(.duration).seconds,
                  helperDuration.isFinite, helperDuration > 0 else { return false }
            let insertionTime = alignVideo(to: cursor)
            try videoTrack.insertTimeRange(
                CMTimeRange(start: .zero,
                            duration: CMTime(seconds: helperDuration, preferredTimescale: Self.buildTimescale)),
                of: track, at: CMTime(seconds: insertionTime, preferredTimescale: Self.buildTimescale))
            scaleLastInsertion(of: videoTrack, sourceStart: insertionTime,
                               sourceDuration: helperDuration,
                               targetDuration: targetDuration)
            if videoSize == nil, let size = await Self.orientedSize(of: track) {
                videoSize = size // 合成轨尺寸由插入段自然尺寸决定（播放器 aspect-fit）
            }
            return true
        }

        /// 音轨补齐到 `cursor`：正缺口以空区间补齐（起点取 audioCursor——见其注释）。
        func appendAudioGap(until cursor: TimeInterval) {
            guard let audioTrack else { return }
            let gap = cursor - audioCursor
            if gap > 1e-9 {
                audioTrack.insertEmptyTimeRange(
                    CMTimeRange(start: CMTime(seconds: audioCursor, preferredTimescale: Self.buildTimescale),
                                duration: CMTime(seconds: gap, preferredTimescale: Self.buildTimescale)))
                audioCursor = cursor
            }
        }

        func ensureAudioTrack() -> AVMutableCompositionTrack? {
            if let audioTrack { return audioTrack }
            let created = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            audioTrack = created
            return created
        }

        for placement in placements {
            guard !Task.isCancelled else { throw CancellationError() }
            // 相邻段时序连续性（placement 纯函数产出本该恒成立；破契约立即报告）。
            if abs(placement.outputStart - expectedStart) > 1e-6 {
                throw MultiSourceCompositionError.placementDiscontinuity(
                    expected: expectedStart, actual: placement.outputStart)
            }
            let cursor = placement.outputStart
            let targetDuration = placement.outputDuration
            let info = await sourceInfo(for: placement.sourceID)

            if placement.isFrozen || placement.isReversed {
                // 音轨：倒放段插入离线反转音频（E 批 Task 6）——反转文件全量插入后
                // `scaleTimeRange` 到窗时长（变速倒放段同缩，普通片段同口径）；生成失败 →
                // 回退空区间占位（黑场逻辑同级，不阻塞预览）。定格段保持空区间（静音窗
                // 语义收窄为仅定格——有意行为变更，见 EditDocument.mutedOutputWindows）。
                var reversedAudioHandled = false
                if placement.isReversed, let info {
                    let rangeStart = max(0, placement.sourceStart)
                    let range = CMTimeRange(
                        start: CMTime(seconds: rangeStart, preferredTimescale: Self.buildTimescale),
                        duration: CMTime(seconds: max(0, placement.sourceEnd - rangeStart),
                                         preferredTimescale: Self.buildTimescale))
                    if range.duration.seconds > 0 {
                        do {
                            let reversedURL = try await ReversedAudioGenerator.reversedAudioFile(
                                for: info.asset.url, range: range)
                            let reversedAsset = AVURLAsset(url: reversedURL)
                            let reversedTrack = try await reversedAsset
                                .loadTracks(withMediaType: .audio).first
                            let reversedDuration = try? await reversedAsset
                                .load(.duration).seconds
                            if let reversedTrack, let reversedDuration,
                               reversedDuration.isFinite, reversedDuration > 0,
                               let audio = ensureAudioTrack() {
                                appendAudioGap(until: cursor)
                                let insertionTime = audioCursor
                                do {
                                    try audio.insertTimeRange(
                                        CMTimeRange(
                                            start: .zero,
                                            duration: CMTime(seconds: reversedDuration,
                                                             preferredTimescale: Self.buildTimescale)),
                                        of: reversedTrack,
                                        at: CMTime(seconds: insertionTime,
                                                   preferredTimescale: Self.buildTimescale))
                                    Self.scaleLastInsertion(
                                        of: audio, sourceStart: insertionTime,
                                        sourceDuration: reversedDuration,
                                        targetDuration: targetDuration)
                                    reversedAudioHandled = true
                                    audioCursor = insertionTime + targetDuration
                                } catch {
                                    // 防御：插入失败可能留下部分内容——按普通片段同款回退
                                    // 空区间占位，不阻断预览。
                                    audio.insertEmptyTimeRange(
                                        CMTimeRange(
                                            start: CMTime(seconds: insertionTime,
                                                          preferredTimescale: Self.buildTimescale),
                                            duration: CMTime(seconds: targetDuration,
                                                             preferredTimescale: Self.buildTimescale)))
                                    audioCursor = insertionTime + targetDuration
                                    NSLog("多源预览：反转音频插入失败，回退静音占位（%@）",
                                          String(describing: error))
                                }
                            }
                        } catch {
                            NSLog("多源预览：反转音频生成失败，倒放段回退静音占位（源 %@，%@）",
                                  info.asset.url.lastPathComponent, String(describing: error))
                        }
                    }
                }
                if !reversedAudioHandled, let track = audioTrack {
                    appendAudioGap(until: cursor)
                    track.insertEmptyTimeRange(
                        CMTimeRange(start: CMTime(seconds: audioCursor, preferredTimescale: Self.buildTimescale),
                                    duration: CMTime(seconds: targetDuration,
                                                     preferredTimescale: Self.buildTimescale)))
                    audioCursor = cursor + targetDuration
                }
                var inserted = false
                if let info {
                    let request = HelperSegmentRequest(
                        sourceURL: info.asset.url,
                        sourceStart: placement.sourceStart,
                        sourceEnd: placement.isFrozen
                            ? placement.sourceStart : placement.sourceEnd,
                        speed: placement.isFrozen ? 1 : max(placement.speed, 1e-6),
                        kind: placement.isFrozen ? .frozen : .reversed,
                        duration: targetDuration)
                    if let helperURL = try? await helpers.segmentURL(for: request) {
                        inserted = (try? await insertHelperVideo(
                            url: helperURL, cursor: cursor,
                            targetDuration: targetDuration)) ?? false
                    } else {
                        NSLog("多源预览：辅助片段生成失败，回退黑场（源 %@，%.3fs）",
                              info.asset.url.lastPathComponent, targetDuration)
                    }
                }
                guard !Task.isCancelled else { throw CancellationError() }
                if !inserted {
                    // 失败回退：黑场占位（占满该段时长、不阻塞播放）。
                    let size = videoSize ?? CGSize(width: 640, height: 360)
                    if let blackURL = try? await helpers.blackSegmentURL(
                        duration: targetDuration, size: size),
                       (try? await insertHelperVideo(
                        url: blackURL, cursor: cursor,
                        targetDuration: targetDuration)) == true {
                        inserted = true
                    }
                }
                if !inserted {
                    // 黑场也生成失败（磁盘/编码异常）：视频轨出现空洞会让后续段整体错位，
                    // 直接报告，由调用方保留旧播放器（不崩）。
                    throw MultiSourceCompositionError.videoWriterFailed(
                        "定格/倒放段与黑场回退均不可用（\(targetDuration)s）")
                }
                expectedStart = cursor + targetDuration
                continue
            }

            // 普通片段：视频 + 音轨。
            guard let info, let sourceVideo = info.videoTrack else {
                NSLog("多源预览：来源不可达，黑场占位（sourceID=%@）",
                      placement.sourceID ?? "主源")
                let size = videoSize ?? CGSize(width: 640, height: 360)
                if let blackURL = try? await helpers.blackSegmentURL(
                    duration: targetDuration, size: size),
                   (try? await insertHelperVideo(
                    url: blackURL, cursor: cursor, targetDuration: targetDuration)) == true {
                    if let track = audioTrack {
                        appendAudioGap(until: cursor)
                        track.insertEmptyTimeRange(
                            CMTimeRange(start: CMTime(seconds: audioCursor,
                                                      preferredTimescale: Self.buildTimescale),
                                        duration: CMTime(seconds: targetDuration,
                                                         preferredTimescale: Self.buildTimescale)))
                        audioCursor = cursor + targetDuration
                    }
                    expectedStart = cursor + targetDuration
                    continue
                }
                throw MultiSourceCompositionError.videoWriterFailed(
                    "来源不可达且黑场回退失败（sourceID=\(placement.sourceID ?? "主源")）")
            }

            // 视频插入：源区间按资产时长钳制；仍失败的段 per-segment 回滚 → 黑场占位
            //（评审 round 1 Important 2：单段越界不得拖垮整条预览）。
            // 空视频轨的 `timeRange` 是 **invalid**（timescale 0）而非零——直接参与
            // CMTimeCompare 会让回滚条件恒假（Phase B-2 注入钉测暴露），故先归零。
            let beforeInsert = videoTrack.timeRange.isValid
                ? videoTrack.timeRange.duration : .zero
            var inserted = false
            do {
                if let videoInsertFailureHook {
                    // 测试缝：允许注入方先往轨上写入部分内容再抛错——验证下方回滚确实
                    // 清掉了残留（回滚分支是 insertTimeRange 抛错时的唯一防线）。
                    try await videoInsertFailureHook(
                        videoTrack, document.clips[placement.clipIndex])
                } else {
                    inserted = try insertVideo(
                        of: sourceVideo, sourceStart: placement.sourceStart,
                        sourceEnd: placement.sourceEnd, maxSourceEnd: info.duration,
                        cursor: cursor, targetDuration: targetDuration)
                }
            } catch {
                // 防御性回滚（insertTimeRange 失败可能留下部分插入）。
                let afterInsert = videoTrack.timeRange.isValid
                    ? videoTrack.timeRange.duration : .zero
                if CMTimeCompare(afterInsert, beforeInsert) > 0 {
                    videoTrack.removeTimeRange(CMTimeRange(
                        start: beforeInsert,
                        duration: CMTimeSubtract(afterInsert, beforeInsert)))
                }
                NSLog("多源预览：视频段插入失败，回退黑场（sourceID=%@，%@）",
                      placement.sourceID ?? "主源", String(describing: error))
                inserted = false
            }
            if videoSize == nil, let size = await Self.orientedSize(of: sourceVideo) {
                videoSize = size // 合成轨尺寸由插入段自然尺寸决定（播放器 aspect-fit）
            }
            if !inserted {
                let size = videoSize ?? CGSize(width: 640, height: 360)
                guard let blackURL = try? await helpers.blackSegmentURL(
                    duration: targetDuration, size: size),
                      (try? await insertHelperVideo(
                        url: blackURL, cursor: cursor,
                        targetDuration: targetDuration)) == true else {
                    throw MultiSourceCompositionError.videoWriterFailed(
                        "空源区间且黑场回退失败（sourceID=\(placement.sourceID ?? "主源")）")
                }
            }

            // 音轨（倒放段反转音频已在前置分支处理；此处定格静音 + 无音轨来源以空区间占位对齐）。
            if let sourceAudio = info.audioTrack {
                if let track = ensureAudioTrack() {
                    appendAudioGap(until: cursor)
                    let start = max(0, placement.sourceStart)
                    let end = min(placement.sourceEnd, info.duration > 0
                        ? info.duration : placement.sourceEnd)
                    let duration = max(0, end - start)
                    if duration > 0 {
                        let range = CMTimeRange(
                            start: CMTime(seconds: start, preferredTimescale: Self.buildTimescale),
                            duration: CMTime(seconds: duration, preferredTimescale: Self.buildTimescale))
                        // 插入位置取 audioCursor（合成窗空区间不体现在 track.timeRange）。
                        let insertionTime = audioCursor
                        do {
                            try track.insertTimeRange(
                                range, of: sourceAudio,
                                at: CMTime(seconds: insertionTime, preferredTimescale: Self.buildTimescale))
                            Self.scaleLastInsertion(
                                of: track, sourceStart: insertionTime,
                                sourceDuration: duration, targetDuration: targetDuration)
                        } catch {
                            // 音轨短于片段源区间（防御）：该段补静音占位，不阻断视频预览。
                            track.insertEmptyTimeRange(
                                CMTimeRange(start: CMTime(seconds: insertionTime,
                                                          preferredTimescale: Self.buildTimescale),
                                            duration: CMTime(seconds: targetDuration,
                                                             preferredTimescale: Self.buildTimescale)))
                        }
                        audioCursor = insertionTime + targetDuration
                    } else {
                        track.insertEmptyTimeRange(
                            CMTimeRange(start: CMTime(seconds: audioCursor,
                                                      preferredTimescale: Self.buildTimescale),
                                        duration: CMTime(seconds: targetDuration,
                                                         preferredTimescale: Self.buildTimescale)))
                        audioCursor = cursor + targetDuration
                    }
                }
            } else if let track = ensureAudioTrack() {
                appendAudioGap(until: cursor)
                track.insertEmptyTimeRange(
                    CMTimeRange(start: CMTime(seconds: audioCursor, preferredTimescale: Self.buildTimescale),
                                duration: CMTime(seconds: targetDuration,
                                                 preferredTimescale: Self.buildTimescale)))
                audioCursor = cursor + targetDuration
            }
            expectedStart = cursor + targetDuration
        }

        // 最终对齐自检（Minor 1：取整/轨末修正不得静默漂移超过 1ms）。
        let actualDuration = videoTrack.timeRange.duration.seconds
        if abs(actualDuration - document.outputDuration) > 1e-3 {
            NSLog("多源预览：合成时长 %.6fs 与成品时长 %.6fs 偏差超过 1e-3s",
                  actualDuration, document.outputDuration)
        }
        return composition
    }

    /// 来源轨道上下文（缓存条目）。
    private struct SourceInfo {
        let asset: AVURLAsset
        let videoTrack: AVAssetTrack?
        let audioTrack: AVAssetTrack?
        let duration: TimeInterval
    }

    /// 把刚插入到 `sourceStart` 的段缩放为 `targetDuration`（speed ≠ 1 / 取整补偿）。
    private static func scaleLastInsertion(of track: AVMutableCompositionTrack,
                                           sourceStart: TimeInterval,
                                           sourceDuration: TimeInterval,
                                           targetDuration: TimeInterval) {
        guard sourceDuration > 0, targetDuration > 0,
              abs(sourceDuration - targetDuration) > 1e-9 else { return }
        track.scaleTimeRange(
            CMTimeRange(
                start: CMTime(seconds: sourceStart, preferredTimescale: Self.buildTimescale),
                duration: CMTime(seconds: sourceDuration, preferredTimescale: Self.buildTimescale)),
            toDuration: CMTime(seconds: targetDuration, preferredTimescale: Self.buildTimescale))
    }

    /// 轨道可视尺寸（preferredTransform 归位后的包围盒）。
    private static func orientedSize(of track: AVAssetTrack) async -> CGSize? {
        guard let natural = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else { return nil }
        let rect = CGRect(origin: .zero, size: natural).applying(transform)
        let size = CGSize(width: abs(rect.width), height: abs(rect.height))
        guard size.width > 0, size.height > 0 else { return nil }
        return size
    }
}
