import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import XCTest

@testable import Hummingbird

/// OfflineZoomRenderer（P9 离线缩放渲染引擎）无头钉测：
/// - `ZoomSegment.validate`（排序 + 钳制 + 去重叠保留先者 + 非法段丢弃）；
/// - 缓入/缓出窗口与实时时长常量同源（`AutoZoomState.attackDuration` / `.releaseDuration`
///   单一真源，离线侧零复制——Task 17 钉定）+ segment 内部进度窗口语义（入点缓入、
///   出点缓出、短段窗口各收敛到段长一半）；
/// - 真实渲染小夹具：程序生成 2s@30fps 纯色 + 运动标记源（含静音 AAC 音轨）→
///   1 个 segment 渲染 → 输出时长/尺寸一致、音轨在且同为 AAC（音画时间线不动）、
///   同一探针点在恒等帧与 hold 帧取色翻转（中心区域被放大可区分）、进度 0…1 单调
///   到顶恰一次 1.0、输出命名 `<原名>_缩放.mp4`。
///
/// 渲染/编码走真实 AVAssetReader/Writer + CI：经 `context:` 缝注入软件渲染上下文
///（headless 确定性，与 PiPCompositorTests 同纪律）；GPU 路径与长片吞吐归批次真机
/// 验收。像素探针全部取中高（y = 高/2）——底帧竖直翻转口径下取色不变（夹具标记
/// 垂直居中厚条），探针只钉水平向的放大位移。夹具装配失败是测试基础设施故障，
/// 必须 XCTUnwrap 表现为失败，不得表现为 skipped（ExportCoreTests 同纪律）。
final class OfflineZoomRendererTests: XCTestCase {
    private var directory: URL!

    /// 探针取色容差（H.264 色度抽样与编码漂移；探针点深在纯色区内部，远超此容差）。
    private let colorTolerance = 0.2
    /// 夹具背景（近黑）/标记色（亮红）——探针期望值。
    private let background = (0.10, 0.10, 0.10)
    private let marker = (0.90, 0.20, 0.10)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineZoomRendererTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory, FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        directory = nil
    }

    // MARK: - ZoomSegment.validate（排序 + 钳制 + 去重叠保留先者）

    func testValidateSortsClampsAndDropsOverlaps() {
        let input = [
            ZoomSegment(start: 3.0, end: 4.0, level: 2.5, center: CGPoint(x: 0.5, y: 0.5)),
            ZoomSegment(start: 1.0, end: 2.0, level: 1.6, center: CGPoint(x: 1.4, y: -0.2)),
            // 与上一条 1.0–2.0 重叠 → 丢（重叠保留先者）
            ZoomSegment(start: 1.5, end: 2.5, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
            // start < 0 钳 0
            ZoomSegment(start: -1.0, end: 0.5, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
            // start >= end（约束不可钳）→ 丢
            ZoomSegment(start: 5.0, end: 5.0, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
            // level 就近钳档：2.5 → 1.9、1.7 → 1.6、0.5 → 1.35
            ZoomSegment(start: 6.0, end: 7.0, level: 1.7, center: CGPoint(x: 0.5, y: 0.5)),
            ZoomSegment(start: 8.0, end: 9.0, level: 0.5, center: CGPoint(x: 0.5, y: 0.5)),
            // 非有限字段（不可钳）→ 丢
            ZoomSegment(start: .nan, end: 10.0, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
        ]

        XCTAssertEqual(ZoomSegment.validate(input), [
            ZoomSegment(start: 0.0, end: 0.5, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
            ZoomSegment(start: 1.0, end: 2.0, level: 1.6, center: CGPoint(x: 1.0, y: 0.0)),
            ZoomSegment(start: 3.0, end: 4.0, level: 1.9, center: CGPoint(x: 0.5, y: 0.5)),
            ZoomSegment(start: 6.0, end: 7.0, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
            ZoomSegment(start: 8.0, end: 9.0, level: 1.35, center: CGPoint(x: 0.5, y: 0.5)),
        ], "排序 + 钳制（start ≥ 0 / level 最近档 / center 0…1）+ 重叠丢后者 + 非法段丢弃")

        // 首尾相接不算重叠（区间半开 [start, end)）
        let adjacent = ZoomSegment.validate([
            ZoomSegment(start: 1.0, end: 2.0, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
            ZoomSegment(start: 2.0, end: 3.0, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
        ])
        XCTAssertEqual(adjacent.count, 2, "半开区间：前段 end == 后段 start 不算重叠")

        // 被包含段（完全落在先者内部）同样按重叠丢弃
        let contained = ZoomSegment.validate([
            ZoomSegment(start: 0.0, end: 10.0, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
            ZoomSegment(start: 3.0, end: 4.0, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
        ])
        XCTAssertEqual(contained.map(\.start), [0.0], "内含段丢弃，保留先者")
    }

    // MARK: - 缓入缓出窗口（实时时长常量单一真源）

    func testSegmentEasingWindowMatchesLiveConstants() {
        // 单一真源断言：离线窗口常量 = AutoZoomState 实时时长常量（离线侧零复制——
        // 常量数值本身 0.25/0.4 的钉测在 AutoZoomStateTests，此处只钉「同源」）。
        XCTAssertEqual(OfflineZoomRenderer.easingInWindow, AutoZoomState.attackDuration,
                       "离线缓入窗口必须引用实时 attack 时长真源")
        XCTAssertEqual(OfflineZoomRenderer.easingOutWindow, AutoZoomState.releaseDuration,
                       "离线缓出窗口必须引用实时 release 时长真源")
        XCTAssertEqual(AutoZoomState.attackDuration, 0.25, accuracy: 1e-12)
        XCTAssertEqual(AutoZoomState.releaseDuration, 0.4, accuracy: 1e-12)

        // segment 内部进度窗口语义：线性相位位置（easeInOut 由 contentTransform 内部
        // 施加——与实时 AutoZoomState.progress 同构），入点 0 / 出点 0 = 原始画面。
        let segment = ZoomSegment(start: 1.0, end: 3.0, level: 1.6, center: CGPoint(x: 0.5, y: 0.5))
        func progress(at time: TimeInterval) -> Double {
            OfflineZoomRenderer.zoomProgress(for: segment, at: time)
        }
        XCTAssertEqual(progress(at: 0.99), 0, "段外无缩放")
        XCTAssertEqual(progress(at: 1.0), 0, "入点 = 原始画面（与实时 attack 起点同构）")
        XCTAssertEqual(progress(at: 1.0 + AutoZoomState.attackDuration), 1,
                       "缓入窗口走满即进 hold（窗口端点恰满档位）")
        XCTAssertEqual(progress(at: 1.0 + AutoZoomState.attackDuration / 2), 0.5, accuracy: 1e-9,
                       "相位线性")
        XCTAssertEqual(progress(at: 2.0), 1, "hold 中段满档位")
        XCTAssertEqual(progress(at: 3.0 - AutoZoomState.releaseDuration), 1, accuracy: 1e-9,
                       "缓出窗口起点仍满档位（端点±1e-9：0.4 非精确二进制数，减法边界 1 ulp 抖动）")
        XCTAssertEqual(progress(at: 3.0 - AutoZoomState.releaseDuration / 2), 0.5, accuracy: 1e-9,
                       "缓出相位线性")
        XCTAssertEqual(progress(at: 3.0), 0, "出点回到原始画面（与实时时间线走完同构）")
        XCTAssertEqual(progress(at: 3.01), 0, "段外无缩放")

        // 短段（时长 < 缓入 + 缓出）：窗口各收敛到段长一半，恒不重叠
        let short = ZoomSegment(start: 0.0, end: 0.2, level: 1.6, center: CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(OfflineZoomRenderer.zoomProgress(for: short, at: 0.05), 0.5, accuracy: 1e-9,
                       "短段缓入窗 = 段长一半")
        XCTAssertEqual(OfflineZoomRenderer.zoomProgress(for: short, at: 0.1), 1,
                       "短段中点恰满档位")
        XCTAssertEqual(OfflineZoomRenderer.zoomProgress(for: short, at: 0.15), 0.5, accuracy: 1e-9,
                       "短段缓出窗 = 段长一半")
    }

    // MARK: - 真实渲染小夹具（程序生成源 + 静音音轨）

    func testRenderSmallFixtureVideo() async throws {
        let sourceURL = directory.appendingPathComponent("缩放夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)

        let segments = [
            ZoomSegment(start: 0.5, end: 2.0, level: 1.9, center: CGPoint(x: 0.5, y: 0.5)),
        ]
        var progressValues: [Double] = []
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: segments,
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { progressValues.append($0) },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        // 命名与存在（T15 惯例：源同目录 <原名>_缩放.mp4）
        XCTAssertEqual(outputURL.lastPathComponent, "缩放夹具源_缩放.mp4")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path), "输出成片在盘")

        let output = AVURLAsset(url: outputURL)
        // 时长一致（音画时间线不动）
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, 2.0, accuracy: 0.05, "输出时长与源一致")
        // 视频轨：尺寸沿用源（maxHeight nil 直通）
        let outputVideoTracks = try await output.loadTracks(withMediaType: .video)
        let outputVideo = try XCTUnwrap(outputVideoTracks.first, "输出应有视频轨")
        let outputSize = try await outputVideo.load(.naturalSize)
        XCTAssertEqual(outputSize, CGSize(width: 320, height: 180), "maxHeight nil → 源分辨率直通")
        let outputVideoDuration = try await outputVideo.load(.timeRange).duration.seconds
        XCTAssertEqual(outputVideoDuration, 2.0, accuracy: 0.05, "视频轨时长与源一致")
        // 音轨 passthrough：源静音 AAC 轨 → 输出音轨在、同为 AAC、时长一致
        let outputAudioTracks = try await output.loadTracks(withMediaType: .audio)
        let outputAudio = try XCTUnwrap(outputAudioTracks.first, "源静音音轨应直通到输出")
        let descriptions = try await outputAudio.load(.formatDescriptions)
        XCTAssertFalse(descriptions.isEmpty, "音轨格式描述在")
        for description in descriptions {
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description),
                           FourCharCode(kAudioFormatMPEG4AAC), "输出音轨保持 AAC")
        }
        let outputAudioDuration = try await outputAudio.load(.timeRange).duration.seconds
        XCTAssertEqual(outputAudioDuration, 2.0, accuracy: 0.1, "音轨时间线不动")

        // 像素：恒等帧（t=3/30，段外）与 hold 帧（t=1.0，满档位）同一探针取色翻转。
        // 缩放 center (0.5, 0.5) 恒不触钳制：hold 档位 1.9 下视口 x=8px 映回底帧
        // x = 160 + (8−160)/1.9 = 80px（标记中心）；标记在恒等帧位于 x≈80px（frame 3
        // 标记中心 0.2624w）且恒等帧左侧 x=8px 为背景。
        let generator = AVAssetImageGenerator(asset: output)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let identity = try await generator.image(at: CMTime(value: 3, timescale: 30))
        let hold = try await generator.image(at: CMTime(value: 1, timescale: 1))
        try assertPixel(identity.image, x: 80, y: 90, near: marker, "恒等帧：标记在 0.25w 处")
        try assertPixel(identity.image, x: 160, y: 90, near: background, "恒等帧：中心是背景")
        try assertPixel(identity.image, x: 8, y: 90, near: background, "恒等帧：左缘是背景")
        try assertPixel(hold.image, x: 8, y: 90, near: marker, "hold 帧：0.25w 标记放大后达左缘探针")
        try assertPixel(hold.image, x: 160, y: 90, near: background, "hold 帧：中心仍为背景")
        try assertPixel(hold.image, x: 280, y: 90, near: background, "hold 帧：右缘是背景")

        // 进度契约（对齐 T15）：0…1、非空、首值 0、终值恰一次 1.0、严格递增
        XCTAssertFalse(progressValues.isEmpty, "进度回调非空")
        XCTAssertEqual(progressValues.first, 0, "首回调 0")
        XCTAssertEqual(progressValues.last, 1.0, "终值恰 1.0")
        XCTAssertTrue(progressValues.allSatisfy { $0 >= 0 && $0 <= 1 }, "全程 0…1")
        for (previous, current) in zip(progressValues, progressValues.dropFirst()) {
            XCTAssertLessThan(previous, current, "严格递增（去重后单调到顶）")
        }
    }

    // MARK: - 剪辑 v1：剪除段折叠（PTS 平移 + 命名分流 + 全剪防线）

    /// 折叠钉测：2s 夹具剪除 [0.25, 0.75)（0.5s）→ 输出时长 1.5s、命名 `_剪辑.mp4`、
    /// 音画轨时长同步折叠；像素探针证明 PTS 平移正确——输出 t 的画面 = 源 t+0.5 的
    /// 画面（运动标记位置逐点对齐，恒等直通路径）。
    func testRenderWithCutsFoldsTimelineAndRenames() async throws {
        let sourceURL = directory.appendingPathComponent("剪辑夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)

        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 0.25),
                    EditClip(sourceStart: 0.75, sourceEnd: 2.0)],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        XCTAssertEqual(outputURL.lastPathComponent, "剪辑夹具源_剪辑.mp4", "含剪除段 → `_剪辑` 命名")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path), "输出成片在盘")

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, 1.5, accuracy: 0.05, "输出时长 = 2.0 − 0.5 折叠")
        let outputVideoTracks = try await output.loadTracks(withMediaType: .video)
        let outputVideo = try XCTUnwrap(outputVideoTracks.first)
        let outputVideoDuration = try await outputVideo.load(.timeRange).duration.seconds
        XCTAssertEqual(outputVideoDuration, 1.5, accuracy: 0.05, "视频轨时长折叠")
        let outputAudioTracks = try await output.loadTracks(withMediaType: .audio)
        let outputAudio = try XCTUnwrap(outputAudioTracks.first)
        let outputAudioDuration = try await outputAudio.load(.timeRange).duration.seconds
        XCTAssertEqual(outputAudioDuration, 1.5, accuracy: 0.1, "音轨随视频同缝折叠")

        // PTS 平移像素证明：输出 t ↔ 源 t+0.5 同一画面。运动标记中心 x = (0.25 + 0.04·sin(2π·帧/60))w，
        // 帧宽条 ±0.03w——取整后探针仍居条内。
        let source = AVURLAsset(url: sourceURL)
        let generator = AVAssetImageGenerator(asset: output)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let sourceGenerator = AVAssetImageGenerator(asset: source)
        sourceGenerator.appliesPreferredTrackTransform = true
        sourceGenerator.requestedTimeToleranceBefore = .zero
        sourceGenerator.requestedTimeToleranceAfter = .zero
        for (outputTime, sourceTime) in [(0.3, 0.8), (1.0, 1.5), (1.45, 1.95)] {
            let frame = Int((sourceTime * 30).rounded(.down))
            let markerX = Int(((0.25 + 0.04 * sin(Double(frame) / 60.0 * 2 * Double.pi)) * 320).rounded())
            let outImage = try await generator.image(at: CMTime(seconds: outputTime, preferredTimescale: 600)).image
            let srcImage = try await sourceGenerator.image(at: CMTime(seconds: sourceTime, preferredTimescale: 600)).image
            try assertPixel(outImage, x: markerX, y: 90, near: marker, "输出 \(outputTime)s：标记与源 \(sourceTime)s 同位")
            try assertPixel(srcImage, x: markerX, y: 90, near: marker, "源 \(sourceTime)s：标记基准在位")
            try assertPixel(outImage, x: 300, y: 90, near: background, "输出 \(outputTime)s：右缘背景（标记不在错位处）")
        }
    }

    /// 全片被剪 → 零存活样本，startWriting 前抛 `.noRenderableSamples` 且不留半截成片
    ///（R1 F3 防线在折叠语义下的自然延伸）。
    func testRenderFullyCutSourceThrowsWithoutResidue() async throws {
        let sourceURL = directory.appendingPathComponent("全剪夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        do {
            _ = try await OfflineZoomRenderer.render(
                sourceURL: sourceURL,
                segments: [],
                clips: [], // 空片段 = 无内容保留 → noRenderableSamples
                options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
                progress: { _ in },
                context: CIContext(options: [.useSoftwareRenderer: true]))
            XCTFail("全剪必须抛 noRenderableSamples")
        } catch let error as OfflineZoomRenderer.RenderError {
            guard case .noRenderableSamples = error else {
                XCTFail("期望 noRenderableSamples，实得 \(error)")
                return
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: OfflineZoomRenderer.editedDestinationURL(for: sourceURL).path),
            "失败路径不留半截成片")
    }

    /// 变速渲染钉测（剪辑 v2·批次 4a）：2s 夹具全段 2× 速 → 成片 ≈1.0s、命名 `_剪辑.mp4`、
    /// 视频轨时长折算（音频线性重采样随速度同折——真机听感验收归批次验收清单）。
    func testRenderWithSpeedHalvesDurationAndRenames() async throws {
        let sourceURL = directory.appendingPathComponent("变速夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 2.0, speed: 2)],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))
        XCTAssertEqual(outputURL.lastPathComponent, "变速夹具源_剪辑.mp4", "变速 → `_剪辑` 命名")
        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, 1.0, accuracy: 0.05, "2× 速 → 时长减半")
        let outputVideoTracks = try await output.loadTracks(withMediaType: .video)
        let outputVideo = try XCTUnwrap(outputVideoTracks.first)
        let videoDuration = try await outputVideo.load(.timeRange).duration.seconds
        XCTAssertEqual(videoDuration, 1.0, accuracy: 0.05, "视频轨时长按速度折算")
    }

    // MARK: - R1 修复钉测（会话锚点 / 损坏源防线）

    func testRenderLateAudioHeadGapKeepsTimeline() async throws {
        // 音轨带头部空档的源（外部文件形态：音频首样本晚于视频首样本 0.5s，经
        // makeFixtureVideo(audioStartOffset:) 构造）。渲染器会话锚点取双轨首样本
        // 最小 PTS（R1 F1 修法）——本钉测锁该形态的时间线 passthrough 不变量：
        // 视频轨片头原位不压扁、音轨时间线与源逐项一致、容器时长为双轨并集。
        //
        // 平台实测注记（R1 F1 红测不可构造的根因，审阅已如实申报）：AVAssetWriter
        // 把音频头部空档结构化进容器（AAC 档转写为 elst 空编辑；LPCM-MOV 同形），
        // 但 AVAssetReader 音频解码对空编辑**从 0 起静音填充**——reader 层首音频
        // PTS 恒 = 0 = 视频首 PTS，「音频首样本晚于视频首样本」的 reader 级输入
        // 无法经 AVAssetWriter 或轨道合成构造（合成导出被拒 -11838）。锚点决策
        // 因此无 head 级红测（勿造重言），修法由装配期 min() + appends 兜底保证。
        let sourceURL = directory.appendingPathComponent("音晚源.mp4")
        try await makeFixtureVideo(at: sourceURL, audioStartOffset: 0.5)

        let sourceAsset = AVURLAsset(url: sourceURL)
        let sourceAudioTracks = try await sourceAsset.loadTracks(withMediaType: .audio)
        let sourceAudio = try XCTUnwrap(sourceAudioTracks.first, "夹具音轨在")
        let sourceAudioTimeRange = try await sourceAudio.load(.timeRange)

        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: [],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        let output = AVURLAsset(url: outputURL)
        let outputVideoTracks = try await output.loadTracks(withMediaType: .video)
        let outputVideo = try XCTUnwrap(outputVideoTracks.first, "输出应有视频轨")
        let videoTimeRange = try await outputVideo.load(.timeRange)
        XCTAssertEqual(videoTimeRange.start.seconds, 0, accuracy: 0.02,
                       "视频轨起点 = 视频首样本 PTS 0（片头原位，不被会话锚点钳走）")
        XCTAssertEqual(videoTimeRange.duration.seconds, 2.0, accuracy: 0.05,
                       "视频轨时长与源一致（片头不压扁）")
        let outputAudioTracks = try await output.loadTracks(withMediaType: .audio)
        let outputAudio = try XCTUnwrap(outputAudioTracks.first, "源音轨仍直通")
        let audioTimeRange = try await outputAudio.load(.timeRange)
        XCTAssertEqual(audioTimeRange.start.seconds, sourceAudioTimeRange.start.seconds,
                       accuracy: 0.02, "音轨起点与源一致")
        XCTAssertEqual(audioTimeRange.duration.seconds, sourceAudioTimeRange.duration.seconds,
                       accuracy: 0.1, "音轨时长与源一致（时间线不动）")
        let outputDuration = try await output.load(.duration).seconds
        let sourceDuration = try await sourceAsset.load(.duration).seconds
        XCTAssertEqual(outputDuration, sourceDuration, accuracy: 0.1,
                       "容器时长与源一致")
    }

    func testRenderCorruptSourceThrowsTypedErrorWithoutResidue() async throws {
        // 损坏源（视频轨在但解码配置 avcC 被腐蚀 → 零可解码帧）必须抛类型化错误且
        // 不留半截成片（R1 F3 防线：会话锚点装配后才 startWriting——双轨均无可解码
        // 样本时在 startWriting 前抛 `.noRenderableSamples`，「未 startWriting 就
        // finishWriting」的 ObjC 异常路径结构性不可达）。本钉测锁可观察契约：
        // 错误类型为 RenderError + 目标路径无残壳。
        let sourceURL = directory.appendingPathComponent("损坏源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        var data = try Data(contentsOf: sourceURL)
        let range = try XCTUnwrap(data.range(of: Data("avcC".utf8)), "夹具缺 avcC（H.264 配置）")
        let start = range.upperBound + 4 // avcC 头 + SPS 长度字段 → 直达 SPS 载荷
        let corruption: [UInt8] = [0xDE, 0xAD, 0xBE, 0xEF, 0xDE, 0xAD, 0xBE, 0xEF]
        for (index, byte) in corruption.enumerated() {
            data[start + index] = byte
        }
        try data.write(to: sourceURL)

        let expectedOutput = directory.appendingPathComponent("损坏源_缩放.mp4")
        try? FileManager.default.removeItem(at: expectedOutput)

        do {
            _ = try await OfflineZoomRenderer.render(
                sourceURL: sourceURL,
                segments: [],
                options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
                progress: { _ in },
                context: CIContext(options: [.useSoftwareRenderer: true]))
            XCTFail("损坏源必须抛类型化错误")
        } catch let error as OfflineZoomRenderer.RenderError {
            XCTAssertFalse(error.localizedDescription.isEmpty,
                           "类型化错误带可呈现文案：\(error.localizedDescription)")
        } catch {
            XCTFail("必须抛 RenderError 类型，实得：\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedOutput.path),
                       "失败路径不留半截成片")
    }

    // MARK: - Codable（持久化面）与输出命名

    func testSegmentCodableRoundtrip() throws {
        let segments = [
            ZoomSegment(start: 0.5, end: 2.0, level: 1.6, center: CGPoint(x: 0.25, y: 0.75)),
            ZoomSegment(start: 3.0, end: 4.5, level: 1.9, center: CGPoint(x: 1.0, y: 0.0)),
        ]
        let data = try JSONEncoder().encode(segments)
        let decoded = try JSONDecoder().decode([ZoomSegment].self, from: data)
        XCTAssertEqual(decoded, segments, "JSON 往返保真（P9 分析产物落库口径）")
    }

    func testZoomedDestinationNaming() throws {
        let source = directory.appendingPathComponent("录屏_2026-10-30_10-00-00.mp4")
        try Data("x".utf8).write(to: source)
        XCTAssertEqual(
            OfflineZoomRenderer.zoomedDestinationURL(for: source).lastPathComponent,
            "录屏_2026-10-30_10-00-00_缩放.mp4", "无冲突 → `<原名>_缩放.mp4`")

        try Data().write(to: directory.appendingPathComponent("录屏_2026-10-30_10-00-00_缩放.mp4"))
        XCTAssertEqual(
            OfflineZoomRenderer.zoomedDestinationURL(for: source).lastPathComponent,
            "录屏_2026-10-30_10-00-00_缩放 (2).mp4", "同名冲突 → 追加 (2)（nextFileURL 同款惯例）")
    }

    /// 片段输出命名（Task 10c 导出片段）：`<原名>_片段.mp4`，与 `_缩放` / `_剪辑` 同一冲突惯例
    ///（已存在 → 跳过取 " (n)"，不覆盖、不创建文件）；同目录的 `_缩放` / `_剪辑` 产物不参与
    /// `_片段` 的冲突判定（各自独立命名空间——片段导出与整片导出产物不互串）。
    func testClipDestinationURLNamingAndConflict() throws {
        let source = directory.appendingPathComponent("录屏_2026-11-29_10-00-00.mp4")
        try Data("x".utf8).write(to: source)
        XCTAssertEqual(
            OfflineZoomRenderer.clipDestinationURL(for: source).lastPathComponent,
            "录屏_2026-11-29_10-00-00_片段.mp4", "无冲突 → `<原名>_片段.mp4`")
        // 同目录既有整片导出产物（`_缩放` / `_剪辑`）不占 `_片段` 名
        try Data().write(to: directory.appendingPathComponent("录屏_2026-11-29_10-00-00_缩放.mp4"))
        try Data().write(to: directory.appendingPathComponent("录屏_2026-11-29_10-00-00_剪辑.mp4"))
        XCTAssertEqual(
            OfflineZoomRenderer.clipDestinationURL(for: source).lastPathComponent,
            "录屏_2026-11-29_10-00-00_片段.mp4", "`_缩放` / `_剪辑` 不参与 `_片段` 冲突判定")

        // 同名冲突 → 跳过已存在的 `_片段` 取 (2)；既有文件不被覆盖
        let first = directory.appendingPathComponent("录屏_2026-11-29_10-00-00_片段.mp4")
        try Data("first".utf8).write(to: first)
        XCTAssertEqual(
            OfflineZoomRenderer.clipDestinationURL(for: source).lastPathComponent,
            "录屏_2026-11-29_10-00-00_片段 (2).mp4", "同名冲突 → 追加 (2)（nextFileURL 同款惯例）")
        let second = directory.appendingPathComponent("录屏_2026-11-29_10-00-00_片段 (2).mp4")
        try Data("second".utf8).write(to: second)
        let third = OfflineZoomRenderer.clipDestinationURL(for: source)
        XCTAssertEqual(third.lastPathComponent, "录屏_2026-11-29_10-00-00_片段 (3).mp4", "逐个跳过已存在")
        XCTAssertFalse(FileManager.default.fileExists(atPath: third.path), "命名助手不创建文件")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "first", "既有 `_片段` 未被覆盖")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "second", "既有 `_片段 (2)` 未被覆盖")
    }

    /// `render(destinationURL:)` 目标覆盖（Task 10c）：传了 → 产物落该地址、既有命名地址不被
    /// 占用、命名分流（`_剪辑` / `_缩放`）不参与、渲染语义不变；失败路径同样在覆盖地址上不留
    /// 半截成片。不传 → 既有命名逐位不变。
    func testRenderHonorsDestinationURLOverride() async throws {
        let sourceURL = directory.appendingPathComponent("目标覆盖夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let options = ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264)
        let software = CIContext(options: [.useSoftwareRenderer: true])

        // 含剪辑痕迹（2× 速）+ 覆盖地址 → 仍落覆盖地址（命名分流让位），时长按速度折算
        let overrideEdited = directory.appendingPathComponent("片段剪辑.mp4")
        let editedOutput = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 2.0, speed: 2)],
            destinationURL: overrideEdited,
            options: options, progress: { _ in }, context: software)
        XCTAssertEqual(editedOutput, overrideEdited, "传 destinationURL → 产物就在该地址")
        XCTAssertTrue(FileManager.default.fileExists(atPath: overrideEdited.path), "覆盖地址成片在盘")
        let editedDuration = try await AVURLAsset(url: editedOutput).load(.duration).seconds
        XCTAssertEqual(editedDuration, 1.0, accuracy: 0.05, "覆盖地址不改渲染语义（2× 速 → 时长减半）")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: OfflineZoomRenderer.editedDestinationURL(for: sourceURL).path),
            "既有 `_剪辑` 命名地址不被占用")

        // 不传 → 既有命名逐位不变：纯缩放段 `_缩放`；含剪辑痕迹 `_剪辑`
        let zoomed = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [],
            options: options, progress: { _ in }, context: software)
        XCTAssertEqual(zoomed.lastPathComponent, "目标覆盖夹具源_缩放.mp4", "不传 → 纯缩放段 `_缩放` 命名不变")
        let edited = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 2.0, speed: 2)],
            options: options, progress: { _ in }, context: software)
        XCTAssertEqual(edited.lastPathComponent, "目标覆盖夹具源_剪辑.mp4", "不传 → 含剪辑痕迹 `_剪辑` 命名不变")

        // 失败路径（全剪 → noRenderableSamples）：覆盖地址上不留半截成片
        let overrideFailed = directory.appendingPathComponent("片段失败.mp4")
        do {
            _ = try await OfflineZoomRenderer.render(
                sourceURL: sourceURL, segments: [], clips: [],
                destinationURL: overrideFailed,
                options: options, progress: { _ in }, context: software)
            XCTFail("全剪必须抛 noRenderableSamples")
        } catch let error as OfflineZoomRenderer.RenderError {
            guard case .noRenderableSamples = error else {
                XCTFail("期望 noRenderableSamples，实得 \(error)")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: overrideFailed.path), "失败路径不留半截成片")
    }

    /// 生产渲染缝真转发目标地址（Task 10c 评审留下的覆盖缺口）：`ZoomRendering` 的
    /// destinationURL 变体在协议里是**要求**（存在 existential 调用须动态派发到具体
    /// witness），`OfflineZoomRendererService` 覆写它并真转发到渲染器。这层覆写是
    /// 「导出片段」在生产落到调用方地址（`<原名>_片段.mp4`）的唯一保障——被当成冗余
    /// 删掉时既有测试全都不会红（它们直接调 `OfflineZoomRenderer.render`，绕过缝）。
    /// 本钉测走 existential → 生产实现 → 真实夹具渲染，断言产物就在目标地址、且未回落
    /// 到既有命名分流。
    func testProductionSeamForwardsDestinationURL() async throws {
        let sourceURL = directory.appendingPathComponent("缝转发夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let seam: ZoomRendering = OfflineZoomRendererService()
        let destination = directory.appendingPathComponent("缝转发目标.mp4")

        let output = try await seam.render(
            sourceURL: sourceURL, segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 2.0)],
            keyframes: [], transitions: [:], transform: .identity, adjust: .identity,
            blendMode: .normal, destinationURL: destination,
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in })

        XCTAssertEqual(output, destination, "生产缝必须把 destinationURL 真转发到渲染器")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path),
                      "产物就在目标地址（不是既有命名地址）")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: OfflineZoomRenderer.editedDestinationURL(for: sourceURL).path),
            "未回落到既有 `_剪辑` 命名分流")
        let duration = try await AVURLAsset(url: output).load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 0.05, "转发目标地址不改渲染语义")
    }

    // MARK: - 原声音量接线（Task 18b：render(sourceVolume:) → 两条音频路径）

    /// `render` 的原声音量随两条音频路径生效（Task 18b 既有缺陷修复）：变速 clips（速度 ≠ 1）
    /// → 整条音轨走离线渲染器（pitch 路径按 `editDocument.sourceVolume` 逐帧增益）；原速
    ///（无 clips = 全程恒等直通）→ reader PCM 包路径（appendAudio 既有 sourceVolume ×
    /// `scaledAudioSample` 逐包缩放——本次只接参数穿透，消费面此前已在线）。断言：
    /// sourceVolume 0.5 → 输出中段探针幅值 ≈ 半振幅（对照 1.0，同位对比消掉 AAC 编码噪声）；
    /// 0 = 消除原声（探针全静音）。探针取成片中段，离两端 ≥ 0.2s（AAC 重编码边缘糊开口径）
    /// 且在 0.5s 自动淡入淡出窗外。
    func testRenderSourceVolumeScalesAudioAmplitudeOnBothPaths() async throws {
        let options = ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264)
        let software = CIContext(options: [.useSoftwareRenderer: true])

        // pitch 路径：[0,2) 速度 2 → 成片 1s；探针 0.5s（淡入淡出窗外）
        let pitchSource = directory.appendingPathComponent("音量夹具变速源.mp4")
        try await makeFixtureVideo(at: pitchSource, toneAmplitude: 0.5)
        let pitchFull = try await OfflineZoomRenderer.render(
            sourceURL: pitchSource, segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 2.0, speed: 2)],
            sourceVolume: 1.0, destinationURL: directory.appendingPathComponent("变速满音量.mp4"),
            options: options, progress: { _ in }, context: software)
        let pitchHalf = try await OfflineZoomRenderer.render(
            sourceURL: pitchSource, segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 2.0, speed: 2)],
            sourceVolume: 0.5, destinationURL: directory.appendingPathComponent("变速半音量.mp4"),
            options: options, progress: { _ in }, context: software)
        let pitchMuted = try await OfflineZoomRenderer.render(
            sourceURL: pitchSource, segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 2.0, speed: 2)],
            sourceVolume: 0, destinationURL: directory.appendingPathComponent("变速静音.mp4"),
            options: options, progress: { _ in }, context: software)
        let pitchFullWave = await OfflineZoomRenderer.sampleWaveform(
            sourceURL: pitchFull, bucketSeconds: 0.05)
        let pitchHalfWave = await OfflineZoomRenderer.sampleWaveform(
            sourceURL: pitchHalf, bucketSeconds: 0.05)
        let pitchMutedWave = await OfflineZoomRenderer.sampleWaveform(
            sourceURL: pitchMuted, bucketSeconds: 0.05)
        let pitchPeak = peak(at: 0.5, in: pitchFullWave)
        XCTAssertGreaterThan(pitchPeak, 0.25, "pitch 路径基线有声（夹具 440Hz × 0.5）")
        XCTAssertEqual(peak(at: 0.5, in: pitchHalfWave), pitchPeak / 2, accuracy: 0.06,
                       "pitch 路径：sourceVolume 0.5 ≈ 半振幅")
        XCTAssertLessThan(peak(at: 0.5, in: pitchMutedWave), 0.02,
                          "pitch 路径：sourceVolume 0 = 消除原声")

        // reader PCM 路径：无 clips（原速直通）→ 成片 2s；探针 1.0s
        let readerSource = directory.appendingPathComponent("音量夹具原速源.mp4")
        try await makeFixtureVideo(at: readerSource, toneAmplitude: 0.5)
        let readerFull = try await OfflineZoomRenderer.render(
            sourceURL: readerSource, segments: [], sourceVolume: 1.0,
            destinationURL: directory.appendingPathComponent("原速满音量.mp4"),
            options: options, progress: { _ in }, context: software)
        let readerHalf = try await OfflineZoomRenderer.render(
            sourceURL: readerSource, segments: [], sourceVolume: 0.5,
            destinationURL: directory.appendingPathComponent("原速半音量.mp4"),
            options: options, progress: { _ in }, context: software)
        let readerMuted = try await OfflineZoomRenderer.render(
            sourceURL: readerSource, segments: [], sourceVolume: 0,
            destinationURL: directory.appendingPathComponent("原速静音.mp4"),
            options: options, progress: { _ in }, context: software)
        let readerFullWave = await OfflineZoomRenderer.sampleWaveform(
            sourceURL: readerFull, bucketSeconds: 0.05)
        let readerHalfWave = await OfflineZoomRenderer.sampleWaveform(
            sourceURL: readerHalf, bucketSeconds: 0.05)
        let readerMutedWave = await OfflineZoomRenderer.sampleWaveform(
            sourceURL: readerMuted, bucketSeconds: 0.05)
        let readerPeak = peak(at: 1.0, in: readerFullWave)
        XCTAssertGreaterThan(readerPeak, 0.25, "reader 路径基线有声（夹具 440Hz × 0.5）")
        XCTAssertEqual(peak(at: 1.0, in: readerHalfWave), readerPeak / 2, accuracy: 0.06,
                       "reader PCM 路径：sourceVolume 0.5 ≈ 半振幅")
        XCTAssertLessThan(peak(at: 1.0, in: readerMutedWave), 0.02,
                          "reader PCM 路径：sourceVolume 0 = 消除原声")
    }

    /// 生产渲染缝真转发原声音量（Task 18b，destinationURL 同款覆盖缺口缝）：`ZoomRendering`
    /// 的 sourceVolume 变体是协议要求（existential 调用动态派发到具体 witness），
    /// `OfflineZoomRendererService` 覆写它并真转发到渲染器——被当成冗余删掉时，假件层的
    /// 透传钉测（RecordingListViewModelTests）全绿（它们不经生产实现）。本钉测走
    /// existential → 生产实现 → 真实夹具渲染：sourceVolume 0 → 输出音轨探针全静音
    ///（消除原声落到成片的硬证明；转发被丢则输出满幅、探针响亮变红）。
    func testProductionSeamForwardsSourceVolume() async throws {
        let sourceURL = directory.appendingPathComponent("音量缝转发夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL, toneAmplitude: 0.5)
        let seam: ZoomRendering = OfflineZoomRendererService()
        let destination = directory.appendingPathComponent("音量缝转发目标.mp4")

        let output = try await seam.render(
            sourceURL: sourceURL, segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 2.0)],
            keyframes: [], transitions: [:], transform: .identity, adjust: .identity,
            blendMode: .normal, destinationURL: destination, sourceVolume: 0,
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in })

        XCTAssertEqual(output, destination, "生产缝把 destinationURL 真转发（同既有钉测口径）")
        let waveform = await OfflineZoomRenderer.sampleWaveform(sourceURL: output, bucketSeconds: 0.05)
        XCTAssertGreaterThanOrEqual(waveform.count, 40, "波形覆盖整条成片")
        for probe in [0.3, 1.0, 1.7] {
            XCTAssertLessThan(peak(at: probe, in: waveform), 0.02,
                              "sourceVolume 0 经生产缝生效：\(probe)s 处静音（消除原声）")
        }
    }

    // MARK: - R1 F2 看门狗（waitForInputReady 提参缝，headless 毫秒级档）

    /// isReady 即真 → 立即返回不 sleep 不抛（生产默认参数走同一主体）。
    func testWatchdogReturnsImmediatelyWhenInputReady() async throws {
        try await OfflineZoomRenderer.waitForInputReady(
            mediaType: "video",
            isReady: { true },
            writerStatus: { .unknown },
            writerError: { nil })
    }

    /// isReady 恒假 → 超时转 `appendInputStalled`（mediaType 透传），不无限挂起
    /// （macOS 27 跨轨饿死形态的类型化出口）。
    func testWatchdogTimesOutWithAppendInputStalled() async throws {
        do {
            try await OfflineZoomRenderer.waitForInputReady(
                mediaType: "audio",
                isReady: { false },
                writerStatus: { .unknown },
                writerError: { nil },
                timeout: 0.05,
                pollIntervalNanoseconds: 1_000_000)
            XCTFail("恒不受理必须超时抛 appendInputStalled")
        } catch let error as OfflineZoomRenderer.RenderError {
            guard case .appendInputStalled(let mediaType) = error, mediaType == "audio" else {
                XCTFail("期望 appendInputStalled(mediaType: \"audio\")，实得 \(error)")
                return
            }
        }
    }

    /// 等待途中 writer 失败 → 先于超时立即转 `writerFailed`（携带 status 与底层错误）。
    func testWatchdogThrowsWriterFailedWhenWriterFailsMidWait() async throws {
        let underlying = NSError(domain: "OfflineZoomRendererTests", code: 42)
        do {
            try await OfflineZoomRenderer.waitForInputReady(
                mediaType: "video",
                isReady: { false },
                writerStatus: { .failed },
                writerError: { underlying },
                timeout: 30,
                pollIntervalNanoseconds: 1_000_000)
            XCTFail("writer 失败必须立即抛 writerFailed，不得等满超时")
        } catch let error as OfflineZoomRenderer.RenderError {
            guard case .writerFailed(let status, let wrapped) = error,
                  status == .failed,
                  (wrapped as NSError?)?.code == 42 else {
                XCTFail("期望 writerFailed(status: .failed, underlying)，实得 \(error)")
                return
            }
        }
    }

    // MARK: - 夹具装配（测试基础设施，失败即测试失败）

    /// 程序生成 2s@30fps 320×180 源：近黑背景 + 亮红运动标记（x 向 sin 摆动，帧间可辨）
    /// + 静音 AAC 立体声音轨（44.1kHz）。标记为垂直居中厚条（探针中高免翻转口径），
    /// 水平中心 x = (0.25 + 0.04·sin(2π·帧/60))w——frame 3 ≈ 0.2624w、frame 30 恰 0.25w。
    /// - Parameters:
    ///   - audioStartOffset: 音轨首样本 PTS 偏移（默认 0 = 音画同起；≠ 0 时音轨相对
    ///     视频后移 0.5s 量级的外部文件形态）。平台注记：AVAssetWriter 会把该头部
    ///     空档结构化进容器（AAC 档转写为 elst 空编辑——结构在容器里，解码层从 0
    ///     静音填充），音轨 timeRange 仍自容器起点起算（空档含在内）。
    private func makeFixtureVideo(
        at url: URL, audioStartOffset: TimeInterval = 0,
        toneAmplitude: Float = 0,
        fill: (Double, Double, Double) = (0.10, 0.10, 0.10),
        splitFill: (Double, Double, Double)? = nil,
        width: Int = 320, height: Int = 180,
        duration: TimeInterval = 2.0,
        audioSeconds: TimeInterval? = nil
    ) async throws {
        let fps = 30
        // 视频段数 = duration 秒（每段 0.1s = 3 帧 @30fps）；音频段数：默认铺满视频；
        // audioSeconds 非 nil → 只写到该时长（模拟音轨短于视频）。
        let videoChunks = max(1, Int((duration / 0.1).rounded(.up)))
        let audioChunks = audioSeconds.map {
            min(videoChunks, max(0, Int(($0 / 0.1).rounded(.up))))
        } ?? videoChunks
        // 3 帧 @30fps = 0.1s = 每段 4410 帧 @44.1kHz
        // toneAmplitude > 0 → 音轨改铺 440Hz 正弦（Task 8 静音窗钉测需有声源；默认仍全零静音）

        let writer = try AVAssetWriter(url: url, fileType: .mp4)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        // realtime 档（AssetWriterSession 同款）：非实时档 + 双轨全量先写一路会被
        // 跨轨配速饿死（isReadyForMoreMediaData 永不复位——本任务实测）；无丢帧由
        // 「同一像素缓冲追加未受理即小睡重试」保证，不靠 isReady 预判。
        videoInput.expectsMediaDataInRealTime = true
        XCTAssertTrue(writer.canAdd(videoInput), "夹具视频输入装配失败")
        writer.add(videoInput)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])

        // 音频输入（AAC）：静音 PCM 直写由 writer 编码
        let sampleRate = 44100.0
        let audioFormat = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
            "夹具音频格式创建失败")
        var asbd = audioFormat.streamDescription.pointee
        var descriptionOut: CMFormatDescription?
        XCTAssertEqual(
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &descriptionOut),
            noErr, "夹具音频格式描述创建失败")
        let audioDescription = try XCTUnwrap(descriptionOut, "夹具音频格式描述不可用")
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ])
        audioInput.expectsMediaDataInRealTime = true
        XCTAssertTrue(writer.canAdd(audioInput), "夹具音频输入装配失败")
        writer.add(audioInput)

        XCTAssertTrue(writer.startWriting(), "夹具 writer 启动失败")
        // 夹具默认音画起点均为 0：会话时间轴直接锚 0（AssetWriterSession 首样本锚定同款
        // 纪律——macOS 27 上不 startSession 追加像素缓冲直接抛 NSInternalInconsistencyException）
        writer.startSession(atSourceTime: .zero)

        // isReady 轮询到受理再追加（无丢帧）；20s 仍不受理（= 饿死）按夹具故障失败，
        // 不挂死测试。realtime 档下 isReady 仅取决于本轨编码队列，跨轨不配速。
        struct FixtureWriteFailure: Error {}
        func waitForReady(_ input: AVAssetWriterInput, what: String) throws {
            var waited = 0
            while !input.isReadyForMoreMediaData {
                guard writer.status != .failed, waited < 10_000 else {
                    XCTFail("\(what) 长期未受理（status=\(writer.status.rawValue)）：\(String(describing: writer.error))")
                    throw FixtureWriteFailure()
                }
                waited += 1
                Thread.sleep(forTimeInterval: 0.002)
            }
        }

        // 视频帧与静音段按时间线交错写（3 帧 @30fps = 0.1s = 4410 帧 @44.1kHz）。
        let framesPerChunk = 4410
        for chunk in 0..<videoChunks {
            for frame in (chunk * 3)..<(chunk * 3 + 3) {
                let buffer = try XCTUnwrap(makePixelBuffer(width: width, height: height),
                                           "夹具像素缓冲创建失败")
                try drawFixtureFrame(index: frame, into: buffer,
                                     width: CGFloat(width), height: CGFloat(height),
                                     fill: fill, splitFill: splitFill)
                let pts = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))
                try waitForReady(videoInput, what: "夹具帧 \(frame)")
                XCTAssertTrue(
                    adaptor.append(buffer, withPresentationTime: pts),
                    "夹具帧 \(frame) 写入失败：\(String(describing: writer.error))")
            }
            guard chunk < audioChunks else { continue }
            let pcm = try XCTUnwrap(
                AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(framesPerChunk)),
                "夹具 PCM 缓冲创建失败")
            pcm.frameLength = AVAudioFrameCount(framesPerChunk)
            for index in 0..<framesPerChunk {
                // 相位按全局样本序连续（跨段不跳变）；双声道同相
                let value = toneAmplitude > 0
                    ? toneAmplitude * Float(sin(2 * Double.pi * 440 * Double(chunk * framesPerChunk + index) / sampleRate))
                    : 0
                pcm.floatChannelData![0][index] = value
                pcm.floatChannelData![1][index] = value
            }
            let pts = CMTime(value: CMTimeValue(audioStartOffset * sampleRate) + CMTimeValue(chunk * framesPerChunk),
                             timescale: CMTimeScale(sampleRate))
            let sample = try XCTUnwrap(
                AudioSampleBridge.makeSampleBuffer(
                    pcm: pcm, skipFrames: 0, pts: pts, formatDescription: audioDescription),
                "夹具音频样本打包失败")
            try waitForReady(audioInput, what: "夹具音段 \(chunk)")
            XCTAssertTrue(audioInput.append(sample),
                          "夹具音段 \(chunk) 写入失败：\(String(describing: writer.error))")
        }
        videoInput.markAsFinished()
        audioInput.markAsFinished()

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            XCTFail("夹具成片失败（status=\(writer.status.rawValue)）：\(String(describing: writer.error))")
            return
        }
    }

    private func makePixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        // XCTUnwrap 的失败即测试失败（夹具故障不得表现为 skipped）
        return try XCTUnwrap(status == kCVReturnSuccess ? buffer : nil,
                             "夹具像素缓冲创建失败（status=\(status)）")
    }

    /// 单帧绘制：背景铺满 + 标记矩形（几何口径见 makeFixtureVideo 注释）。
    /// BGRA 缓冲配 little-endian premultipliedFirst 位图（与 PiPCompositorTests 取色口径同族）。
    private func drawFixtureFrame(index: Int, into buffer: CVPixelBuffer,
                                  width: CGFloat, height: CGFloat,
                                  fill: (Double, Double, Double) = (0.10, 0.10, 0.10),
                                  splitFill: (Double, Double, Double)? = nil) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let context = try XCTUnwrap(
            CGContext(
                data: CVPixelBufferGetBaseAddress(buffer),
                width: CVPixelBufferGetWidth(buffer),
                height: CVPixelBufferGetHeight(buffer),
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue),
            "夹具 CGContext 创建失败")
        context.setFillColor(CGColor(red: fill.0, green: fill.1, blue: fill.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // 垂直双色（下半/上半各一色）：跨源纵横比归一钉测用（等比误缩放会把画面压成
        // 单色区，探针两行同色即可判别）。
        if let splitFill {
            context.setFillColor(CGColor(
                red: splitFill.0, green: splitFill.1, blue: splitFill.2, alpha: 1))
            context.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
        }
        let phase = Double(index) / 60.0 * 2 * Double.pi
        let markerCenterX = (0.25 + 0.04 * sin(phase)) * width
        context.setFillColor(CGColor(red: marker.0, green: marker.1, blue: marker.2, alpha: 1))
        context.fill(CGRect(x: markerCenterX - 0.03 * width, y: 0.35 * height,
                            width: 0.06 * width, height: 0.30 * height))
    }

    // MARK: - 像素探针

    /// 读取画面 (x, y) 处像素（y 以内存行计——探针恒取中高行，竖直翻转口径下取值不变）。
    private func pixelComponents(of image: CGImage, x: Int, y: Int) throws -> (Double, Double, Double) {
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            "探针 CGContext 创建失败")
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try XCTUnwrap(context.data, "探针位图数据不可用")
        let row = data.assumingMemoryBound(to: UInt8.self).advanced(by: y * context.bytesPerRow)
        let pixel = row.advanced(by: x * 4)
        return (Double(pixel[0]) / 255.0, Double(pixel[1]) / 255.0, Double(pixel[2]) / 255.0)
    }

    private func assertPixel(_ image: CGImage, x: Int, y: Int, near expected: (Double, Double, Double),
                             _ message: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try pixelComponents(of: image, x: x, y: y)
        XCTAssertLessThanOrEqual(abs(actual.0 - expected.0), colorTolerance, "\(message)：红通道", file: file, line: line)
        XCTAssertLessThanOrEqual(abs(actual.1 - expected.1), colorTolerance, "\(message)：绿通道", file: file, line: line)
        XCTAssertLessThanOrEqual(abs(actual.2 - expected.2), colorTolerance, "\(message)：蓝通道", file: file, line: line)
    }


    /// 画面变换渲染钉测（剪映 02.png 画面面板）：缩放 0.5 → 四周填黑、中心内容仍在。
    func testRenderScaleTransformFillsCornersBlack() async throws {
        let sourceURL = directory.appendingPathComponent("变换夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 2)],
            keyframes: [],
            transitions: [:],
            transform: EditTransform(scale: 0.5),
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))
        let output = AVURLAsset(url: outputURL)
        let generator = AVAssetImageGenerator(asset: output)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame = try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        let corner = try pixelComponents(of: frame, x: 5, y: 5)
        XCTAssertLessThan(corner.0, 0.03, "缩放后角落填黑（红）")
        XCTAssertLessThan(corner.1, 0.03, "缩放后角落填黑（绿）")
        XCTAssertLessThan(corner.2, 0.03, "缩放后角落填黑（蓝）")
        try assertPixel(frame, x: 150, y: 170, near: background, "中心内容仍在")
    }


    /// 画面调整渲染钉测：亮度 +0.25 → 背景由 0.10 提亮（>0.25）。
    func testRenderBrightnessAdjust() async throws {
        let sourceURL = directory.appendingPathComponent("调整夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 2)],
            keyframes: [], transitions: [:],
            transform: .identity, adjust: EditAdjust(brightness: 0.25),
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: outputURL))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame = try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        let pixel = try pixelComponents(of: frame, x: 150, y: 170)
        XCTAssertGreaterThan(pixel.0, 0.25, "亮度 +0.25 后背景提亮")
    }

    /// 画面变换钉测（02.png Task 6）：非等比 scaleY / flipH / 混合模式——
    /// `applyingFrameTransform` 纯函数直测（程序生成非对称输入 + 软件 CIContext 渲染 +
    /// 像素探针，同文件夹具/取色纪律）。CI 坐标系 y 向上、探针 y 以内存行计
    ///（64px 高：行 r ↔ CI y = 64−r），纵向断言坐标已按此换算。
    func testApplyingFrameTransformNonUniformFlipBlend() throws {
        let canvas = CGRect(x: 0, y: 0, width: 64, height: 64)
        // 输入 A：左半白 / 右半黑（水平非对称——flipH/blend 探针）
        let leftWhite = CIImage(color: .white)
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 64))
            .composited(over: CIImage(color: .black).cropped(to: canvas))
        // 输入 B：上半白 / 下半黑（垂直非对称——scaleY 探针）
        let topWhite = CIImage(color: .white)
            .cropped(to: CGRect(x: 0, y: 32, width: 64, height: 32))
            .composited(over: CIImage(color: .black).cropped(to: canvas))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        func render(_ image: CIImage) throws -> CGImage {
            try XCTUnwrap(context.createCGImage(image, from: canvas), "软件 CI 渲染失败")
        }

        // 基线（恒等）：左白右黑
        let baseline = try render(OfflineZoomRenderer.applyingFrameTransform(leftWhite, transform: .identity))
        try assertPixel(baseline, x: 8, y: 32, near: (1, 1, 1), "基线：左半白")
        try assertPixel(baseline, x: 56, y: 32, near: (0, 0, 0), "基线：右半黑")
        // flipH → 水平镜像：左右颠倒
        let flipped = try render(OfflineZoomRenderer.applyingFrameTransform(
            leftWhite, transform: EditTransform(flipH: true)))
        try assertPixel(flipped, x: 8, y: 32, near: (0, 0, 0), "flipH：左半变黑（原右半）")
        try assertPixel(flipped, x: 56, y: 32, near: (1, 1, 1), "flipH：右半变白（原左半）")

        // scaleY=0.5（scale=1）→ 纵向压半：内容带 CI y ∈ [16,48)，白带 CI y ∈ [32,48)
        //（↔ 内存行 [16,32)），上下各 1/4 空出；横向仍铺满（非等比）。
        let squashed = try render(OfflineZoomRenderer.applyingFrameTransform(
            topWhite, transform: EditTransform(scale: 1, scaleY: 0.5)))
        try assertPixel(squashed, x: 8, y: 24, near: (1, 1, 1), "scaleY：左缘仍白（横向未缩）")
        try assertPixel(squashed, x: 32, y: 8, near: (0, 0, 0), "scaleY：顶 1/4 空出")
        try assertPixel(squashed, x: 32, y: 56, near: (0, 0, 0), "scaleY：底 1/4 空出")
        // uniform scale=0.5 对照（同一输入）：横向也缩 → 左缘同位探针变黑，
        // 与 squashed 的白即非等比差异证明。
        let uniform = try render(OfflineZoomRenderer.applyingFrameTransform(
            topWhite, transform: EditTransform(scale: 0.5)))
        try assertPixel(uniform, x: 8, y: 24, near: (0, 0, 0), "uniform：左缘空出（横向缩进对照）")
        try assertPixel(uniform, x: 24, y: 24, near: (1, 1, 1), "uniform：内容仍在（仅缩小）")

        // blend .multiply 对黑底 → 输出 ≠ normal（乘黑全黑；normal 保持内容）
        let blendNormal = try render(OfflineZoomRenderer.applyingFrameTransform(leftWhite, transform: .identity))
        let blended = try render(OfflineZoomRenderer.applyingFrameTransform(
            leftWhite, transform: .identity, blend: .multiply))
        try assertPixel(blendNormal, x: 16, y: 32, near: (1, 1, 1), "normal：内容原样")
        try assertPixel(blended, x: 16, y: 32, near: (0, 0, 0), "multiply：乘黑底变黑（≠ normal）")
        try assertPixel(blended, x: 48, y: 32, near: (0, 0, 0), "multiply：右半仍黑")
    }

    /// 评审 E（导出几何修正）：位置偏移必须在**画布坐标系**（镜像/旋转/缩放之后）施加，
    /// 与预览 `.offset`（最外层修饰符）同口径。flipH 下 offsetX 不得反向，偏移量不随
    /// 旋转/缩放改变。旧实现 offset 在 rotated/scaledBy 之前施加，会被镜像/旋转带偏。
    func testFrameTransformOffsetAppliesInCanvasSpace() throws {
        let canvas = CGRect(x: 0, y: 0, width: 200, height: 100)
        // 画布中心 2×2 白点（对称内容：镜像/旋转/缩放都不改变其中心，只由 offset 移动）
        let dot = CIImage(color: .white)
            .cropped(to: CGRect(x: 99, y: 49, width: 2, height: 2))
            .composited(over: CIImage(color: .black).cropped(to: canvas))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        func centroid(_ transform: EditTransform) throws -> (x: Double, y: Double) {
            let output = OfflineZoomRenderer.applyingFrameTransform(dot, transform: transform)
            let image = try XCTUnwrap(context.createCGImage(output, from: canvas), "软件 CI 渲染失败")
            let probe = try XCTUnwrap(CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), "探针位图创建失败")
            probe.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let data = try XCTUnwrap(probe.data, "探针位图数据不可用")
                .assumingMemoryBound(to: UInt8.self)
            var sumX = 0.0, sumY = 0.0, total = 0.0
            for y in 0..<image.height {
                let row = data.advanced(by: y * probe.bytesPerRow)
                for x in 0..<image.width {
                    let pixel = row.advanced(by: x * 4)
                    let brightness = (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / 3
                    guard brightness > 32 else { continue }
                    sumX += Double(x) * brightness
                    sumY += Double(y) * brightness
                    total += brightness
                }
            }
            XCTAssertGreaterThan(total, 0, "变换结果应有可见内容")
            return (sumX / total, sumY / total)
        }

        var offset = EditTransform()
        offset.offsetX = 0.2
        let plain = try centroid(offset)
        var mirrored = offset
        mirrored.flipH = true
        let flipped = try centroid(mirrored)
        var scaledRotated = offset
        scaledRotated.scale = 1.8
        scaledRotated.rotationDegrees = 30
        let transformed = try centroid(scaledRotated)

        let expectedX = Double(canvas.midX) + 0.2 * Double(canvas.width) // 140
        XCTAssertEqual(plain.x, expectedX, accuracy: 1.0, "offsetX 在画布坐标系右移 40px")
        XCTAssertEqual(flipped.x, expectedX, accuracy: 1.0,
                       "flipH 下偏移方向不变（旧实现会变成 −40px）")
        XCTAssertEqual(transformed.x, expectedX, accuracy: 1.5,
                       "旋转/缩放不改变画布坐标系的偏移量")
        XCTAssertEqual(flipped.y, plain.y, accuracy: 1.0, "翻转不改纵向位置")
    }

    /// 黑场转场集成钉测（批次 4c-2 Task B）：2s 夹具切两 clip、缝 1 处挂黑场 0.4s
    ///（窗口 [0.8,1.2)）——窗口中点输出帧应接近全黑，窗口外保持正常画面。
    func testRenderBlackTransitionDarkensMidpoint() async throws {
        let sourceURL = directory.appendingPathComponent("黑场夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 1, sourceEnd: 2)],
            keyframes: [],
            transitions: [1: EditTransition(kind: .black, duration: 0.4)],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))
        XCTAssertEqual(outputURL.lastPathComponent, "黑场夹具源_剪辑.mp4", "转场 = 剪辑痕迹 → _剪辑")
        let output = AVURLAsset(url: outputURL)
        let duration = try await output.load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 0.05, "转场不改变总时长")
        let generator = AVAssetImageGenerator(asset: output)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let midpoint = try await generator.image(at: CMTime(seconds: 1.0, preferredTimescale: 600)).image
        let middlePixel = try pixelComponents(of: midpoint, x: 160, y: 90)
        XCTAssertLessThan(middlePixel.0, 0.06, "窗口中点：背景被压到近黑（红通道）")
        XCTAssertLessThan(middlePixel.1, 0.06, "窗口中点：绿通道")
        XCTAssertLessThan(middlePixel.2, 0.06, "窗口中点：蓝通道")
        let outside = try await generator.image(at: CMTime(seconds: 0.2, preferredTimescale: 600)).image
        try assertPixel(outside, x: 300, y: 90, near: background, "窗口外：正常画面")
    }

    /// 溶解转场集成钉测（Task C）：渲染成功、时长不变、窗口中点保持可解码画面。
    func testRenderCrossfadeKeepsDuration() async throws {
        let sourceURL = directory.appendingPathComponent("溶解夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 1, sourceEnd: 2)],
            keyframes: [],
            transitions: [1: EditTransition(kind: .crossfade, duration: 0.4)],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))
        let output = AVURLAsset(url: outputURL)
        let duration = try await output.load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 0.05)
        let generator = AVAssetImageGenerator(asset: output)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let midpoint = try await generator.image(at: CMTime(seconds: 1.0, preferredTimescale: 600)).image
        XCTAssertEqual(midpoint.width, 320, "中点帧尺寸保持")
        XCTAssertGreaterThan(midpoint.height, 0)
    }

    // MARK: - 定格/倒放（剪映 02png Task 7）：合成帧计划纯函数 + 渲染循环接入

    func testSynthesizedFramePlanFrozenAndReversed() {
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                     EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 1),
                     EditClip(sourceStart: 1, sourceEnd: 2, reversed: true)]
        let plan = OfflineZoomRenderer.synthesizedFramePlan(clips: clips, framesPerSecond: 10)
        // frozen：输出 [1,2) 10 帧，源恒 1；reversed：输出 [2,3) 10 帧，源 2→1 递减
        XCTAssertEqual(plan.count, 20)
        XCTAssertEqual(plan[0].outputTime, 1, accuracy: 1e-9)
        XCTAssertEqual(plan[0].sourceTime, 1, accuracy: 1e-9)
        XCTAssertEqual(plan[10].outputTime, 2, accuracy: 1e-9)
        XCTAssertEqual(plan[10].sourceTime, 2, accuracy: 1e-9)          // reversed 首帧
        XCTAssertLessThan(plan[19].sourceTime, 2)                        // reversed 末帧 < 2
        // 纯正常 clips → 空计划
        let plain = OfflineZoomRenderer.synthesizedFramePlan(
            clips: [EditClip(sourceStart: 0, sourceEnd: 5)], framesPerSecond: 10)
        XCTAssertTrue(plain.isEmpty)
    }

    /// 倒放丢弃闸（本任务正确性核心）：reader 顺序样本落进 reversed 段 → 不写（否则
    /// 降序 PTS 喂 writer 会失败/花屏）；frozen 段退化区间不认领源 → false；普通段 → false。
    /// 源 1.0 是 [0,1) 的半开出点（不认领）同时是 reversed [1,2) 的入点（认领）→ true。
    func testIsSynthesizedSourceTimeGate() {
        let document = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5),
                    EditClip(sourceStart: 1, sourceEnd: 2, reversed: true)],
            zoomSegments: []))
        XCTAssertFalse(document.isSynthesizedSourceTime(0.5), "普通段样本照写")
        XCTAssertTrue(document.isSynthesizedSourceTime(1.0), "源 1.0 归 reversed 段（半开入点）→ 丢弃")
        XCTAssertTrue(document.isSynthesizedSourceTime(1.2), "reversed 段样本丢弃")
        XCTAssertTrue(document.isSynthesizedSourceTime(1.999), "reversed 段样本丢弃（近尾）")
        XCTAssertFalse(document.isSynthesizedSourceTime(2.5), "任何 clip 之外 → false")
        // frozen 段退化区间 [s, s) 不认领任何源——单独文档验证（不被相邻 clip 认领混淆）
        let frozenOnly = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 3, sourceEnd: 3, frozenDuration: 1)], zoomSegments: []))
        XCTAssertFalse(frozenOnly.isSynthesizedSourceTime(3), "frozen 段不认领源 → 不在此列")
        XCTAssertFalse(frozenOnly.isSynthesizedSourceTime(2.999))
        XCTAssertFalse(frozenOnly.isSynthesizedSourceTime(3.001))
        // 纯普通文档恒 false（渲染路径零变化的闸基座）
        let plain = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 5)], zoomSegments: []))
        XCTAssertFalse(plain.isSynthesizedSourceTime(2.5))
    }

    /// 渲染循环接入钉测：含 frozen + reversed 的文档渲染完成、输出时长 == outputDuration
    ///（定格铺帧 + 倒放镜像帧经合成计划写入；reversed 段 reader 样本被丢弃闸拦下）。
    /// 夹具 2s：[0,0.5) 原速 + frozen@0.5 (0.5s) + [0.5,1.5) 倒放 (1s) → 成片 2.0s。
    func testRenderFrozenAndReversedClipsKeepsOutputDuration() async throws {
        let sourceURL = directory.appendingPathComponent("定格倒放夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let clips = [EditClip(sourceStart: 0, sourceEnd: 0.5),
                     EditClip(sourceStart: 0.5, sourceEnd: 0.5, frozenDuration: 0.5),
                     EditClip(sourceStart: 0.5, sourceEnd: 1.5, reversed: true)]
        let document = EditDocument.validate(EditDocument(clips: clips, zoomSegments: []))
        XCTAssertEqual(document.outputDuration, 2.0, accuracy: 1e-9, "夹具文档成片时长")

        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: [],
            clips: clips,
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        XCTAssertEqual(outputURL.lastPathComponent, "定格倒放夹具源_剪辑.mp4", "定格/倒放 → `_剪辑` 命名")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path), "输出成片在盘")
        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, document.outputDuration, accuracy: 0.05,
                       "输出时长 == outputDuration（定格铺帧 + 倒放镜像帧齐全）")
        let outputVideoTracks = try await output.loadTracks(withMediaType: .video)
        let outputVideo = try XCTUnwrap(outputVideoTracks.first, "输出应有视频轨")
        let videoDuration = try await outputVideo.load(.timeRange).duration.seconds
        XCTAssertEqual(videoDuration, document.outputDuration, accuracy: 0.05, "视频轨时长覆盖整条成片")

        // 像素证明（夹具标记中心 x = (0.25 + 0.04·sin(2π·帧/60))·320，半宽 9.6px）：
        // - 定格段 [0.5,1.0)：静帧 = 冻结源 0.5s（frame 15，中心 92.8px → 探针 x 92 标记内；
        //   x 80 为 frame 0 标记中心、在 frame 15 标记外 → 两处探针区分冻结时刻是否正确）。
        // - 倒放段 [1.0,2.0)：源 = 1.5 − (输出 − 1.0)，计划按 1/30 网格铺帧。探针 1.05s
        //   落 k=1/2 帧（输出 1.0333/1.0667 → 源 1.4667/1.4333 = frame 44/43，中心 67px）；
        //   探针 1.25s 落 k=7/8 帧（源 1.2667/1.2333 = frame 38/37，中心 70/71px，探针取
        //   x 70 居中——标记右缘 80px 恰在 x 80 边界会被 H.264 色度抽样混成中间值）；探针
        //   1.5s 恰落 k=15（源 1.0s = frame 30，中心 80px）。若倒放被误按正序渲染，输出
        //   1.05s 会取源 ≈0.55s（frame 16，中心 93px → x 92 标记、x 64 背景）——x 92 背景
        //   即镜像硬证明。
        let generator = AVAssetImageGenerator(asset: output)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frozenA = try await generator.image(at: CMTime(seconds: 0.55, preferredTimescale: 600)).image
        let frozenB = try await generator.image(at: CMTime(seconds: 0.95, preferredTimescale: 600)).image
        try assertPixel(frozenA, x: 92, y: 90, near: marker, "定格窗前段：冻结源 0.5s（frame 15）的标记")
        try assertPixel(frozenB, x: 92, y: 90, near: marker, "定格窗后段：同一静帧")
        try assertPixel(frozenA, x: 80, y: 90, near: background, "定格窗：frame 0 标记位在 frame 15 标记外 → 背景（冻结时刻正确，非段起点误取）")
        try assertPixel(frozenA, x: 300, y: 90, near: background, "定格窗：右缘背景")

        // 倒放镜像：输出 t → 源 1.5 − (t − 1.0)
        let reversedA = try await generator.image(at: CMTime(seconds: 1.05, preferredTimescale: 600)).image
        let reversedB = try await generator.image(at: CMTime(seconds: 1.25, preferredTimescale: 600)).image
        let reversedC = try await generator.image(at: CMTime(seconds: 1.5, preferredTimescale: 600)).image
        try assertPixel(reversedA, x: 64, y: 90, near: marker, "倒放输出 1.05s ↔ 源 1.4667s（frame 44，中心 67px）标记")
        try assertPixel(reversedA, x: 92, y: 90, near: background, "倒放输出 1.05s：frame 16 标记位（正序会误取）为背景 → 确为镜像")
        try assertPixel(reversedB, x: 70, y: 90, near: marker, "倒放输出 1.25s ↔ 源 1.2667s（frame 38，中心 70px）标记")
        try assertPixel(reversedB, x: 92, y: 90, near: background, "倒放输出 1.25s：x 92 仍为背景")
        try assertPixel(reversedC, x: 80, y: 90, near: marker, "倒放输出 1.5s（段中点）↔ 源 1.0s（frame 30，中心 80px）标记")
        try assertPixel(reversedC, x: 64, y: 90, near: background, "倒放输出 1.5s：x 64 离开标记（frame 30 不含）→ 与 1.25s 帧不同")
    }

    /// 前导定格钉测（评审修复 #1）：成片以定格段开头 → 首个存活 reader 帧属后继普通段
    ///（输出 0.5），修复前会话锚点抬到 0.5 令前导段整段被「早于锚点兜底」静默丢弃；
    /// 修复后锚点纳入计划首帧（0）→ 前导段齐全。顺带覆盖「由后继 reader 帧触发 flush」
    /// 的中段路径。夹具 `[frozen@0 (0.5s), normal [0,1.5)]` → 成片 2.0s。
    func testRenderLeadingFrozenClipNotSwallowedByAnchor() async throws {
        let sourceURL = directory.appendingPathComponent("前导定格夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let clips = [EditClip(sourceStart: 0, sourceEnd: 0, frozenDuration: 0.5),
                     EditClip(sourceStart: 0, sourceEnd: 1.5)]
        let document = EditDocument.validate(EditDocument(clips: clips, zoomSegments: []))
        XCTAssertEqual(document.outputDuration, 2.0, accuracy: 1e-9, "夹具文档成片时长")

        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: [],
            clips: clips,
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, document.outputDuration, accuracy: 0.05,
                       "前导定格段不被锚点吞掉：输出时长 == outputDuration")
        let outputVideoTracks = try await output.loadTracks(withMediaType: .video)
        let outputVideo = try XCTUnwrap(outputVideoTracks.first)
        let videoRange = try await outputVideo.load(.timeRange)
        XCTAssertEqual(videoRange.duration.seconds, document.outputDuration, accuracy: 0.05, "视频轨自 0 起覆盖整条成片")
        XCTAssertEqual(videoRange.start.seconds, 0, accuracy: 0.02,
                       "视频轨起点 = 0（前导段首帧即会话首帧）")

        // 像素：前导定格 [0,0.5) = 源 0（frame 0，中心 80px）静帧；x 92 为背景（frame 15
        // 标记位）。后继普通段输出 1.0s ↔ 源 0.5（frame 15，中心 92.8px）→ x 92 标记、x 80 背景。
        let generator = AVAssetImageGenerator(asset: output)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let leadingA = try await generator.image(at: CMTime(seconds: 0.05, preferredTimescale: 600)).image
        let leadingB = try await generator.image(at: CMTime(seconds: 0.45, preferredTimescale: 600)).image
        try assertPixel(leadingA, x: 80, y: 90, near: marker, "前导定格 0.05s：源 0（frame 0）的标记")
        try assertPixel(leadingA, x: 92, y: 90, near: background, "前导定格 0.05s：x 92 背景")
        try assertPixel(leadingB, x: 80, y: 90, near: marker, "前导定格 0.45s：同一静帧（段尾帧未丢）")
        let following = try await generator.image(at: CMTime(seconds: 1.0, preferredTimescale: 600)).image
        try assertPixel(following, x: 92, y: 90, near: marker, "后继普通段 1.0s ↔ 源 0.5（frame 15）标记")
        try assertPixel(following, x: 80, y: 90, near: background, "后继普通段 1.0s：x 80 背景（已离开定格）")
    }

    /// 前导倒放钉测（评审修复 #1）：`[reversed [0,1), normal [1,2)]`——倒放段 reader 样本
    /// 全被丢弃闸拦下、首个存活 reader 帧输出 1.0；修复前锚点抬到 1.0 → 倒放段 30 帧全丢。
    /// 夹具 2s → 成片 2.0s。
    func testRenderLeadingReversedClipNotSwallowedByAnchor() async throws {
        let sourceURL = directory.appendingPathComponent("前导倒放夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1, reversed: true),
                     EditClip(sourceStart: 1, sourceEnd: 2)]
        let document = EditDocument.validate(EditDocument(clips: clips, zoomSegments: []))
        XCTAssertEqual(document.outputDuration, 2.0, accuracy: 1e-9, "夹具文档成片时长")

        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: [],
            clips: clips,
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, document.outputDuration, accuracy: 0.05,
                       "前导倒放段不被锚点吞掉：输出时长 == outputDuration")
        let outputVideoTracks = try await output.loadTracks(withMediaType: .video)
        let outputVideo = try XCTUnwrap(outputVideoTracks.first)
        let videoRange = try await outputVideo.load(.timeRange)
        XCTAssertEqual(videoRange.duration.seconds, document.outputDuration, accuracy: 0.05, "视频轨覆盖整条成片")
        XCTAssertEqual(videoRange.start.seconds, 0, accuracy: 0.02, "视频轨起点 = 0")

        // 像素：倒放段输出 0.0s 恰落计划首帧 k=0 ↔ 源 1.0（frame 30，中心 80px）→ x 80 标记、
        // x 92 背景；输出 0.5s ↔ 源 0.5（frame 15，中心 92.8px）→ x 92 标记、x 80 背景（镜像
        // 递减）；后继普通段输出 1.5s ↔ 源 1.5（frame 45，中心 67.2px）→ x 67 标记。
        let generator = AVAssetImageGenerator(asset: output)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let head = try await generator.image(at: CMTime(seconds: 0.0, preferredTimescale: 600)).image
        let mid = try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        try assertPixel(head, x: 80, y: 90, near: marker, "前导倒放 0.0s ↔ 源 1.0（frame 30，计划首帧）标记")
        try assertPixel(head, x: 92, y: 90, near: background, "前导倒放 0.0s：x 92 背景")
        try assertPixel(mid, x: 92, y: 90, near: marker, "前导倒放 0.5s ↔ 源 0.5（frame 15）标记（镜像递减）")
        try assertPixel(mid, x: 80, y: 90, near: background, "前导倒放 0.5s：x 80 背景")
        let following = try await generator.image(at: CMTime(seconds: 1.5, preferredTimescale: 600)).image
        try assertPixel(following, x: 67, y: 90, near: marker, "后继普通段 1.5s ↔ 源 1.5（frame 45）标记")
    }

    /// Q2（快赢批）：导出 fps 档位作用于合成帧计划——`render` 帧计划 fps =
    /// `options.fps ?? 源 nominal`（nil/≤0 = 沿用源）。夹具 2s@30fps（含静音音轨），
    /// 文档 [normal [0,0.5) + frozen@0.5 (1.0s)] → 成片 1.5s；`options.fps = 15`：
    /// - 普通段 reader 帧按源轴 15fps 等隔保留（t = k/30 中偶数 k，8 帧）；
    /// - 定格窗 [0.5,1.5) 计划按 1/15 网格铺 15 帧 → 全片 23 帧、窗内相邻 PTS 差 1/15。
    /// 变异（计划 fps 恒用 nominal 30）→ 全片 38 帧、窗内差 1/30 → 红。
    func testRenderFpsOptionPacesSynthesizedFramePlan() async throws {
        let sourceURL = directory.appendingPathComponent("fps档位夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let clips = [EditClip(sourceStart: 0, sourceEnd: 0.5),
                     EditClip(sourceStart: 0.5, sourceEnd: 0.5, frozenDuration: 1.0)]
        let document = EditDocument.validate(EditDocument(clips: clips, zoomSegments: []))
        XCTAssertEqual(document.outputDuration, 1.5, accuracy: 1e-9, "夹具文档成片时长")

        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: [],
            clips: clips,
            options: ExportVideoOptions(fps: 15, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, 1.5, accuracy: 0.05, "fps 档位不改成片时长")

        // 逐帧收 PTS（解码读——按呈现序；透传读按解码序且含 B 帧乱序不可断言）
        let outputVideoTracks = try await output.loadTracks(withMediaType: .video)
        let videoTrack = try XCTUnwrap(outputVideoTracks.first)
        let reader = try AVAssetReader(asset: output)
        let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(trackOutput)
        guard reader.startReading() else {
            return XCTFail("输出读取失败：\(String(describing: reader.error))")
        }
        var pts: [Double] = []
        while let sample = trackOutput.copyNextSampleBuffer() {
            pts.append(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)))
        }
        XCTAssertEqual(pts.count, 23, "15fps 档：普通段 8 帧 + 定格窗 15 帧")
        XCTAssertEqual(pts.first ?? -1, 0, accuracy: 1e-6, "首帧 PTS 0")
        let frozen = pts.filter { $0 >= 0.5 - 1e-9 && $0 < 1.5 - 1e-9 }
        XCTAssertEqual(frozen.count, 15, "定格窗按 1/15 网格铺帧（变异恒 nominal → 30 → 红）")
        XCTAssertEqual(frozen.first ?? -1, 0.5, accuracy: 1e-6, "定格窗首帧 = 段起点 0.5")
        for (previous, next) in zip(frozen, frozen.dropFirst()) {
            XCTAssertEqual(next - previous, 1.0 / 15.0, accuracy: 1e-6,
                           "定格窗相邻帧差 1/15（变异恒 nominal → 1/30 → 红）")
        }
    }

    // MARK: - 多源拼接（Phase A-2：逐片段 reader / 跨源转场 / 池源合成帧）

    /// 多源像素夹具：主源暗（0.10）、池源亮（0.85），各 2s@30fps 含静音音轨。
    /// 探针取标记外的纯背景位（x = 300，标记中心在 x ≈ 80–93px）。
    private let poolBrightFill = (0.85, 0.85, 0.85)

    private func makeDualSourceFixtures() async throws -> (main: URL, pool: URL) {
        let mainURL = directory.appendingPathComponent("多源主源.mp4")
        let poolURL = directory.appendingPathComponent("多源池源.mp4")
        try await makeFixtureVideo(at: mainURL)
        try await makeFixtureVideo(at: poolURL, fill: poolBrightFill)
        return (mainURL, poolURL)
    }

    /// 多源渲染入口（参数顺序按 render 声明；软件上下文保证 headless 确定性）。
    private func renderMultiSource(
        mainURL: URL, clips: [EditClip], mediaSources: [EditMediaSource],
        poolURLs: [String: URL], transitions: [Int: EditTransition] = [:],
        destinationName: String
    ) async throws -> URL {
        try await OfflineZoomRenderer.render(
            sourceURL: mainURL, segments: [], clips: clips,
            keyframes: [], transitions: transitions,
            transform: .identity, adjust: .identity, blendMode: .normal,
            sourceVolume: 1,
            destinationURL: directory.appendingPathComponent(destinationName),
            mediaSources: mediaSources, poolSourceURLs: poolURLs,
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))
    }

    private func exactFrame(
        assetURL: URL, seconds: Double
    ) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: assetURL))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(
            at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    /// 测试 1：双源拼接端到端——主源 1s + 池源 1s → 成片 2s，0.5s 是主源（暗）、
    /// 1.5s 是池源（亮）。变异（池来源被当主源读）→ 1.5s 像素红。
    func testRenderConcatenatesTwoSourcesEndToEnd() async throws {
        let (mainURL, poolURL) = try await makeDualSourceFixtures()
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "池源.mp4")
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                     EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")]
        let outputURL = try await renderMultiSource(
            mainURL: mainURL, clips: clips, mediaSources: [pool],
            poolURLs: ["pool-b": poolURL], destinationName: "双源拼接.mp4")

        let duration = try await AVURLAsset(url: outputURL).load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 0.05, "双源拼接时长 = 两段显示时长之和")
        let first = try await exactFrame(assetURL: outputURL, seconds: 0.5)
        let second = try await exactFrame(assetURL: outputURL, seconds: 1.5)
        try assertPixel(first, x: 300, y: 90, near: background, "0.5s 为主源内容（暗背景）")
        try assertPixel(second, x: 300, y: 90, near: poolBrightFill,
                        "1.5s 为池源内容（亮背景）——跨源读取生效")
    }

    /// 测试 2a：跨源接缝黑场——窗口中点压到近黑、窗口外两侧正常。
    func testRenderCrossSourceBlackTransitionDarkensMidpoint() async throws {
        let (mainURL, poolURL) = try await makeDualSourceFixtures()
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "池源.mp4")
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                     EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")]
        let outputURL = try await renderMultiSource(
            mainURL: mainURL, clips: clips, mediaSources: [pool],
            poolURLs: ["pool-b": poolURL],
            transitions: [1: EditTransition(kind: .black, duration: 0.4)],
            destinationName: "跨源黑场.mp4")

        let duration = try await AVURLAsset(url: outputURL).load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 0.05, "转场不改变总时长")
        let midpoint = try await exactFrame(assetURL: outputURL, seconds: 1.0)
        let pixel = try pixelComponents(of: midpoint, x: 300, y: 90)
        XCTAssertLessThan(pixel.0, 0.06, "跨源黑场中点：红通道近黑")
        XCTAssertLessThan(pixel.1, 0.06, "跨源黑场中点：绿通道近黑")
        XCTAssertLessThan(pixel.2, 0.06, "跨源黑场中点：蓝通道近黑")
        let outside = try await exactFrame(assetURL: outputURL, seconds: 0.2)
        try assertPixel(outside, x: 300, y: 90, near: background, "窗口外主源画面正常")
    }

    /// 测试 2b：跨源溶解——前半对侧帧取自**池源**（亮），后半取自主源（暗）；窗口中点
    /// 两侧均处于中间亮度。变异（对侧 generator 恒用主源）→ 0.9s 仍为纯暗 → 红。
    func testRenderCrossSourceCrossfadeMixesOtherSourceFrames() async throws {
        let (mainURL, poolURL) = try await makeDualSourceFixtures()
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "池源.mp4")
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                     EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")]
        let outputURL = try await renderMultiSource(
            mainURL: mainURL, clips: clips, mediaSources: [pool],
            poolURLs: ["pool-b": poolURL],
            transitions: [1: EditTransition(kind: .crossfade, duration: 0.4)],
            destinationName: "跨源溶解.mp4")

        let duration = try await AVURLAsset(url: outputURL).load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 0.05, "转场不改变总时长")
        // 窗口 [0.8,1.2)；前半 base=主源暗、对侧=池源亮；后半 base=池源亮、对侧=主源暗。
        let firstHalf = try await exactFrame(assetURL: outputURL, seconds: 0.9)
        let firstPixel = try pixelComponents(of: firstHalf, x: 300, y: 90)
        XCTAssertGreaterThan(firstPixel.0, 0.3,
                             "前半溶解已混入池源亮帧（错取主源会停在暗背景 ~0.16/编码后）")
        XCTAssertLessThan(firstPixel.0, 0.6, "前半仍未到池源纯亮（确在混合）")
        let secondHalf = try await exactFrame(assetURL: outputURL, seconds: 1.1)
        let secondPixel = try pixelComponents(of: secondHalf, x: 300, y: 90)
        XCTAssertGreaterThan(secondPixel.0, 0.5, "后半 base 已切到池源亮帧")
        XCTAssertLessThan(secondPixel.0, 0.9, "后半仍处于溶解窗内（未到窗尾纯亮）")
    }

    /// 测试 3：池来源上的定格/倒放——generator 必须取**该片段来源**的 asset。
    /// 全池源文档（主源不参与画面）：定格帧与倒放中点均应显示池源亮背景；
    /// 变异（generator 恒用主源）→ 两处都变暗背景 → 红。
    func testRenderSynthesizedClipsOnPoolSourceUsePoolGenerator() async throws {
        let (mainURL, poolURL) = try await makeDualSourceFixtures()
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "池源.mp4")
        let clips = [
            EditClip(sourceStart: 0, sourceEnd: 0, frozenDuration: 1.0, sourceID: "pool-b"),
            EditClip(sourceStart: 0.5, sourceEnd: 1.5, reversed: true, sourceID: "pool-b"),
        ]
        let outputURL = try await renderMultiSource(
            mainURL: mainURL, clips: clips, mediaSources: [pool],
            poolURLs: ["pool-b": poolURL], destinationName: "池源合成段.mp4")

        let duration = try await AVURLAsset(url: outputURL).load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 0.05, "定格 1s + 倒放 1s = 2s")
        let frozen = try await exactFrame(assetURL: outputURL, seconds: 0.25)
        try assertPixel(frozen, x: 300, y: 90, near: poolBrightFill,
                        "定格帧取池源 asset（亮背景）")
        let reversed = try await exactFrame(assetURL: outputURL, seconds: 1.5)
        try assertPixel(reversed, x: 300, y: 90, near: poolBrightFill,
                        "倒放中点取池源 asset（亮背景）")
    }

    /// 测试 4 补充：多源音轨两条路径都按片段来源读取。
    /// - PCM 路径（无变速）：两段各 1s → 2s，两半都有 440Hz 声（不是只读主源音轨）；
    /// - 变调离线路径（两段 2×）：两段各 0.5s → 1s，两半都有声（逐来源 AVAudioFile）。
    func testRenderMultiSourceAudioPCMAndPitchPaths() async throws {
        let mainURL = directory.appendingPathComponent("多源音主.mp4")
        let poolURL = directory.appendingPathComponent("多源音池.mp4")
        try await makeFixtureVideo(at: mainURL, toneAmplitude: 0.5)
        try await makeFixtureVideo(at: poolURL, toneAmplitude: 0.5, fill: poolBrightFill)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "池源.mp4")
        let poolURLs = ["pool-b": poolURL]

        // PCM 路径
        let pcmOutput = try await renderMultiSource(
            mainURL: mainURL,
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")],
            mediaSources: [pool], poolURLs: poolURLs, destinationName: "多源音PCM.mp4")
        let pcmDuration = try await AVURLAsset(url: pcmOutput).load(.duration).seconds
        XCTAssertEqual(pcmDuration, 2.0, accuracy: 0.05, "PCM 路径时长不变")
        let pcmWave = await OfflineZoomRenderer.sampleWaveform(
            sourceURL: pcmOutput, bucketSeconds: 0.05)
        XCTAssertGreaterThan(peak(at: 0.75, in: pcmWave), 0.1, "主源段有声")
        XCTAssertGreaterThan(peak(at: 1.75, in: pcmWave), 0.1, "池源段有声（逐片段来源读取）")

        // 变调离线路径（2× → 每段 0.5s，总 1s）
        let pitchOutput = try await renderMultiSource(
            mainURL: mainURL,
            clips: [EditClip(sourceStart: 0, sourceEnd: 1, speed: 2),
                    EditClip(sourceStart: 0, sourceEnd: 1, speed: 2, sourceID: "pool-b")],
            mediaSources: [pool], poolURLs: poolURLs, destinationName: "多源音变调.mp4")
        let pitchDuration = try await AVURLAsset(url: pitchOutput).load(.duration).seconds
        XCTAssertEqual(pitchDuration, 1.0, accuracy: 0.05, "变调路径时长按速度折算")
        let pitchWave = await OfflineZoomRenderer.sampleWaveform(
            sourceURL: pitchOutput, bucketSeconds: 0.05)
        XCTAssertGreaterThan(peak(at: 0.25, in: pitchWave), 0.05, "变调主源段有声")
        XCTAssertGreaterThan(peak(at: 0.75, in: pitchWave), 0.05, "变调池源段有声")
    }

    /// 返回修复 round 1（Important 1）：跳过来源片段后，关键帧按有效输出时间轴重映射。
    /// 纯函数断言 `effectiveTransform` / `sourceGain` 在 C 段新起点的值。
    func testSkippedSourceRemapsKeyframesToEffectiveTimeline() {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "b.mp4")
        let raw = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
                    EditClip(sourceStart: 1, sourceEnd: 2)],
            zoomSegments: [],
            keyframes: [
                EditKeyframe(outputTime: 0.5, volume: 1.0, scale: 1.0),
                EditKeyframe(outputTime: 2.0, volume: 0.2, scale: 0.5), // C 原起点
                EditKeyframe(outputTime: 1.5, scaleY: 2.0),             // 跳过段内 → 丢弃
            ],
            mediaSources: [pool])
        let placements = EditDocument.compositionPlacements(raw)
        let remapped = OfflineZoomRenderer.remappedKeyframes(
            raw.keyframes, placements: placements, keptClipIndices: [0, 2])
        XCTAssertEqual(remapped.map(\.outputTime), [0.5, 1.0],
                       "C 段起点帧前移到 1.0；跳过段内帧丢弃")

        let effective = EditDocument(
            clips: [raw.clips[0], raw.clips[2]], zoomSegments: [], keyframes: remapped)
        XCTAssertEqual(effective.effectiveTransform(atOutputTime: 1.0).scale, 0.5,
                       accuracy: 1e-9, "C 段新起点：变换关键帧已到位（未重映射会停在 0.75）")
        XCTAssertEqual(effective.effectiveTransform(atOutputTime: 0.75).scale, 0.75,
                       accuracy: 1e-9, "前段内插值位置不变")
        XCTAssertEqual(effective.sourceGain(atOutputTime: 1.0, fadeSeconds: 0), 0.2,
                       accuracy: 1e-9, "音量关键帧同样重映射")
        XCTAssertNil(EditKeyframe.value(of: .scaleY, atOutputTime: 1.0, keyframes: remapped),
                     "跳过区间内的关键帧丢弃")

        // 无跳过 → 原样（既有文档行为不变）
        let unchanged = OfflineZoomRenderer.remappedKeyframes(
            raw.keyframes, placements: placements, keptClipIndices: [0, 1, 2])
        XCTAssertEqual(unchanged, raw.keyframes, "无跳过时幂等")
    }

    /// 修复 round 1（Important 1）端到端：三片段（A、池B 缺失、A）导出后，C 段起点的
    /// 缩放关键帧落在新时间线——输出 1.0s 的标记位置按 scale 0.5 落在 x≈120；未重映射
    /// 则 scale 插值到 0.833、标记在 x≈93（x=120 为背景）。
    func testRenderSkippedSourceKeepsKeyframeTimeline() async throws {
        let mainURL = directory.appendingPathComponent("关键帧重映射主源.mp4")
        try await makeFixtureVideo(at: mainURL)
        let pool = EditMediaSource(id: "pool-missing", bookmark: Data([0x01]), name: "缺失.mp4")
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                     EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-missing"),
                     EditClip(sourceStart: 1, sourceEnd: 2)]
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: mainURL, segments: [], clips: clips,
            keyframes: [EditKeyframe(outputTime: 0.5, scale: 1.0),
                        EditKeyframe(outputTime: 2.0, scale: 0.5)],
            transitions: [:], transform: .identity, adjust: .identity, blendMode: .normal,
            sourceVolume: 1,
            destinationURL: directory.appendingPathComponent("关键帧重映射.mp4"),
            mediaSources: [pool], poolSourceURLs: [:], // pool-missing 故意缺失
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        let duration = try await AVURLAsset(url: outputURL).load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 0.05, "跳过段后时长 = 两段之和")
        let frame = try await exactFrame(assetURL: outputURL, seconds: 1.0)
        try assertPixel(frame, x: 120, y: 90, near: marker,
                        "C 段起点 scale 0.5：标记在 x≈120（未重映射会落在 x≈93）")
        try assertPixel(frame, x: 93, y: 90, near: background,
                        "未重映射位置 x≈93 为背景")
    }

    /// 修复 round 1（Important 2）：跨源溶解的对侧帧按**其来源**的纵横比归一到画布。
    /// 主源 200×100、池源 100×200（上下双色）：窗口内输出上下两行亮度不同；若只按
    /// 基准宽度等比缩放（旧实现），池源画面在基准可见区内被压成单色 → 两行同色。
    func testRenderCrossSourceCrossfadeNormalizesOtherSourceAspect() async throws {
        let mainURL = directory.appendingPathComponent("纵横比主源.mp4")
        let poolURL = directory.appendingPathComponent("纵横比池源.mp4")
        try await makeFixtureVideo(at: mainURL, width: 200, height: 100)
        try await makeFixtureVideo(at: poolURL, fill: (0.10, 0.10, 0.10),
                                   splitFill: (0.85, 0.85, 0.85), width: 100, height: 200)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "池源.mp4")
        let outputURL = try await renderMultiSource(
            mainURL: mainURL,
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")],
            mediaSources: [pool], poolURLs: ["pool-b": poolURL],
            transitions: [1: EditTransition(kind: .crossfade, duration: 0.4)],
            destinationName: "纵横比溶解.mp4")

        let frame = try await exactFrame(assetURL: outputURL, seconds: 0.9)
        let upper = try pixelComponents(of: frame, x: 150, y: 25)
        let lower = try pixelComponents(of: frame, x: 150, y: 75)
        XCTAssertGreaterThan(abs(upper.0 - lower.0), 0.15,
                             "对侧帧纵横比归一：上下两行应一明一暗（旧等比缩放两行同色）")
    }

    /// 修复 round 1（Important 3）：变调路径中某来源音轨明显短于片段源区间时，该片段
    /// 音频须补齐到 displayDuration——后续片段不得整体前移。
    func testPitchAudioPadsShortSourceSegment() async throws {
        let mainURL = directory.appendingPathComponent("短音主源.mp4")
        let poolURL = directory.appendingPathComponent("短音池源.mp4")
        try await makeFixtureVideo(at: mainURL, toneAmplitude: 0.5)
        try await makeFixtureVideo(at: poolURL, toneAmplitude: 0.5, audioSeconds: 0.3)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "池源.mp4")
        // 池源片段 [0,1) 2× → 输出 0.5s（音轨仅 0.3s）；主源片段 [1,2) 2× → 0.5s。
        let outputURL = try await renderMultiSource(
            mainURL: mainURL,
            clips: [EditClip(sourceStart: 0, sourceEnd: 1, speed: 2, sourceID: "pool-b"),
                    EditClip(sourceStart: 1, sourceEnd: 2, speed: 2)],
            mediaSources: [pool], poolURLs: ["pool-b": poolURL],
            destinationName: "短音补齐.mp4")

        let duration = try await AVURLAsset(url: outputURL).load(.duration).seconds
        XCTAssertEqual(duration, 1.0, accuracy: 0.05, "两段各 0.5s")
        let waveform = await OfflineZoomRenderer.sampleWaveform(
            sourceURL: outputURL, bucketSeconds: 0.05)
        XCTAssertLessThan(peak(at: 0.3, in: waveform), 0.02,
                          "池源段补齐静音到 0.5s——后续主源音频不得前移到 0.3s")
        XCTAssertGreaterThan(peak(at: 0.7, in: waveform), 0.1,
                             "主源段在自己的输出时间 0.5–1.0s 有声")
    }

    /// 测试 5：来源解析失败——池 URL 缺失的片段跳过、其余正常导出，时长 = 剩余之和
    /// （输出时间线前移，不留空洞）。像素同时证明第三段（池源亮）落到 0.5–1.0s。
    func testRenderSkipsClipsWithUnresolvablePoolSource() async throws {
        let (mainURL, poolURL) = try await makeDualSourceFixtures()
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "池源.mp4")
        let missing = EditMediaSource(id: "pool-missing", bookmark: Data([0x02]), name: "缺失.mp4")
        let clips = [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-missing"),
            EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
        ]
        let outputURL = try await renderMultiSource(
            mainURL: mainURL, clips: clips, mediaSources: [pool, missing],
            poolURLs: ["pool-b": poolURL], // pool-missing 故意缺失
            destinationName: "来源缺失跳过.mp4")

        let duration = try await AVURLAsset(url: outputURL).load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 0.05,
                       "跳过缺失来源片段后时长 = 剩余两段之和（无空洞）")
        let mainFrame = try await exactFrame(assetURL: outputURL, seconds: 0.5)
        try assertPixel(mainFrame, x: 300, y: 90, near: background, "0.5s 仍是主源（暗）")
        let poolFrame = try await exactFrame(assetURL: outputURL, seconds: 1.5)
        try assertPixel(poolFrame, x: 300, y: 90, near: poolBrightFill,
                        "缺失片段跳过后池源段前移到 1.0–2.0s")
    }

    /// Q1（快赢批）：合成帧叠加 zoom 段（自动缩放）——zoom 段锚在**源时间轴**、内容锚定，
    /// 定格/倒放帧按其 `sourceTime` 与 reader 帧同一查表（appendVideo 的 oriented → zoom →
    /// canvasScale 顺序）。夹具 [normal [0,0.5) + frozen@0.5 (1.0s) + reversed [0.5,1.5)] →
    /// 成片 2.5s；zoom 段 A [0.4,0.6)（frozen 点 0.5 恰在满档位处：窗收敛到段长一半、
    /// fromStart == effectiveIn → progress ≈ 1）+ B [0.6,1.5)（倒放探针源 1.0667 落段中段
    /// → progress = 1），均 1.9 档、中心 (0.5,0.5)。与「无 zoom 段」对照渲染逐探针判别：
    /// - 定格帧（输出 1.0，源 frame 15 标记中心 92.8px）：无 zoom 标记在 [83.2,102.4]、
    ///   满档放大后移到 [14.1,50.6] → x32 标记/x92 背景翻转；
    /// - 倒放帧（输出 1.9333，源 frame 32 中心 77.3px）：无 zoom 标记在 [67.7,86.9]、
    ///   放大后 [−15.3,21.2] → x2 标记/x78 背景翻转；
    /// - 普通段（输出 1/30，源 frame 1 标记中心 81.3px）两渲染同位 → 不受影响。
    /// 变异（flush 链去掉 zoom 查表）→ 合成帧探针全回无 zoom 位 → 红。
    func testRenderSynthFramesApplyZoomSegments() async throws {
        let sourceURL = directory.appendingPathComponent("合成帧zoom夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let clips = [EditClip(sourceStart: 0, sourceEnd: 0.5),
                     EditClip(sourceStart: 0.5, sourceEnd: 0.5, frozenDuration: 1.0),
                     EditClip(sourceStart: 0.5, sourceEnd: 1.5, reversed: true)]
        let document = EditDocument.validate(EditDocument(clips: clips, zoomSegments: []))
        XCTAssertEqual(document.outputDuration, 2.5, accuracy: 1e-9, "夹具文档成片时长")
        let zoomSegments = [
            ZoomSegment(start: 0.4, end: 0.6, level: 1.9, center: CGPoint(x: 0.5, y: 0.5)),
            ZoomSegment(start: 0.6, end: 1.5, level: 1.9, center: CGPoint(x: 0.5, y: 0.5)),
        ]

        func render(_ segments: [ZoomSegment], name: String) async throws -> URL {
            try await OfflineZoomRenderer.render(
                sourceURL: sourceURL,
                segments: segments,
                clips: clips,
                destinationURL: directory.appendingPathComponent(name),
                options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
                progress: { _ in },
                context: CIContext(options: [.useSoftwareRenderer: true]))
        }
        let plainURL = try await render([], name: "合成帧zoom_无缩放.mp4")
        let zoomedURL = try await render(zoomSegments, name: "合成帧zoom_有缩放.mp4")

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: zoomedURL))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let plainGenerator = AVAssetImageGenerator(asset: AVURLAsset(url: plainURL))
        plainGenerator.appliesPreferredTrackTransform = true
        plainGenerator.requestedTimeToleranceBefore = .zero
        plainGenerator.requestedTimeToleranceAfter = .zero

        // 定格帧（合成帧路径，输出恰为计划帧 PTS）
        let frozenZoomed = try await generator.image(at: CMTime(seconds: 1.0, preferredTimescale: 600)).image
        let frozenPlain = try await plainGenerator.image(at: CMTime(seconds: 1.0, preferredTimescale: 600)).image
        try assertPixel(frozenZoomed, x: 32, y: 90, near: marker, "定格帧 zoom 后标记放大移到 x32")
        try assertPixel(frozenZoomed, x: 92, y: 90, near: background, "定格帧 zoom 后原标记位 x92 出画 → 背景")
        try assertPixel(frozenPlain, x: 32, y: 90, near: background, "对照：无 zoom 段定格帧 x32 背景")
        try assertPixel(frozenPlain, x: 92, y: 90, near: marker, "对照：无 zoom 段定格帧 x92 标记（原位）")

        // 倒放帧（合成帧路径，镜像源帧经 flush 写入）
        let reversedTime = CMTime(value: 116000, timescale: 60000) // 计划帧 k=13 → 输出 1.9333 / 源 1.0667
        let reversedZoomed = try await generator.image(at: reversedTime).image
        let reversedPlain = try await plainGenerator.image(at: reversedTime).image
        try assertPixel(reversedZoomed, x: 2, y: 90, near: marker, "倒放帧 zoom 后标记放大移到画布左缘 x2")
        try assertPixel(reversedZoomed, x: 78, y: 90, near: background, "倒放帧 zoom 后原标记位 x78 出画 → 背景")
        try assertPixel(reversedPlain, x: 2, y: 90, near: background, "对照：无 zoom 段倒放帧 x2 背景")
        try assertPixel(reversedPlain, x: 78, y: 90, near: marker, "对照：无 zoom 段倒放帧 x78 标记（原位）")

        // 普通段不受影响（zoom 段 [0.4,…) 不含源 1/30）：有 zoom 渲染里仍是原位标记
        let normalZoomed = try await generator.image(at: CMTime(value: 2000, timescale: 60000)).image
        let normalPlain = try await plainGenerator.image(at: CMTime(value: 2000, timescale: 60000)).image
        try assertPixel(normalZoomed, x: 81, y: 90, near: marker, "普通段 1/30s：zoom 段未触及 → 标记原位")
        try assertPixel(normalZoomed, x: 32, y: 90, near: background, "普通段：x32 背景（未误染 zoom）")
        try assertPixel(normalPlain, x: 81, y: 90, near: marker, "对照：无 zoom 渲染同位标记（两渲染一致）")
    }

    /// R2 缩放导出门（2026-12-19 媒体池平权 Task 5）：升格后文档（片段全带主源条目
    /// id）+ `poolSourceURLs` 身份直供（与 sourceURL 同文件）→ 缩放段照常生效；身份
    /// 缺位（池表无同文件条目）→ 门关闭、缩放不生效（旧兼容行为）。
    func testRenderAppliesZoomForPromotedMainSourceByIdentity() async throws {
        let sourceURL = directory.appendingPathComponent("升格缩放夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let mainID = "promoted-main"
        let clips = [EditClip(sourceStart: 0, sourceEnd: 0.5, sourceID: mainID),
                     EditClip(sourceStart: 0.5, sourceEnd: 0.5, frozenDuration: 1.0,
                              sourceID: mainID),
                     EditClip(sourceStart: 0.5, sourceEnd: 1.5, reversed: true,
                              sourceID: mainID)]
        let mediaSource = EditMediaSource(id: mainID, bookmark: Data(), name: "主源.mp4")
        let zoomSegments = [
            ZoomSegment(start: 0.4, end: 0.6, level: 1.9, center: CGPoint(x: 0.5, y: 0.5)),
            ZoomSegment(start: 0.6, end: 1.5, level: 1.9, center: CGPoint(x: 0.5, y: 0.5)),
        ]

        func render(_ pool: [String: URL], name: String) async throws -> URL {
            return try await OfflineZoomRenderer.render(
                sourceURL: sourceURL,
                segments: zoomSegments,
                clips: clips,
                destinationURL: directory.appendingPathComponent(name),
                mediaSources: [mediaSource],
                poolSourceURLs: pool,
                options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
                progress: { _ in },
                context: CIContext(options: [.useSoftwareRenderer: true]))
        }
        let zoomedURL = try await render([mainID: sourceURL], name: "升格zoom_门开.mp4")

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: zoomedURL))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        // 定格帧（输出 1.0，源冻结点 0.5 ∈ zoom [0.4,0.6)）：门开 → 标记放大移到 x32、
        // 原标记位 x92 出画成背景。
        let zoomed = try await generator.image(at: CMTime(seconds: 1.0, preferredTimescale: 600)).image
        try assertPixel(zoomed, x: 32, y: 90, near: marker, "门开：升格主源片段缩放生效（标记放大移到 x32）")
        try assertPixel(zoomed, x: 92, y: 90, near: background, "门开：原标记位出画 → 背景")

        // 重复身份（deferred 清理 #4）：同文件导入两次（两个条目 id → 同一 URL）——
        // zoom 门按身份**集合**判定，两个 id 的冻结帧都套缩放（原「取首个」实现必有一帧漏缩放）。
        let dupClips = [EditClip(sourceStart: 0.5, sourceEnd: 0.5, frozenDuration: 1.0,
                                 sourceID: "main-1"),
                        EditClip(sourceStart: 0.5, sourceEnd: 0.5, frozenDuration: 1.0,
                                 sourceID: "main-2")]
        let dupURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL,
            segments: zoomSegments,
            clips: dupClips,
            destinationURL: directory.appendingPathComponent("重复身份zoom_两帧.mp4"),
            mediaSources: [EditMediaSource(id: "main-1", bookmark: Data(), name: "主源.mp4"),
                           EditMediaSource(id: "main-2", bookmark: Data(), name: "主源副本.mp4")],
            poolSourceURLs: ["main-1": sourceURL, "main-2": sourceURL],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))
        let dupGenerator = AVAssetImageGenerator(asset: AVURLAsset(url: dupURL))
        dupGenerator.appliesPreferredTrackTransform = true
        dupGenerator.requestedTimeToleranceBefore = .zero
        dupGenerator.requestedTimeToleranceAfter = .zero
        let dupFirst = try await dupGenerator.image(at: CMTime(seconds: 0.75, preferredTimescale: 600)).image
        let dupSecond = try await dupGenerator.image(at: CMTime(seconds: 1.25, preferredTimescale: 600)).image
        try assertPixel(dupFirst, x: 32, y: 90, near: marker, "重复身份①：冻结帧缩放生效")
        try assertPixel(dupSecond, x: 32, y: 90, near: marker, "重复身份②：冻结帧缩放生效（原实现取首个必漏）")

        // 门关（池表无同文件条目）：全部片段来源不可达 → 渲染响亮失败（既有「解析失败
        // 跳过片段」语义的空集出口）。生产中 resolveSourceURLs 恒身份直供主源，门关仅
        // 出现在书签整体失效场景。
        do {
            _ = try await render([:], name: "升格zoom_门关.mp4")
            XCTFail("门关应抛 noRenderableSamples")
        } catch {
            guard case OfflineZoomRenderer.RenderError.noRenderableSamples = error else {
                XCTFail("门关应抛 noRenderableSamples，实际 \(error)")
                return
            }
        }
    }

    /// 评审 I3：无音轨（纯视频）源上的定格/倒放此前 100% 导出失败——`needsPitchPreservedAudio`
    /// 无条件走离线音频渲染器，其 `AVAudioFile(forReading:)` 对无音轨源抛 CoreAudio 错误。
    /// 修复：无音轨完全跳过音频分支，锚点兜底改用合成帧计划首帧（全合成帧文档）。
    @MainActor
    func testPureVideoSourceWithSynthesizedClipsExports() async throws {
        let sourceURL = directory.appendingPathComponent("纯视频夹具源.mp4")
        try await EditorMovieFixture.makeMovie(at: sourceURL, seconds: 1)
        let sourceAsset = AVURLAsset(url: sourceURL)
        let sourceAudioTracks = try await sourceAsset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(sourceAudioTracks.isEmpty, "夹具无音轨（I3 前提）")

        // 全倒放：reader 无存活样本、无音轨、全合成帧 —— 旧实现先命中 noRenderableSamples/音频抛错
        let reversedOutput = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 1, reversed: true)],
            destinationURL: directory.appendingPathComponent("纯视频_全倒放.mp4"),
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))
        let reversedAsset = AVURLAsset(url: reversedOutput)
        let reversedDuration = try await reversedAsset.load(.duration).seconds
        let reversedAudioTracks = try await reversedAsset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(reversedDuration, 1.0, accuracy: 0.05,
                       "纯视频源全倒放导出成功且时长正确")
        XCTAssertTrue(reversedAudioTracks.isEmpty, "纯视频源不得凭空生成音轨")

        // 前导定格 + 普通段：[frozen@0 (0.5s), normal [0,0.5)] → 成片 1.0s
        let frozenOutput = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [],
            clips: [EditClip(sourceStart: 0, sourceEnd: 0, frozenDuration: 0.5),
                    EditClip(sourceStart: 0, sourceEnd: 0.5)],
            destinationURL: directory.appendingPathComponent("纯视频_前导定格.mp4"),
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))
        let frozenAsset = AVURLAsset(url: frozenOutput)
        let frozenDuration = try await frozenAsset.load(.duration).seconds
        XCTAssertEqual(frozenDuration, 1.0, accuracy: 0.05,
                       "纯视频源前导定格导出成功且时长正确")
        let frozenVideoTracks = try await frozenAsset.loadTracks(withMediaType: .video)
        let frozenVideo = try XCTUnwrap(frozenVideoTracks.first, "输出应有视频轨")
        let frozenRange = try await frozenVideo.load(.timeRange)
        XCTAssertEqual(frozenRange.start.seconds, 0, accuracy: 0.02,
                       "前导定格首帧即会话首帧（锚点用计划首帧兜底）")
        XCTAssertEqual(frozenRange.duration.seconds, 1.0, accuracy: 0.05, "视频轨覆盖整条成片")
    }

    /// blend 四模式防拼错钉测（CIFilter 字符串 API 拼错 → outputImage nil → 渲染响亮失败）。
    /// 口径（实测）：黑底是 screen/lighten 的恒等元 → 输出与 normal 同位一致（内容保留）；
    /// overlay/darken 对黑底把内容折成黑 → ≠ normal。
    func testBlendModesAgainstBlackCanvas() throws {
        let canvas = CGRect(x: 0, y: 0, width: 64, height: 64)
        let leftWhite = CIImage(color: .white)
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 64))
            .composited(over: CIImage(color: .black).cropped(to: canvas))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        func render(_ image: CIImage) throws -> CGImage {
            try XCTUnwrap(context.createCGImage(image, from: canvas), "软件 CI 渲染失败（滤镜名拼错 → outputImage nil）")
        }
        let normal = try render(OfflineZoomRenderer.applyingFrameTransform(leftWhite, transform: .identity))
        try assertPixel(normal, x: 16, y: 32, near: (1, 1, 1), "normal：内容原样")

        // screen / lighten：黑恒等元 → 内容保留（与 normal 同位一致）
        for mode in [EditBlendMode.screen, .lighten] {
            let blended = try render(OfflineZoomRenderer.applyingFrameTransform(
                leftWhite, transform: .identity, blend: mode))
            try assertPixel(blended, x: 16, y: 32, near: (1, 1, 1), "\(mode)：黑底恒等元，内容保留")
            try assertPixel(blended, x: 48, y: 32, near: (0, 0, 0), "\(mode)：右半仍黑")
        }
        // overlay / darken：对黑底内容折黑 → ≠ normal
        for mode in [EditBlendMode.overlay, .darken] {
            let blended = try render(OfflineZoomRenderer.applyingFrameTransform(
                leftWhite, transform: .identity, blend: mode))
            try assertPixel(blended, x: 16, y: 32, near: (0, 0, 0), "\(mode)：对黑底折黑（≠ normal）")
        }
    }

    // MARK: - 导出音频静音窗口 + 多轨混音（剪映 02png Task 8）

    /// 取交错样本中输出时刻 t ± halfWidth 内的全部样本（越界钳到有效范围——帧数不足时
    /// 以空窗/截断窗表现为断言失败而非越界崩溃）。
    private func samples(near t: TimeInterval, halfWidth: TimeInterval = 0.05,
                         of audio: OfflineZoomRenderer.PitchPreservedAudio) -> ArraySlice<Float> {
        let lower = max(0, Int(((t - halfWidth) * audio.sampleRate).rounded(.up)) * audio.channelCount)
        let upper = min(audio.samples.count,
                        Int(((t + halfWidth) * audio.sampleRate).rounded(.down)) * audio.channelCount)
        guard lower < upper else { return [] }
        return audio.samples[lower..<upper]
    }

    /// 定格静音 + 倒放出声钉测（E 批 Task 6 有意变更：此前 reversed 段置零）：frozen 段
    ///（源长 0）不得被 `clipSourceFrames > 0.05` 早退整段跳过（否则音轨塌缩——帧数少于
    /// 成片时长），reversed 段消费离线反转音频出声。夹具 2s 含 440Hz 音轨：
    /// `[normal [0,1), frozen@1 (0.5s), reversed [1,2)]` → 成片 2.5s；逐段向上取整口径：
    /// 48000 + 24000 + 48000 = 120000 帧。
    func testPitchAudioFreezeSilentReversedAudiblePreservesOutputDuration() async throws {
        let sourceURL = directory.appendingPathComponent("静音窗夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL, toneAmplitude: 0.5)
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                     EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5),
                     EditClip(sourceStart: 1, sourceEnd: 2, reversed: true)]
        let result = try await OfflineZoomRenderer.renderPitchPreservedAudio(
            sourceURL: sourceURL, clips: clips, sourceVolume: 1, fadeIn: 0, fadeOut: 0)

        // 总帧数恰等于成片时长（空洞不塌缩；容差 2 帧）
        XCTAssertEqual(Double(result.frameCount) / result.sampleRate, 2.5,
                       accuracy: 2.0 / result.sampleRate, "总帧数 == outputDuration × targetRate")
        XCTAssertEqual(result.samples.count, result.frameCount * result.channelCount,
                       "交错样本数 = 帧数 × 声道数")

        // frozen 窗中点（输出 1.25s）±0.05s 全零
        let frozenWindow = samples(near: 1.25, of: result)
        XCTAssertFalse(frozenWindow.isEmpty, "定格窗探针非空（帧数不足）")
        XCTAssertTrue(frozenWindow.allSatisfy { abs($0) < 1e-4 }, "定格窗 [1.0,1.5) 静音")
        // reversed 窗中点（输出 2.0s）±0.05s 出声（反转音频——有意变更）
        let reversedWindow = samples(near: 2.0, of: result)
        XCTAssertFalse(reversedWindow.isEmpty, "倒放窗探针非空（帧数不足）")
        XCTAssertGreaterThan(reversedWindow.map { abs($0) }.max() ?? 0, 0.1,
                             "倒放窗 [1.5,2.5) 出声（反转音频，E 批 Task 6）")
        // normal 窗中点（输出 0.5s）±0.05s 非全零（证明不是整轨静音）
        let normalWindow = samples(near: 0.5, of: result)
        XCTAssertFalse(normalWindow.isEmpty, "普通窗探针非空")
        XCTAssertGreaterThan(normalWindow.map { abs($0) }.max() ?? 0, 0.1,
                             "普通窗 [0,1.0) 有声（夹具 440Hz × 0.5）——非整轨静音")
    }

    /// 端到端导出探针（E 批 Task 6）：文档 普通段 + 倒放段 + 定格段 → `render` →
    /// 倒放窗出声（峰值 > 阈值——RMS 同族探针取桶最大值，强于 RMS 阈值）、定格窗静音
    ///（≈0）、普通段正常。倒放段此前置零（Task 8 静音窗），本钉测为有意行为变更。
    func testExportReversedSegmentAudibleFreezeSilent() async throws {
        let sourceURL = directory.appendingPathComponent("倒放出声夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL, toneAmplitude: 0.5)
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                     EditClip(sourceStart: 1, sourceEnd: 2, reversed: true),
                     EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 0.5)]
        let output = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [], clips: clips,
            sourceVolume: 1.0,
            destinationURL: directory.appendingPathComponent("倒放出声成片.mp4"),
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in }, context: CIContext(options: [.useSoftwareRenderer: true]))
        let waveform = await OfflineZoomRenderer.sampleWaveform(
            sourceURL: output, bucketSeconds: 0.05)
        XCTAssertGreaterThan(peak(at: 0.5, in: waveform), 0.1, "普通窗 [0,1) 有声")
        XCTAssertGreaterThan(peak(at: 1.5, in: waveform), 0.1,
                             "倒放窗 [1,2) 出声（反转音频——E 批 Task 6）")
        XCTAssertLessThan(peak(at: 2.25, in: waveform), 0.02, "定格窗 [2,2.5) 静音（仅定格）")
    }

    /// 音频夹具（Task 8 混音钉测）：`duration` 秒 440Hz 单声道正弦 → AAC .m4a（配音/配乐替身；
    /// 单声道模拟麦克风配音——混音时映射到双声道）。
    private func makeToneAudioFile(at url: URL, duration: TimeInterval, amplitude: Float) throws {
        let sampleRate = 44100.0
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
            "音频夹具格式创建失败")
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(duration * sampleRate)
        let pcm = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
            "音频夹具 PCM 缓冲创建失败")
        pcm.frameLength = frames
        let channel = pcm.floatChannelData![0]
        for index in 0..<Int(frames) {
            channel[index] = amplitude * Float(sin(2 * Double.pi * 440 * Double(index) / sampleRate))
        }
        try file.write(from: pcm)
    }

    /// 波形峰值探针（`sampleWaveform` 真源，桶宽 0.05s，首声道）：桶下标 = t / 0.05。
    /// 越界返回 NaN——与任何阈值比较均为假，静音/有声两类断言都响亮失败（-1 会让「< 阈值」误过）。
    private func peak(at t: TimeInterval, in waveform: [OfflineZoomRenderer.WaveformBucket]) -> Float {
        let index = Int(t / 0.05)
        guard waveform.indices.contains(index) else { return .nan }
        return waveform[index].maximum
    }

    /// 多轨混音钉测（Task 8）：loop=false 一次直插——比成片短的配音轨只铺一次、不循环；
    /// 输出时长 == 成片时长、视频轨时长不变、输出音轨（多轨经 audioMix 混成单轨）时长 ==
    /// 成片时长。内容探针：配音窗 [0,0.5) 有声、成片中段/尾部静音（若误按循环铺满，
    /// 1.25s / 1.85s 处会重现配音——once-through 的硬证明）。
    func testMuxAudioTracksVoiceoverOnceThrough() async throws {
        let editedURL = directory.appendingPathComponent("配音混音成片.mp4")
        try await makeFixtureVideo(at: editedURL)
        let editedDuration = try await AVURLAsset(url: editedURL).load(.duration).seconds
        XCTAssertEqual(editedDuration, 2.0, accuracy: 0.05, "夹具成片 2s")
        let voiceoverURL = directory.appendingPathComponent("配音.m4a")
        try makeToneAudioFile(at: voiceoverURL, duration: 0.5, amplitude: 0.8)

        let outputURL = directory.appendingPathComponent("配音混音输出.mp4")
        try await OfflineZoomRenderer.muxAudioTracks(
            editedURL: editedURL,
            tracks: [OfflineZoomRenderer.AdditionalTrack(url: voiceoverURL, volume: 1.0, loop: false)],
            outputURL: outputURL)

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, editedDuration, accuracy: 0.05, "输出时长 == 成片时长")
        let videoTracks = try await output.loadTracks(withMediaType: .video)
        let videoTrack = try XCTUnwrap(videoTracks.first, "输出应有视频轨")
        let videoDuration = try await videoTrack.load(.timeRange).duration.seconds
        XCTAssertEqual(videoDuration, editedDuration, accuracy: 0.05, "视频轨时长不变")
        let audioTracks = try await output.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1, "多轨经 audioMix 混成单轨")
        let audioTrack = try XCTUnwrap(audioTracks.first, "输出应有音轨")
        let audioDuration = try await audioTrack.load(.timeRange).duration.seconds
        XCTAssertEqual(audioDuration, editedDuration, accuracy: 0.05, "输出音轨时长 == 成片时长")

        let waveform = await OfflineZoomRenderer.sampleWaveform(sourceURL: outputURL, bucketSeconds: 0.05)
        XCTAssertGreaterThanOrEqual(waveform.count, 40, "波形覆盖整条成片")
        XCTAssertGreaterThan(peak(at: 0.25, in: waveform), 0.1, "配音窗 [0,0.5) 有声（混入成功）")
        XCTAssertLessThan(peak(at: 1.25, in: waveform), 0.02, "成片中段静音（配音不循环）")
        XCTAssertLessThan(peak(at: 1.85, in: waveform), 0.02, "成片尾部静音（配音不循环）")
    }

    /// 薄壳行为不变钉测：`muxBackgroundMusic` = `muxAudioTracks(tracks: [(music, volume, loop: true)])`
    /// ——配乐（0.5s，比成片短）循环铺满成片时长：输出时长 == 成片时长、音轨铺满、
    /// 中段/尾部均重现配乐（与 once-through 钉测互为反证：同一条 0.5s 音轨、不同 loop）。
    func testMuxBackgroundMusicLoopsToFillDuration() async throws {
        let editedURL = directory.appendingPathComponent("配乐混音成片.mp4")
        try await makeFixtureVideo(at: editedURL)
        let editedDuration = try await AVURLAsset(url: editedURL).load(.duration).seconds
        XCTAssertEqual(editedDuration, 2.0, accuracy: 0.05, "夹具成片 2s")
        let musicURL = directory.appendingPathComponent("配乐.m4a")
        try makeToneAudioFile(at: musicURL, duration: 0.5, amplitude: 0.8)

        let outputURL = directory.appendingPathComponent("配乐混音输出.mp4")
        try await OfflineZoomRenderer.muxBackgroundMusic(
            editedURL: editedURL, musicURL: musicURL, volume: 1.0, outputURL: outputURL)

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, editedDuration, accuracy: 0.05, "输出时长 == 成片时长")
        let audioTracks = try await output.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1, "多轨经 audioMix 混成单轨")
        let audioTrack = try XCTUnwrap(audioTracks.first, "输出应有音轨")
        let audioDuration = try await audioTrack.load(.timeRange).duration.seconds
        XCTAssertEqual(audioDuration, editedDuration, accuracy: 0.05, "输出音轨铺满成片时长")

        let waveform = await OfflineZoomRenderer.sampleWaveform(sourceURL: outputURL, bucketSeconds: 0.05)
        XCTAssertGreaterThanOrEqual(waveform.count, 40, "波形覆盖整条成片")
        for probe in [0.25, 0.75, 1.25, 1.85] {
            XCTAssertGreaterThan(peak(at: probe, in: waveform), 0.1, "循环铺满：\(probe)s 处重现配乐")
        }
    }

    /// 评审修复 round 1：不可用附加轨（存在但 ≤0.05s——录制未收尾/录完立刻停等日常形态）
    /// 跳过而非整次失败——好轨保全：坏配音不连带吞掉配乐。坏轨排在**前**（跳过后 continue
    /// 须能续装后继轨）。坏轨（0.02s 音频）+ 好轨（0.5s 配乐，循环）→ 导出成功不抛；
    /// 配乐循环探针 0.25 / 1.25 / 1.85s 处均应有声。
    func testMuxAudioTracksSkipsUnusableTrackKeepsGoodOnes() async throws {
        let editedURL = directory.appendingPathComponent("坏轨混音成片.mp4")
        try await makeFixtureVideo(at: editedURL)
        let musicURL = directory.appendingPathComponent("好轨.m4a")
        try makeToneAudioFile(at: musicURL, duration: 0.5, amplitude: 0.8)
        let brokenURL = directory.appendingPathComponent("坏轨.m4a")
        try makeToneAudioFile(at: brokenURL, duration: 0.02, amplitude: 0.8)
        // 坏轨夹具前置自检：时长须落在跳过闸内（AAC 编码器 priming 不应把 0.02s 抬过 0.05s）
        let brokenDuration = try await AVURLAsset(url: brokenURL).load(.duration).seconds
        XCTAssertLessThanOrEqual(brokenDuration, 0.05, "坏轨夹具时长 ≤ 0.05s（实测 \(brokenDuration)s）")

        let outputURL = directory.appendingPathComponent("坏轨混音输出.mp4")
        // 不抛即「坏轨跳过、导出成功」
        try await OfflineZoomRenderer.muxAudioTracks(
            editedURL: editedURL,
            tracks: [OfflineZoomRenderer.AdditionalTrack(url: brokenURL, volume: 1.0, loop: false),
                     OfflineZoomRenderer.AdditionalTrack(url: musicURL, volume: 1.0, loop: true)],
            outputURL: outputURL)

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, 2.0, accuracy: 0.05, "输出时长 == 成片时长")
        let audioTracks = try await output.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1, "原声 + 好轨混成单轨")
        let waveform = await OfflineZoomRenderer.sampleWaveform(sourceURL: outputURL, bucketSeconds: 0.05)
        XCTAssertGreaterThanOrEqual(waveform.count, 40, "波形覆盖整条成片")
        for probe in [0.25, 1.25, 1.85] {
            XCTAssertGreaterThan(peak(at: probe, in: waveform), 0.1, "好轨保全：\(probe)s 处配乐循环有声")
        }
    }

    /// 评审修复 round 1：全部附加轨不可用 → 导出仍成功（不抛），按无附加轨正常导出
    ///（视频 + 原声直插）：时长 == 成片、原声轨保全、无任何附加内容。坏轨两种形态并测：
    /// ≤0.05s 音频（时长闸）+ 不可读文件（loadTracks 抛 → 同走跳过）。
    func testMuxAudioTracksAllTracksUnusableExportsPlain() async throws {
        let editedURL = directory.appendingPathComponent("全坏轨成片.mp4")
        try await makeFixtureVideo(at: editedURL)
        let shortURL = directory.appendingPathComponent("短轨.m4a")
        try makeToneAudioFile(at: shortURL, duration: 0.02, amplitude: 0.8)
        let unreadableURL = directory.appendingPathComponent("不可读.m4a")
        try "not audio".write(to: unreadableURL, atomically: true, encoding: .utf8)

        let outputURL = directory.appendingPathComponent("全坏轨输出.mp4")
        // 不抛即「全部跳过、按无附加轨导出」
        try await OfflineZoomRenderer.muxAudioTracks(
            editedURL: editedURL,
            tracks: [OfflineZoomRenderer.AdditionalTrack(url: shortURL, volume: 1.0, loop: false),
                     OfflineZoomRenderer.AdditionalTrack(url: unreadableURL, volume: 1.0, loop: true)],
            outputURL: outputURL)

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, 2.0, accuracy: 0.05, "输出时长 == 成片时长")
        let audioTracks = try await output.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1, "原声轨保全")
        let audioTrack = try XCTUnwrap(audioTracks.first, "输出应有音轨")
        let audioDuration = try await audioTrack.load(.timeRange).duration.seconds
        XCTAssertEqual(audioDuration, 2.0, accuracy: 0.05, "原声轨覆盖整条成片")
        let waveform = await OfflineZoomRenderer.sampleWaveform(sourceURL: outputURL, bucketSeconds: 0.05)
        XCTAssertGreaterThanOrEqual(waveform.count, 40, "波形覆盖整条成片")
        for probe in [0.25, 0.75, 1.25, 1.85] {
            XCTAssertLessThan(peak(at: probe, in: waveform), 0.02, "无附加内容：\(probe)s 处静音")
        }
    }

    /// Task 11 轨道起点（Ruling L）：非 loop 轨从 `start` 起插——0.5s 配音、start 0.5、成片 2s
    /// → [0.5,1.0) 有声，其前其后静音（从片尾附近起录的旁白必须出现在对应位置，不再从 0 铺）；
    /// 输出时长 / 输出音轨时长仍 == 成片时长（起点不拉长成片）。
    /// 探针口径（控制者裁定）：离轨两端各 ≥ 0.2s——导出会整轨重编码 AAC，且 `sampleWaveform` 对导出
    /// 产物按 ~0.19s（8192 帧）的大包整包取极值，边缘天然糊开 ≤ 1 包；本测钉的是「从 start 起铺」
    /// 的性质，不是编码边缘精度（合成段实测：`[0,+start] empty` + `[start,+0.5] from source [0,+0.5]`）。
    func testMuxAudioTracksHonorsTrackStart() async throws {
        let editedURL = directory.appendingPathComponent("起点混音成片.mp4")
        try await makeFixtureVideo(at: editedURL)
        let voiceoverURL = directory.appendingPathComponent("起点配音.m4a")
        try makeToneAudioFile(at: voiceoverURL, duration: 0.5, amplitude: 0.8)

        let outputURL = directory.appendingPathComponent("起点混音输出.mp4")
        try await OfflineZoomRenderer.muxAudioTracks(
            editedURL: editedURL,
            tracks: [OfflineZoomRenderer.AdditionalTrack(
                url: voiceoverURL, volume: 1.0, loop: false, start: 0.5)],
            outputURL: outputURL)

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, 2.0, accuracy: 0.05, "输出时长 == 成片时长")
        let audioTracks = try await output.loadTracks(withMediaType: .audio)
        let audioTrack = try XCTUnwrap(audioTracks.first, "输出应有音轨")
        let audioDuration = try await audioTrack.load(.timeRange).duration.seconds
        XCTAssertEqual(audioDuration, 2.0, accuracy: 0.05, "输出音轨时长 == 成片时长")
        let waveform = await OfflineZoomRenderer.sampleWaveform(sourceURL: outputURL, bucketSeconds: 0.05)
        XCTAssertGreaterThanOrEqual(waveform.count, 40, "波形覆盖整条成片")
        XCTAssertLessThan(peak(at: 0.25, in: waveform), 0.02, "起点前静音（配音不再从 0 铺）")
        XCTAssertGreaterThan(peak(at: 0.75, in: waveform), 0.1, "[0.5,1.0) 有声")
        XCTAssertLessThan(peak(at: 1.25, in: waveform), 0.02, "配音结束后静音")
    }

    /// Task 11：起点 ≥ 成片时长的轨跳过（记日志、不抛）——start == 成片时长与 start 远超成片
    /// 两例并测；产物只余原声轨、无任何附加内容。
    func testMuxAudioTracksSkipsTrackStartingAtOrPastEnd() async throws {
        let editedURL = directory.appendingPathComponent("越界起点成片.mp4")
        try await makeFixtureVideo(at: editedURL)
        let voiceoverURL = directory.appendingPathComponent("越界配音.m4a")
        try makeToneAudioFile(at: voiceoverURL, duration: 0.5, amplitude: 0.8)

        let outputURL = directory.appendingPathComponent("越界起点输出.mp4")
        // 不抛即「越界轨跳过、导出成功」
        try await OfflineZoomRenderer.muxAudioTracks(
            editedURL: editedURL,
            tracks: [
                OfflineZoomRenderer.AdditionalTrack(url: voiceoverURL, volume: 1.0, loop: false, start: 2.0),
                OfflineZoomRenderer.AdditionalTrack(url: voiceoverURL, volume: 1.0, loop: false, start: 5.0),
            ],
            outputURL: outputURL)

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, 2.0, accuracy: 0.05, "输出时长 == 成片时长")
        let audioTracks = try await output.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1, "只余原声轨")
        let waveform = await OfflineZoomRenderer.sampleWaveform(sourceURL: outputURL, bucketSeconds: 0.05)
        XCTAssertGreaterThanOrEqual(waveform.count, 40, "波形覆盖整条成片")
        for probe in [0.25, 1.25, 1.85] {
            XCTAssertLessThan(peak(at: probe, in: waveform), 0.02, "无附加内容：\(probe)s 处静音")
        }
    }

    /// Task 11：loop 轨起点必须为 0——非 0 按 0 处理（配乐铺满行为不变：0.25s 处即有声）。
    func testMuxAudioTracksLoopTrackIgnoresNonZeroStart() async throws {
        let editedURL = directory.appendingPathComponent("循环起点成片.mp4")
        try await makeFixtureVideo(at: editedURL)
        let musicURL = directory.appendingPathComponent("循环配乐.m4a")
        try makeToneAudioFile(at: musicURL, duration: 0.5, amplitude: 0.8)

        let outputURL = directory.appendingPathComponent("循环起点输出.mp4")
        try await OfflineZoomRenderer.muxAudioTracks(
            editedURL: editedURL,
            tracks: [OfflineZoomRenderer.AdditionalTrack(url: musicURL, volume: 1.0, loop: true, start: 1.0)],
            outputURL: outputURL)

        let output = AVURLAsset(url: outputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, 2.0, accuracy: 0.05, "输出时长 == 成片时长")
        let waveform = await OfflineZoomRenderer.sampleWaveform(sourceURL: outputURL, bucketSeconds: 0.05)
        XCTAssertGreaterThanOrEqual(waveform.count, 40, "波形覆盖整条成片")
        for probe in [0.25, 0.75, 1.25, 1.85] {
            XCTAssertGreaterThan(peak(at: probe, in: waveform), 0.1, "非 0 起点按 0 处理：\(probe)s 处有声")
        }
    }

    // MARK: - 导出逐帧叠层合成（C-1 Task 4：预览/导出同一渲染真源）

    /// 叠层探针共用元素：红色 box（右半幅、全高；opacity 1 → 探针直读 #FF3B30，
    /// 免混底色推算）。归一化左上原点 → 输出画布右半 x ∈ [160, 320)。
    private func overlayBox(start: TimeInterval, end: TimeInterval) -> EditOverlay {
        EditOverlay(start: start, end: end,
                    rect: CGRect(x: 0.5, y: 0, width: 0.5, height: 1),
                    fillHex: "#FF3B30", opacity: 1)
    }

    /// 叠层红 #FF3B30（opacity 1）。
    private let overlayRed = (1.0, 59.0 / 255.0, 48.0 / 255.0)

    /// 零容差逐帧探针（叠层窗内/外取色都必须钉准帧）。
    private func makeOverlayProbeGenerator(_ outputURL: URL) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: outputURL))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return generator
    }

    /// C-1 Task 4 钉测 1：叠层窗口按**成品轴**落位。单源 10s 恒等变换文档 + 红色 box
    /// rect {0.5,0,0.5,1} 窗 [1,2) → 读 t=1.5 帧：右半中心红、左半不是（位置/窗双钉）。
    /// 探针帧 45 标记中心 67.2px（x ∈ [57.6, 76.8]），x 120 / 240 均在标记与叠层边之外。
    func testExportCompositesOverlayAtOutputWindow() async throws {
        let sourceURL = directory.appendingPathComponent("叠层夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL, duration: 10)
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [],
            overlays: [overlayBox(start: 1, end: 2)],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        let generator = makeOverlayProbeGenerator(outputURL)
        let frame = try await generator.image(at: CMTime(seconds: 1.5, preferredTimescale: 600)).image
        try assertPixel(frame, x: 240, y: 90, near: overlayRed, "叠层窗内：右半中心 = box 红")
        try assertPixel(frame, x: 120, y: 90, near: background, "叠层窗内：左半仍是背景（未越界）")
    }

    /// C-1 Task 4 钉测 2（Review Focus 3 成品轴语义）：含定格段文档 + 叠层 → 定格
    /// **输出**窗内见叠层。文档 [0,1) + frozen@1（输出 [1,1.5)）+ [1,2) 倒放（既有定格
    /// 夹具风格）；box 窗 [1.1,1.4) ⊂ 定格输出窗 → 探针 t=1.25 帧见叠层（叠层误按源轴
    /// 解释时会落到倒放段源区间 → 该帧无叠层即失败）。
    func testExportOverlayOverFreezeWindowUsesOutputAxis() async throws {
        let sourceURL = directory.appendingPathComponent("定格叠层夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                     EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5),
                     EditClip(sourceStart: 1, sourceEnd: 2, reversed: true)]
        let document = EditDocument.validate(EditDocument(clips: clips, zoomSegments: []))
        XCTAssertEqual(document.outputDuration, 2.5, accuracy: 1e-9, "夹具文档成片时长")

        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [], clips: clips,
            overlays: [overlayBox(start: 1.1, end: 1.4)],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        let generator = makeOverlayProbeGenerator(outputURL)
        let frame = try await generator.image(at: CMTime(seconds: 1.25, preferredTimescale: 600)).image
        try assertPixel(frame, x: 240, y: 90, near: overlayRed, "定格输出窗内：叠层压在静帧上")
        try assertPixel(frame, x: 120, y: 90, near: background, "定格输出窗内：左半仍是背景")
    }

    /// C-1 Task 4 钉测 3（Review Focus 1 直通支闸）：恒等变换 + 无 adjust + normal 混合
    /// + 叠层（直通支条件全真）→ 有叠层强制走渲染支，帧探针见叠层。无闸时零渲染直通
    /// 会静默吞掉叠层。
    func testExportDirectThroughPathCompositesOverlay() async throws {
        let sourceURL = directory.appendingPathComponent("直通叠层夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [],
            overlays: [overlayBox(start: 1, end: 2)],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        let generator = makeOverlayProbeGenerator(outputURL)
        let frame = try await generator.image(at: CMTime(seconds: 1.5, preferredTimescale: 600)).image
        try assertPixel(frame, x: 240, y: 90, near: overlayRed, "直通支条件全真 + 叠层：帧探针见叠层")
    }

    /// C-1 Task 4 钉测 4：叠层窗外帧原样。box 窗 [1,2)，探针 t=3 帧 → 无叠层色像素
    ///（右半中心回到夹具背景，未被染红）。
    func testExportOverlayOutsideWindowLeavesFrameUnchanged() async throws {
        let sourceURL = directory.appendingPathComponent("叠层窗外夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL, duration: 10)
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [],
            overlays: [overlayBox(start: 1, end: 2)],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        let generator = makeOverlayProbeGenerator(outputURL)
        let frame = try await generator.image(at: CMTime(seconds: 3.0, preferredTimescale: 600)).image
        try assertPixel(frame, x: 240, y: 90, near: background, "叠层窗外：右半中心原样（无叠层色）")
    }

    /// C-1 Task 4 钉测 5（转场合成支）：叠层压在黑场/溶解合成**之后**（与预览层级一致）。
    /// 文档 [0,1)+[1,2)、黑场转场 1s → 窗 [0.5,1.5)，中点 t=1.0 底帧全黑；box 窗 [0.9,1.1)
    /// 覆盖中点 → 探针右半见红（转场支漏合成时中点全黑即失败）、左半全黑。
    func testExportOverlayCompositesOverBlackTransition() async throws {
        let sourceURL = directory.appendingPathComponent("转场叠层夹具源.mp4")
        try await makeFixtureVideo(at: sourceURL)
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                     EditClip(sourceStart: 1, sourceEnd: 2)]
        let outputURL = try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: [], clips: clips,
            transitions: [1: EditTransition(kind: .black, duration: 1.0)],
            overlays: [overlayBox(start: 0.9, end: 1.1)],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264),
            progress: { _ in },
            context: CIContext(options: [.useSoftwareRenderer: true]))

        let generator = makeOverlayProbeGenerator(outputURL)
        let frame = try await generator.image(at: CMTime(seconds: 1.0, preferredTimescale: 600)).image
        try assertPixel(frame, x: 240, y: 90, near: overlayRed, "黑场中点：叠层压在转场上")
        try assertPixel(frame, x: 120, y: 90, near: (0, 0, 0), "黑场中点：左半底帧全黑（无叠层）")
    }
}
