import XCTest
import AppKit
import AVFoundation
import AVKit
import SwiftUI

@testable import Hummingbird

/// 编辑器界面快照夹具（Task 12b）：在测试进程内（测试寄宿于 Hummingbird.app，
/// `TEST_HOST`）用与生产 `ZoomEditorWindowOpener.open(for:viewModel:)` 相同的建窗方式——
/// 同 styleMask / `.darkAqua` / `NSHostingView(rootView: ZoomEditorView(model:viewModel:))`
/// ——离屏渲染整窗为 PNG，供界面任务评审看图（本环境无法用脚本点开应用窗口）。
///
/// 实测口径（Xcode 27.2 / macOS 27.0.1，2026-12-02）：
/// - 从不 orderFront 的窗口：contentView 正常布局到 1440×900，SwiftUI 内容（三栏 /
///   检查器 / 时间线工具栏 / 文本 / SF Symbol / segmented Picker）全部画进位图；
///   视图上的 `.task` / `onAppear` **也会触发**。
/// - 预览区是 AppKit 的 `AVPlayerView`：离屏位图里是黑的——预期现象，不算失败。
/// - `render` 是同步函数，只转 0.5s 主运行循环；要等延迟加载的内容（filmstrip /
///   波形）须在调用前**在模型上 await 到位**（见冒烟测试）。
@MainActor
enum EditorSnapshot {
    enum SnapshotError: Error, LocalizedError {
        case noBitmapRep
        case emptyPNG
        case contentViewNotSized(NSRect)

        var errorDescription: String? {
            switch self {
            case .noBitmapRep: return "bitmapImageRepForCachingDisplay 返回 nil"
            case .emptyPNG: return "PNG 编码结果为空"
            case .contentViewNotSized(let bounds):
                return "contentView 未按请求尺寸铺满：\(bounds)"
            }
        }
    }

    /// 整窗 PNG。建窗方式与生产一致，窗口**不出现在屏幕上**（不 orderFront）。
    /// `initialInspectorTab` 注入检查器初始页签（Task 13b；默认 nil = 画面，生产行为不变）。
    static func render(model: ZoomEditorModel, viewModel: RecordingListViewModel,
                       initialInspectorTab: ZoomEditorView.InspectorTab? = nil,
                       size: CGSize = CGSize(width: 1440, height: 900)) throws -> Data {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: ZoomEditorView(
            model: model, viewModel: viewModel, initialInspectorTab: initialInspectorTab))
        window.contentView = hostingView
        // NSHostingView 的固有尺寸会把窗口缩成内容理想大小（探针实证：100×100 的探针视图
        // 把 200×200 的窗缩成 100×100）——按请求尺寸钉住内容区。
        window.setContentSize(size)
        defer {
            window.orderOut(nil)     // 从未上屏；保险起见仍显式 orderOut
            window.contentView = nil // 拆下宿主视图（停掉视图上的 .task）
        }

        // 给 SwiftUI 的 display link / CA 事务 / AppKit 布局几轮主运行循环
        settle(seconds: 0.5)

        hostingView.layoutSubtreeIfNeeded()
        let bounds = hostingView.bounds
        print("EDITOR_SNAPSHOT content=\(bounds) scale=\(window.backingScaleFactor) visible=\(window.isVisible)")
        guard abs(bounds.width - size.width) < 1, abs(bounds.height - size.height) < 1 else {
            throw SnapshotError.contentViewNotSized(bounds)
        }
        guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw SnapshotError.noBitmapRep
        }
        hostingView.cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]), !data.isEmpty else {
            throw SnapshotError.emptyPNG
        }
        return data
    }

    /// 小步推进主运行循环约 `seconds`（`render` 是同步函数，不能 await）。
    private static func settle(seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }
}

/// 像素统计（断言「不是一片空白」用）：按步长采样、打包 RGB 为 UInt32 计数。
enum PixelStats {
    struct Summary {
        let sampled: Int
        let distinctColors: Int
    }

    /// `region` 为位图坐标（原点在左上；nil = 整图），按 `step` 隔行隔列采样。
    static func summarize(_ rep: NSBitmapImageRep, region: CGRect? = nil, step: Int = 4) -> Summary {
        precondition(rep.bitsPerSample == 8, "只支持 8 位位图")
        precondition(!rep.isPlanar, "只支持非平面位图")
        let bytesPerPixel = rep.bitsPerPixel / 8
        let bytesPerRow = rep.bytesPerRow
        let totalWidth = rep.pixelsWide, totalHeight = rep.pixelsHigh
        let rect = region?.integral ?? CGRect(x: 0, y: 0, width: totalWidth, height: totalHeight)
        let x0 = max(0, Int(rect.minX)), x1 = min(totalWidth, Int(rect.maxX))
        let y0 = max(0, Int(rect.minY)), y1 = min(totalHeight, Int(rect.maxY))
        guard let base = rep.bitmapData, x0 < x1, y0 < y1 else {
            return Summary(sampled: 0, distinctColors: 0)
        }
        var colors = Set<UInt32>()
        var sampled = 0
        for y in Swift.stride(from: y0, to: y1, by: step) {
            let row = base + y * bytesPerRow
            for x in Swift.stride(from: x0, to: x1, by: step) {
                let pixel = row + x * bytesPerPixel
                colors.insert(UInt32(pixel[0]) << 16 | UInt32(pixel[1]) << 8 | UInt32(pixel[2]))
                sampled += 1
            }
        }
        return Summary(sampled: sampled, distinctColors: colors.count)
    }
}

/// Task 16 时间线快照夹具：逐帧灰度递增的影片。共享 `EditorMovieFixture` 的帧是纯黑，
/// 看不出倒放段是否镜像帧序——本夹具让时间越靠后的帧越亮，倒放块应呈现「左亮右暗」。
enum ColorRampMovieFixture {
    /// 亮度从 `startLevel` 线性递增到 `endLevel`（默认 30…230——原倒放对照口径不变；
    /// Phase B-2 素材卡快照可调高起点让首帧缩略图可见）。
    static func makeMovie(at url: URL, seconds: TimeInterval = 4,
                          startLevel: Int32 = 30, endLevel: Int32 = 230) async throws {
        let writer = try AVAssetWriter(url: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 320,
            AVVideoHeightKey: 180,
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 180,
            ])
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let frameCount = Int((seconds * 30).rounded())
        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            var pixelBuffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(
                kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, nil, &pixelBuffer),
                kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixelBuffer)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                let height = CVPixelBufferGetHeight(buffer)
                // 亮度 start…end 线性递增（BW 全通道同值 → 灰度）。
                let level = Int32(Double(startLevel)
                    + Double(endLevel - startLevel) * Double(frame) / Double(max(frameCount - 1, 1)))
                for row in 0..<height {
                    memset(base.advanced(by: row * bytesPerRow), level, bytesPerRow)
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(
                buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)),
                "色带夹具帧 \(frame) 写入失败：\(String(describing: writer.error))")
        }
        input.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        XCTAssertEqual(writer.status, .completed)
    }
}

final class EditorSnapshotTests: XCTestCase {
    /// 快照输出目录：环境变量 `HUMMINGBIRD_SNAPSHOT_DIR` 优先，否则临时目录下固定子目录。
    /// 注意：测试宿主带 App Sandbox，只能写容器内路径；且容器目录对宿主外的工具不可读
    /// ——评审取图请用 xcresult 里的同名 `XCTAttachment`（keepAlways）：
    /// `xcrun xcresulttool export attachments --path <xcresult> --output-path <dir>`。
    /// 经 xcodebuild 传环境变量须加 `TEST_RUNNER_` 前缀（`TEST_RUNNER_HUMMINGBIRD_SNAPSHOT_DIR`）。
    static var outputDirectory: URL {
        let override = ProcessInfo.processInfo.environment["HUMMINGBIRD_SNAPSHOT_DIR"]
        if let override, !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("hummingbird-snapshots", isDirectory: true)
    }

    @MainActor
    func testEditorSnapshotRendersInspector() async throws {
        // 模型级装配（同 EditDocumentTests 既有方式）：真实影片夹具 + 列表模型 + 编辑器模型
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorSnapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("快照夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        XCTAssertEqual(model.sourceDuration, 4, accuracy: 0.1, "4 秒夹具装载")

        // 非默认画面变换（缩放 1.5、旋转 10°）让截图有辨识度
        var transform = EditTransform()
        transform.scale = 1.5
        transform.rotationDegrees = 10
        model.setTransform(transform)
        XCTAssertEqual(model.transform.scale, 1.5)
        XCTAssertEqual(model.transform.rotationDegrees, 10)

        // 延迟加载的内容在渲染前等到位：时间线缩略图是后台抽帧（进程级缓存），render 同步
        // 只转 0.5s 运行循环，冷启动抽帧可能赶不上——先手动启动并 await（夹具无音轨，波形恒空）。
        let loadStarted = Date()
        model.loadFilmstrip()
        model.loadWaveform()
        while model.filmstrips[nil] == nil, Date().timeIntervalSince(loadStarted) < 5 {
            try await Task.sleep(for: .milliseconds(50))
        }
        let filmstripWait = Date().timeIntervalSince(loadStarted)
        XCTAssertNotNil(model.filmstrips[model.clips.first?.sourceID], "缩略图应在 5s 内到位（夹具有视频轨）")
        XCTAssertEqual(model.waveforms[nil]?.count ?? 0, 0, "夹具无音轨 → 波形为空")

        let started = Date()
        let png = try EditorSnapshot.render(model: model, viewModel: vm)
        let elapsed = Date().timeIntervalSince(started)

        let outputDirectory = Self.outputDirectory
        // 尽力写入（Task 13b）：测试宿主带 App Sandbox，`HUMMINGBIRD_SNAPSHOT_DIR` 指向容器外
        // 时写入会被拒——不能因此让环境变量弄红全量。可靠取图仍走 xcresult 附件（keepAlways）。
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = outputDirectory.appendingPathComponent("editor-smoke.png")
        try? png.write(to: outputURL)
        print("EDITOR_SNAPSHOT_PNG=\(outputURL.path) bytes=\(png.count) "
            + "render=\(String(format: "%.2f", elapsed))s filmstripWait=\(String(format: "%.2f", filmstripWait))s")

        let attachment = XCTAttachment(uniformTypeIdentifier: "public.png", name: "editor-smoke.png", payload: png)
        attachment.lifetime = .keepAlways
        add(attachment)

        // 不是一片空白 / 纯色：整图与四个区域（左素材栏 / 中播放器 / 右检查器 / 底部时间线）
        // 各自要有内容——平色背景 = 1 种颜色；实测 2x 屏整图 300+、各区域 170+。
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png), "PNG 解码")
        XCTAssertGreaterThanOrEqual(rep.pixelsWide, 1440, "位图至少 1x（实测 Retina 2x = 2880）")
        XCTAssertGreaterThanOrEqual(rep.pixelsHigh, 900, "位图至少 1x（实测 Retina 2x = 1800）")
        XCTAssertEqual(CGFloat(rep.pixelsWide) / CGFloat(rep.pixelsHigh), 1440.0 / 900.0, accuracy: 0.01,
                       "位图宽高比 = 1440×900")
        let whole = PixelStats.summarize(rep)
        print("EDITOR_SNAPSHOT pixels=\(rep.pixelsWide)x\(rep.pixelsHigh) distinct(whole, step 4)=\(whole.distinctColors)")
        XCTAssertGreaterThan(whole.distinctColors, 64, "整图不止几种颜色（纯色/空白 = 1）")

        let scaleX = CGFloat(rep.pixelsWide) / 1440, scaleY = CGFloat(rep.pixelsHigh) / 900
        let regions: [(String, CGRect)] = [
            ("左侧素材栏", CGRect(x: 0, y: 43, width: 1440 * 0.30, height: 526)),
            ("中间播放器", CGRect(x: 1440 * 0.30 + 1, y: 43, width: 1440 * 0.41 - 2, height: 526)),
            ("右侧检查器", CGRect(x: 1440 * 0.71 + 1, y: 43, width: 1440 * 0.29 - 1, height: 526)),
            ("底部时间线", CGRect(x: 0, y: 570, width: 1440, height: 330)),
        ]
        for (name, rect) in regions {
            let summary = PixelStats.summarize(
                rep, region: CGRect(x: rect.minX * scaleX, y: rect.minY * scaleY,
                                    width: rect.width * scaleX, height: rect.height * scaleY),
                step: 2)
            print("EDITOR_SNAPSHOT region \(name): distinct=\(summary.distinctColors) sampled=\(summary.sampled)")
            XCTAssertGreaterThan(summary.distinctColors, 16, "\(name) 有内容（纯背景 = 1 种颜色）")
        }
    }

    /// Task 13b 画面面板快照：缩放 1.5、旋转 10°、缩放有播放头处关键帧、等比缩放关闭
    /// → 面板应显示「位置大小」节 + 缩放 X / 缩放 Y 两行 + 位置 / 旋转 / 圆角 / 对齐 / 混合。
    /// 附件（keepAlways）经 `xcresulttool export attachments` 取出后拷到 `.superpowers/…`
    /// 的 `task-13b-inspector-video.png` 供评审看图。
    @MainActor
    func testInspectorVideoPanelSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorSnapshot-VideoPanel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("画面面板快照.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        var transform = EditTransform()
        transform.scale = 1.5
        transform.rotationDegrees = 10
        model.setTransform(transform)
        // 缩放打一个播放头处关键帧 + 等比关闭（scaleY = 播放头处生效 scale）。
        model.seek(to: 1)
        model.toggleTransformKeyframe(.scale)
        model.setProportionalScale(false)
        XCTAssertEqual(model.transform.scale, 1.5, accuracy: 1e-9)
        XCTAssertEqual(model.transform.scaleY ?? 0, 1.5, accuracy: 1e-9)
        XCTAssertFalse(model.isProportionalScale)
        XCTAssertEqual(model.transformKeyframeTimes(.scale), [1])
        XCTAssertTrue(model.hasTransformKeyframe(atPlayhead: .scale), "播放头在帧上 → 菱形实心")

        // 时间线缩略图是后台抽帧——渲染前在模型上 await 到位（同冒烟测试）。
        let pending = Date()
        model.loadFilmstrip()
        while model.filmstrips[model.clips.first?.sourceID] == nil, Date().timeIntervalSince(pending) < 5 {
            try await Task.sleep(for: .milliseconds(50))
        }

        let png = try EditorSnapshot.render(model: model, viewModel: vm, initialInspectorTab: .video)
        let outputDirectory = Self.outputDirectory
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = outputDirectory.appendingPathComponent("task-13b-inspector-video.png")
        try? png.write(to: outputURL)
        print("INSPECTOR_SNAPSHOT_PNG=\(outputURL.path) bytes=\(png.count)")

        let attachment = XCTAttachment(
            uniformTypeIdentifier: "public.png", name: "task-13b-inspector-video.png", payload: png)
        attachment.lifetime = .keepAlways
        add(attachment)

        let rep = try XCTUnwrap(NSBitmapImageRep(data: png), "PNG 解码")
        XCTAssertGreaterThanOrEqual(rep.pixelsWide, 1440)
        XCTAssertGreaterThanOrEqual(rep.pixelsHigh, 900)
        let scaleX = CGFloat(rep.pixelsWide) / 1440, scaleY = CGFloat(rep.pixelsHigh) / 900
        let region = CGRect(x: 1440 * 0.71 * scaleX, y: 43 * scaleY,
                            width: 1440 * 0.29 * scaleX, height: 526 * scaleY)
        let summary = PixelStats.summarize(rep, region: region, step: 2)
        print("INSPECTOR_SNAPSHOT region right distinct=\(summary.distinctColors)")
        XCTAssertGreaterThan(summary.distinctColors, 16, "右检查器有内容（纯背景 = 1 种颜色）")
    }

    /// Task 17 音轨面板配音行快照：`initialInspectorTab: .audio` 注入音频页，模型预设一条配音
    ///（音量 60%、起点 2.5s）→ 渲染整窗导出 PNG，供评审核对配音行布局 / 文案。
    /// 录制中状态需要真录音（麦克风 + 权限），不在此拍——见任务报告。
    @MainActor
    func testVoiceoverRowSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorSnapshot-Voiceover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("配音行快照.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        // 预设配音槽（文件名 / 音量 / 起点三字段）→ 面板应显示音量行、文件名 · 起点、删除 / 重录。
        model.voiceover = EditVoiceover(
            fileName: "旁白录音.m4a", volume: 0.6, startOutputTime: 2.5)

        // 时间线缩略图是后台抽帧——渲染前在模型上 await 到位（同其他快照）。
        let pending = Date()
        model.loadFilmstrip()
        while model.filmstrips[model.clips.first?.sourceID] == nil, Date().timeIntervalSince(pending) < 5 {
            try await Task.sleep(for: .milliseconds(50))
        }

        let png = try EditorSnapshot.render(model: model, viewModel: vm, initialInspectorTab: .audio)
        let outputDirectory = Self.outputDirectory
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = outputDirectory.appendingPathComponent("task-17-voiceover.png")
        try? png.write(to: outputURL)
        print("VOICEOVER_SNAPSHOT_PNG=\(outputURL.path) bytes=\(png.count)")

        let attachment = XCTAttachment(
            uniformTypeIdentifier: "public.png", name: "task-17-voiceover.png", payload: png)
        attachment.lifetime = .keepAlways
        add(attachment)

        let rep = try XCTUnwrap(NSBitmapImageRep(data: png), "PNG 解码")
        XCTAssertGreaterThanOrEqual(rep.pixelsWide, 1440)
        XCTAssertGreaterThanOrEqual(rep.pixelsHigh, 900)
        let scaleX = CGFloat(rep.pixelsWide) / 1440, scaleY = CGFloat(rep.pixelsHigh) / 900
        // 音频页在右检查器（x ≈ 71%…100%）；音轨卡位于页签条下方上半区。
        let region = CGRect(x: 1440 * 0.71 * scaleX, y: 100 * scaleY,
                            width: 1440 * 0.29 * scaleX, height: 520 * scaleY)
        let summary = PixelStats.summarize(rep, region: region, step: 2)
        print("VOICEOVER_SNAPSHOT region distinct=\(summary.distinctColors)")
        XCTAssertGreaterThan(summary.distinctColors, 16, "音频页有内容（纯背景 = 1 种颜色）")
    }

    /// Task 14 时间线工具栏快照：模型建好即可（不需要特殊变换），离屏渲染整窗 → 导出
    /// PNG（附件 keepAlways），控制者 Read 图核对图标顺序与置灰状态。导出方法见
    /// `task-12b-report.md` §4：`xcrun xcresulttool export attachments`。
    @MainActor
    func testTimelineToolbarSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorSnapshot-Toolbar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("工具栏快照.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        XCTAssertFalse(model.clips.isEmpty, "夹具装载后应有片段（工具栏统计/按钮可用）")

        // 时间线缩略图是后台抽帧——渲染前在模型上 await 到位（同冒烟测试）。
        let pending = Date()
        model.loadFilmstrip()
        while model.filmstrips[model.clips.first?.sourceID] == nil, Date().timeIntervalSince(pending) < 5 {
            try await Task.sleep(for: .milliseconds(50))
        }

        let png = try EditorSnapshot.render(model: model, viewModel: vm)
        let outputDirectory = Self.outputDirectory
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = outputDirectory.appendingPathComponent("task-14-toolbar.png")
        try? png.write(to: outputURL)
        print("TOOLBAR_SNAPSHOT_PNG=\(outputURL.path) bytes=\(png.count)")

        let attachment = XCTAttachment(
            uniformTypeIdentifier: "public.png", name: "task-14-toolbar.png", payload: png)
        attachment.lifetime = .keepAlways
        add(attachment)

        let rep = try XCTUnwrap(NSBitmapImageRep(data: png), "PNG 解码")
        XCTAssertGreaterThanOrEqual(rep.pixelsWide, 1440)
        XCTAssertGreaterThanOrEqual(rep.pixelsHigh, 900)
        let scaleX = CGFloat(rep.pixelsWide) / 1440, scaleY = CGFloat(rep.pixelsHigh) / 900
        // 时间线工具栏在底部时间线区顶部（窗高 900、时间线 330 → 约 y 570…620）。
        let region = CGRect(x: 0, y: 570 * scaleY, width: 1440 * scaleX, height: 60 * scaleY)
        let summary = PixelStats.summarize(rep, region: region, step: 2)
        print("TOOLBAR_SNAPSHOT region distinct=\(summary.distinctColors) sampled=\(summary.sampled)")
        XCTAssertGreaterThan(summary.distinctColors, 16, "工具栏有内容（纯背景 = 1 种颜色）")
    }

    /// 预览探针（Task 13b 扩展）：`.scaleEffect` / `.rotationEffect` 是否真的作用于 AppKit 宿主的
    /// 视图树——单看 `AVPlayerView` 自身与直接父视图不够（变换可能落在更上层的 SwiftUI 包装层）。
    /// 沿 `superview` 链一路打印到 `contentView`（含）每一层的视图类名 / frame / bounds /
    /// `layer.affineTransform`；另在 `.brightness / .contrast / .saturation` 非恒等时打印各层
    /// `layer?.filters`。**不下断言**——数据与判读原样写进报告，不为得到「变了」的结论调整探针。
    @MainActor
    func testPreviewProbeReportsAVPlayerViewGeometry() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PreviewProbe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("预览探针.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: ZoomEditorView(model: model, viewModel: vm))
        window.contentView = hostingView
        window.setContentSize(CGSize(width: 1440, height: 900))
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        spin(0.5)
        hostingView.layoutSubtreeIfNeeded()

        func dumpChain(_ label: String) {
            guard let playerView = firstSubview(of: AVPlayerView.self, in: hostingView) else {
                print("PREVIEW_PROBE[\(label)] AVPlayerView 未找到")
                return
            }
            print("PREVIEW_PROBE[\(label)] 祖先链（player → contentView）：")
            for (depth, current) in ancestorChain(from: playerView, upTo: hostingView).enumerated() {
                let layer = current.layer
                let affine = layer.map { "\($0.affineTransform())" } ?? "nil（无 layer）"
                let filters: String
                if let layer {
                    filters = layer.filters.map { "filters.count=\($0.count)" } ?? "filters=nil"
                } else {
                    filters = "filters=n/a（无 layer）"
                }
                let className = String(describing: type(of: current))
                print("  [\(depth)] \(className) frame=\(current.frame) bounds=\(current.bounds) "
                    + "layer.affineTransform=\(affine) \(filters)")
            }
        }

        dumpChain("①恒等")
        var transform = EditTransform()
        transform.scale = 0.5
        model.setTransform(transform)
        spin(0.3)
        dumpChain("②scale=0.5")
        transform.scale = 1
        transform.rotationDegrees = 45
        model.setTransform(transform)
        spin(0.3)
        dumpChain("③rotation=45°")

        // 滤镜检查（Core Animation `layer.filters`，不在 affineTransform 里）。
        var adjust = EditAdjust()
        adjust.brightness = 0.2
        adjust.contrast = 1.2
        adjust.saturation = 1.3
        model.setAdjust(adjust)
        spin(0.3)
        dumpChain("④adjust 非恒等（filters）")
    }

    /// 非等比缩放预览（评审 round 1）：等比关、scale = 1.5、scaleY = 0.6 → 承载播放器的
    /// SwiftUI representable 宿主层 affineTransform 的 a ≈ 1.5、d ≈ 0.6（CA 仿射
    /// `a b c d tx ty`，缩放落 a/d）。负向对照：等比（scaleY == nil）时同一层 a == d。
    /// 变异验证：生产侧改回 `.scaleEffect(t.scale)` → 本测试 d 断言变红。
    @MainActor
    func testPreviewAppliesNonUniformScale() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PreviewNonUniform-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("非等比预览.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        var transform = EditTransform()
        transform.scale = 1.5
        model.setTransform(transform)
        model.setProportionalScale(false)       // scaleY = 生效 scale 1.5
        model.setTransformValue(.scaleY, 0.6)   // 非等比：纵向 0.6
        XCTAssertEqual(model.transform.scale, 1.5, accuracy: 1e-9)
        XCTAssertEqual(model.transform.scaleY ?? 0, 0.6, accuracy: 1e-9)
        XCTAssertFalse(model.isProportionalScale)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: ZoomEditorView(model: model, viewModel: vm))
        window.contentView = hostingView
        window.setContentSize(CGSize(width: 1440, height: 900))
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        spin(0.5)
        hostingView.layoutSubtreeIfNeeded()

        let hostLayer = try XCTUnwrap(playerHostView(in: hostingView)?.layer,
                                      "找到承载播放器的宿主层（AVPlayerView 的父视图）")
        let nonUniform = hostLayer.affineTransform()
        print("PREVIEW_NONUNIFORM host.layer.affineTransform=\(nonUniform) "
            + "a=\(nonUniform.a) d=\(nonUniform.d)")
        XCTAssertEqual(nonUniform.a, 1.5, accuracy: 0.05, "x 缩放 1.5 落在 a")
        XCTAssertEqual(nonUniform.d, 0.6, accuracy: 0.05, "y 缩放 0.6 落在 d")

        // 负向对照：等比（scaleY == nil）→ 同一层 a == d
        model.setProportionalScale(true)
        spin(0.3)
        let proportional = try XCTUnwrap(
            playerHostView(in: hostingView)?.layer?.affineTransform(),
            "等比态找到宿主层")
        print("PREVIEW_NONUNIFORM proportional host.layer.affineTransform=\(proportional) "
            + "a=\(proportional.a) d=\(proportional.d)")
        XCTAssertEqual(proportional.a, proportional.d, accuracy: 0.05, "等比时 a == d")
    }

    /// 非等比 + 旋转的复合顺序（评审 round 2）：期望值直接复刻导出
    /// `applyingFrameTransform` 的构造顺序（translation → `rotated(by:)` → `scaledBy(x:y:)`），
    /// 不手抄常量。CoreGraphics 的 rotated / scaledBy 是**前乘**，故其点映射实际是
    /// 「先缩放、再旋转」；预览的 `scaleEffect → rotationEffect` 顺序必须得到同一线性矩阵
    /// （反序得到另一矩阵——非等比 + 旋转时预览与成片不同形）。
    @MainActor
    func testPreviewMatchesExportCompositionOrder() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PreviewComposition-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("复合顺序.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        var transform = EditTransform()
        transform.scale = 1.5
        transform.scaleY = 0.6
        transform.rotationDegrees = 10
        model.setTransform(transform)
        XCTAssertEqual(model.transform.scale, 1.5, accuracy: 1e-9)
        XCTAssertEqual(model.transform.scaleY ?? 0, 0.6, accuracy: 1e-9)
        XCTAssertEqual(model.transform.rotationDegrees, 10, accuracy: 1e-9)
        XCTAssertFalse(model.isProportionalScale)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: ZoomEditorView(model: model, viewModel: vm))
        window.contentView = hostingView
        window.setContentSize(CGSize(width: 1440, height: 900))
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        spin(0.5)
        hostingView.layoutSubtreeIfNeeded()

        let hostLayer = try XCTUnwrap(playerHostView(in: hostingView)?.layer,
                                      "找到承载播放器的宿主层（AVPlayerView 的父视图）")
        let actual = hostLayer.affineTransform()
        // 期望值完全复刻导出实现（OfflineZoomRenderer.applyingFrameTransform）的构造顺序：
        // 起点 translation → rotated(by:) → scaledBy(x:y:)。CoreGraphics 这两个方法是前乘，
        // 点映射实际是「先缩放、再旋转」；平移只影响 tx/ty，不影响 a/b/c/d。
        let radians = CGFloat(10.0 * Double.pi / 180)
        var expected = CGAffineTransform(translationX: 720, y: 450)
        expected = expected.rotated(by: radians)
        expected = expected.scaledBy(x: 1.5, y: 0.6)
        print("PREVIEW_COMPOSITION actual=\(actual) expected=\(expected) "
            + "actual(a,b,c,d)=(\(actual.a), \(actual.b), \(actual.c), \(actual.d)) "
            + "expected=(\(expected.a), \(expected.b), \(expected.c), \(expected.d))")
        XCTAssertEqual(actual.a, expected.a, accuracy: 0.01, "a 分量与导出口径一致")
        XCTAssertEqual(actual.b, expected.b, accuracy: 0.01, "b 分量与导出口径一致")
        XCTAssertEqual(actual.c, expected.c, accuracy: 0.01, "c 分量与导出口径一致")
        XCTAssertEqual(actual.d, expected.d, accuracy: 0.01, "d 分量与导出口径一致")

        // 评审 I1：镜像分支——flipH 并进 x 缩放符号（导出实现 scaledBy(x: -scale)），
        // 预览必须同形；此前预览漏掉 flipH，工具栏镜像按钮零效果。
        var flipped = transform
        flipped.flipH = true
        model.setTransform(flipped)
        XCTAssertTrue(model.transform.flipH)
        spin(0.3)
        let flippedActual = try XCTUnwrap(
            playerHostView(in: hostingView)?.layer?.affineTransform(), "镜像态找到宿主层")
        var flippedExpected = CGAffineTransform(translationX: 720, y: 450)
        flippedExpected = flippedExpected.rotated(by: radians)
        flippedExpected = flippedExpected.scaledBy(x: -1.5, y: 0.6)
        print("PREVIEW_COMPOSITION_FLIP actual=\(flippedActual) expected=\(flippedExpected)")
        XCTAssertEqual(flippedActual.a, flippedExpected.a, accuracy: 0.01, "镜像 a 与导出口径一致")
        XCTAssertEqual(flippedActual.b, flippedExpected.b, accuracy: 0.01, "镜像 b 与导出口径一致")
        XCTAssertEqual(flippedActual.c, flippedExpected.c, accuracy: 0.01, "镜像 c 与导出口径一致")
        XCTAssertEqual(flippedActual.d, flippedExpected.d, accuracy: 0.01, "镜像 d 与导出口径一致")
        XCTAssertLessThan(flippedActual.a, 0, "a 符号翻转（镜像生效）")
        XCTAssertGreaterThan(flippedActual.d, 0, "d 保持正向")
    }

    /// Task 15 合成窗快照：4s 夹具在 2s 处分割、右半段（[2,4)）倒放，播放头停在 3s
    /// （倒放窗中间）。离屏预览区是黑的、覆盖层多半也不出帧（不为此改造生产代码）——
    /// 本快照只确认时间线/检查器没被播放时钟改动弄坏。PNG 经 xcresult 附件
    /// （keepAlways）导出后拷到 `.superpowers/…/task-15-synth.png` 供评审看图。
    @MainActor
    func testSynthWindowSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorSnapshot-Synth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("合成窗快照.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        XCTAssertEqual(model.sourceDuration, 4, accuracy: 0.1, "4 秒夹具装载")

        // 2s 处分割 → 右半段倒放；播放头停在 3s（倒放窗 [2,4) 的正中）。
        model.seek(to: 2)
        model.splitAtPlayhead()
        XCTAssertEqual(model.clips.count, 2, "分割成两段")
        model.seek(to: 3)
        model.toggleReversedAtPlayhead()
        XCTAssertTrue(model.clips[1].reversed, "右半段倒放")
        XCTAssertEqual(model.playhead, 3, accuracy: 1e-9, "播放头停在倒放窗中间")
        XCTAssertEqual(
            SynthPlaybackClock.window(containing: model.playhead, document: model.clipsDocument)?.reversed,
            true, "播放头落在倒放合成窗内")

        // 时间线缩略图是后台抽帧——渲染前在模型上 await 到位（同其它快照）。
        let pending = Date()
        model.loadFilmstrip()
        while model.filmstrips[model.clips.first?.sourceID] == nil, Date().timeIntervalSince(pending) < 5 {
            try await Task.sleep(for: .milliseconds(50))
        }

        let png = try EditorSnapshot.render(model: model, viewModel: vm)
        let outputDirectory = Self.outputDirectory
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = outputDirectory.appendingPathComponent("task-15-synth.png")
        try? png.write(to: outputURL)
        print("SYNTH_SNAPSHOT_PNG=\(outputURL.path) bytes=\(png.count)")

        let attachment = XCTAttachment(
            uniformTypeIdentifier: "public.png", name: "task-15-synth.png", payload: png)
        attachment.lifetime = .keepAlways
        add(attachment)

        let rep = try XCTUnwrap(NSBitmapImageRep(data: png), "PNG 解码")
        XCTAssertGreaterThanOrEqual(rep.pixelsWide, 1440)
        XCTAssertGreaterThanOrEqual(rep.pixelsHigh, 900)
        let scaleX = CGFloat(rep.pixelsWide) / 1440, scaleY = CGFloat(rep.pixelsHigh) / 900
        let regions: [(String, CGRect)] = [
            ("右侧检查器", CGRect(x: 1440 * 0.71, y: 43, width: 1440 * 0.29, height: 526)),
            ("底部时间线", CGRect(x: 0, y: 570, width: 1440, height: 330)),
        ]
        for (name, rect) in regions {
            let summary = PixelStats.summarize(
                rep, region: CGRect(x: rect.minX * scaleX, y: rect.minY * scaleY,
                                    width: rect.width * scaleX, height: rect.height * scaleY),
                step: 2)
            print("SYNTH_SNAPSHOT region \(name): distinct=\(summary.distinctColors) sampled=\(summary.sampled)")
            XCTAssertGreaterThan(summary.distinctColors, 16, "\(name) 有内容（纯背景 = 1 种颜色）")
        }
    }

    /// Task 16 时间线合成段快照：4s 色带夹具 → 2s 处定格 3s（[0,2) + 定格 + [2,4)）
    /// → 末段（原 [2,4)）倒放；播放头停在定格窗内、选中定格段并切到变速面板。
    /// 用于核对：定格块缩略/「定格」caption/右端时长角标、倒放块「倒放」caption 与
    /// 镜像帧序（左亮右暗）、合成段旁无接缝把手热区（静态图只看得见 caption/角标）。
    @MainActor
    func testTimelineSynthBlocksSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorSnapshot-SynthBlocks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("时间线合成段快照.mp4")
        try await ColorRampMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        XCTAssertEqual(model.sourceDuration, 4, accuracy: 0.1, "4 秒夹具装载")

        // 2s 处定格 3s：clips = [0,2) + 定格[2,5) + [2,4)，总长 7s。
        model.seek(to: 2)
        model.freezeAtPlayhead(duration: 3)
        XCTAssertEqual(model.clips.count, 3, "定格插入一段")
        XCTAssertEqual(model.clips[1].frozenDuration ?? 0, 3, accuracy: 1e-9)
        XCTAssertEqual(model.selectedClipIndex, 1, "定格后选中定格段")

        // 末段倒放：先清定格选中，避免 toggleReversed 目标落到定格段（定格段拒绝翻转）。
        model.selectedClipIndex = nil
        model.seek(to: 6) // 末段 [5,7) 内
        model.toggleReversedAtPlayhead()
        XCTAssertTrue(model.clips[2].reversed, "末段倒放")
        XCTAssertEqual(model.clipsDocument.mutedOutputWindows().count, 1,
                       "仅定格静音窗（倒放段音频反转出声——E 批 Task 6 有意变更）")

        // 回到定格窗并把选中复位到定格段 → 右侧变速面板显示「定格时长」。
        model.seek(to: 3)
        model.selectedClipIndex = 1

        // 色带缩略图是后台抽帧——渲染前在模型上 await 到位（同其它快照）。
        let pending = Date()
        model.loadFilmstrip()
        while model.filmstrips[model.clips.first?.sourceID] == nil, Date().timeIntervalSince(pending) < 5 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(model.filmstrips[model.clips.first?.sourceID], "色带缩略图应在 5s 内到位")

        let png = try EditorSnapshot.render(
            model: model, viewModel: vm, initialInspectorTab: .speed)
        let outputDirectory = Self.outputDirectory
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = outputDirectory.appendingPathComponent("task-16-timeline.png")
        try? png.write(to: outputURL)
        print("TIMELINE_SYNTH_SNAPSHOT_PNG=\(outputURL.path) bytes=\(png.count)")

        let attachment = XCTAttachment(
            uniformTypeIdentifier: "public.png", name: "task-16-timeline.png", payload: png)
        attachment.lifetime = .keepAlways
        add(attachment)

        let rep = try XCTUnwrap(NSBitmapImageRep(data: png), "PNG 解码")
        XCTAssertGreaterThanOrEqual(rep.pixelsWide, 1440)
        XCTAssertGreaterThanOrEqual(rep.pixelsHigh, 900)
        let scaleX = CGFloat(rep.pixelsWide) / 1440, scaleY = CGFloat(rep.pixelsHigh) / 900
        let regions: [(String, CGRect)] = [
            ("右侧变速面板", CGRect(x: 1440 * 0.71, y: 43, width: 1440 * 0.29, height: 526)),
            ("底部时间线", CGRect(x: 0, y: 570, width: 1440, height: 330)),
        ]
        for (name, rect) in regions {
            let summary = PixelStats.summarize(
                rep, region: CGRect(x: rect.minX * scaleX, y: rect.minY * scaleY,
                                    width: rect.width * scaleX, height: rect.height * scaleY),
                step: 2)
            print("TIMELINE_SYNTH_SNAPSHOT region \(name): distinct=\(summary.distinctColors) sampled=\(summary.sampled)")
            XCTAssertGreaterThan(summary.distinctColors, 16, "\(name) 有内容（纯背景 = 1 种颜色）")
        }
    }

    /// Task 16 工具栏快照：验证 `textformat.characters`（纯字形，不是「格式」两字）与
    /// 02.png 尾部收紧（特效/复制片段紧邻智能裁剪，剪刀收在麦克风之前）。
    @MainActor
    func testToolbarIconFixesSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorSnapshot-ToolbarFixes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("工具栏图标修整.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        XCTAssertFalse(model.clips.isEmpty, "夹具装载后应有片段")

        let pending = Date()
        model.loadFilmstrip()
        while model.filmstrips[model.clips.first?.sourceID] == nil, Date().timeIntervalSince(pending) < 5 {
            try await Task.sleep(for: .milliseconds(50))
        }

        let png = try EditorSnapshot.render(model: model, viewModel: vm)
        let outputDirectory = Self.outputDirectory
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = outputDirectory.appendingPathComponent("task-16-toolbar.png")
        try? png.write(to: outputURL)
        print("TOOLBAR_FIXES_SNAPSHOT_PNG=\(outputURL.path) bytes=\(png.count)")

        let attachment = XCTAttachment(
            uniformTypeIdentifier: "public.png", name: "task-16-toolbar.png", payload: png)
        attachment.lifetime = .keepAlways
        add(attachment)

        let rep = try XCTUnwrap(NSBitmapImageRep(data: png), "PNG 解码")
        XCTAssertGreaterThanOrEqual(rep.pixelsWide, 1440)
        XCTAssertGreaterThanOrEqual(rep.pixelsHigh, 900)
        let scaleX = CGFloat(rep.pixelsWide) / 1440, scaleY = CGFloat(rep.pixelsHigh) / 900
        let region = CGRect(x: 0, y: 570 * scaleY, width: 1440 * scaleX, height: 60 * scaleY)
        let summary = PixelStats.summarize(rep, region: region, step: 2)
        print("TOOLBAR_FIXES_SNAPSHOT region distinct=\(summary.distinctColors) sampled=\(summary.sampled)")
        XCTAssertGreaterThan(summary.distinctColors, 16, "工具栏有内容（纯背景 = 1 种颜色）")
    }

    /// Task 19b 时间线格线快照（jy.png + 02.png 双参照）：时间线画布独立离屏渲染
    ///（不经整窗——缩放量级须精确可控；暗色 appearance 与参照一致）。两张：
    /// - 秒级穿透：12s 夹具、画布 1000pt、zoom 1 → 83.3pt/s（major=1s 档、细分 0.2s
    ///   格线 alpha 0.10；pxPerFrame = 2.8 < 6 → 帧级关）→ `2026-12-04-gridlines.png`；
    /// - 帧级放大：zoom 3 → 250pt/s（major=0.5s 档、pxPerFrame = 8.33 ≥ 6 → 标尺细分
    ///   切逐帧 1px×4pt + 帧格线 alpha 0.06）→ `2026-12-04-framegrid.png`。
    /// 故意不 loadFilmstrip——空白轨道区最能看格线（生产中被片段内容覆盖，只在空白区可见）。
    /// 测试宿主沙盒禁写 docs/ → PNG 走 xcresult 附件（keepAlways）导出后拷贝。
    /// 帧级格线样式为**行为级实现，待帧级参照图校准**。
    @MainActor
    func testTimelineGridlinesSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorSnapshot-Gridlines-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("格线快照.mp4")
        try await ColorRampMovieFixture.makeMovie(at: url, seconds: 12)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        XCTAssertEqual(model.timelineDuration, 12, accuracy: 0.2, "12s 夹具装载")

        let canvasSize = CGSize(width: 1000, height: 160)

        // ── 秒级穿透（major=1s 档，jy.png 同缩放量级）──
        let secondsPxPerSec = canvasSize.width / 12 // zoom 1
        XCTAssertEqual(ZoomTimelineGeometry.rulerInterval(pxPerSec: secondsPxPerSec), 1,
                       "83.3pt/s → major=1s 档")
        XCTAssertFalse(ZoomTimelineGeometry.isFrameGridActive(
            pxPerSec: secondsPxPerSec, fps: model.effectiveFPS),
            "pxPerFrame = 2.8 < 6 → 帧级关（秒级 0.2s 格线）")
        let secondsPng = try renderTimelineCanvas(model: model, zoom: 1, size: canvasSize)
        try attachGridlineSnapshot(secondsPng, name: "2026-12-04-gridlines.png")

        // 音频子行空白带逐列亮度分析（位图已平铺暗底——白系格线墨在 RGB 强信号）。
        // 格线列偏离背景基线（中位数）。变异验证：去掉轨道区格线绘制 → 检出列数塌到
        // ~0 → 红（实测变异检出 0/0、恢复后 158/238）。
        let secondsLane = try audioLaneColumnLuminances(png: secondsPng, canvasSize: canvasSize)
        let secondsDetect = detectGridlineColumns(secondsLane, threshold: 4)
        print("GRIDLINE_SNAPSHOT seconds: columns=\(secondsLane.count) detected=\(secondsDetect.count) "
            + "maxDelta=\(String(format: "%.2f", secondsDetect.maxDelta))")
        XCTAssertGreaterThanOrEqual(secondsDetect.count, 40,
            "秒级格线 60 条（每 0.2s @16.7pt）应在音频子行带检出 ≥40 列")

        // ── 帧级放大（pxPerFrame ≥ 6）──
        model.timelineZoom = 3
        let framePxPerSec = canvasSize.width * 3 / 12 // zoom 3 → 250pt/s
        XCTAssertEqual(ZoomTimelineGeometry.rulerInterval(pxPerSec: framePxPerSec), 0.5,
                       "250pt/s → major=0.5s 档（选档规则不动）")
        XCTAssertTrue(ZoomTimelineGeometry.isFrameGridActive(
            pxPerSec: framePxPerSec, fps: model.effectiveFPS),
            "pxPerFrame = 8.33 ≥ 6 → 帧级开")
        let framePng = try renderTimelineCanvas(model: model, zoom: 3, size: canvasSize)
        try attachGridlineSnapshot(framePng, name: "2026-12-04-framegrid.png")
        let frameLane = try audioLaneColumnLuminances(png: framePng, canvasSize: canvasSize)
        let frameDetect = detectGridlineColumns(frameLane, threshold: 4)
        print("GRIDLINE_SNAPSHOT frame: columns=\(frameLane.count) detected=\(frameDetect.count) "
            + "maxDelta=\(String(format: "%.2f", frameDetect.maxDelta))")
        XCTAssertGreaterThanOrEqual(frameDetect.count, 80,
            "帧级格线 ~125 条（每帧 @8.3pt）应检出 ≥80 列")
    }

    /// 用户新裁定 fill 快照（2026-12-05「缩略图要铺满整个格子」，取代此前 letterbox
    /// 留空裁定）：filmstrip 帧等比放大**铺满整个槽位矩形**（视频带 [16, h−20] 全高）、
    /// 溢出部分裁掉、双轴居中。画布 1000×156（生产比例：标尺 20 / 视频带 120 /
    /// 音频子行 16）、12s 色带夹具抽帧 await 到位后离屏渲染 →
    /// `2026-12-04-filmstrip-fill.png`。像素断言：探针列（第 10 槽位中心）内容段 =
    /// 带全行 [40, 280]（满铺无留空）且裁切对称居中于带中点。变异验证：槽位绘制
    /// 切回 fit（letterbox）→ 内容段缩到 ≈47px、带顶/带底现留空 → 断言红。
    @MainActor
    func testFilmstripFillSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorSnapshot-FilmstripFill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("缩略图铺满快照.mp4")
        try await ColorRampMovieFixture.makeMovie(at: url, seconds: 12)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        // 抽帧后台任务——渲染前 await 到位（其他快照同款纪律）。
        model.loadFilmstrip()
        let pending = Date()
        while model.filmstrips[model.clips.first?.sourceID] == nil, Date().timeIntervalSince(pending) < 5 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(model.filmstrips[model.clips.first?.sourceID], "缩略图应在 5s 内到位")

        let canvasSize = CGSize(width: 1000, height: 156) // 标尺 20 + 带 120 + 音频 16
        let png = try renderTimelineCanvas(model: model, zoom: 1, size: canvasSize)
        try attachGridlineSnapshot(png, name: "2026-12-04-filmstrip-fill.png")

        // 带行范围（2x）：view-pt [136, 16] → 位图行 [40, 280]，带中点行 160。
        // fill 帧恒铺满带高：16:9 帧在窄槽内水平溢出由 clip 裁掉，探针列仍在帧内 →
        // 内容段 = 带全行 [40, 280]（对比 letterbox 语义 ≈ [137, 183]）。
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png), "PNG 解码")
        XCTAssertEqual(rep.pixelsHigh, 312, "2x 位图高度")
        let probeX = Int((10.5 * 0.5 * (1000.0 / 12.0)) * 2) // 第 10 槽位中心 ≈ 875px
        var run: (lo: Int, hi: Int)?
        var current: (lo: Int, hi: Int)?
        for y in 0..<rep.pixelsHigh {
            guard let base = rep.bitmapData else { break }
            let pixel = base + y * rep.bytesPerRow + probeX * (rep.bitsPerPixel / 8)
            let lum = (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / 3
            if lum > 70 {
                if let c = current { current = (c.lo, y) } else { current = (y, y) }
            } else if let c = current {
                if c.lo <= 160, 160 <= c.hi { run = c } // 只取含带中点（行 160）的连续段
                current = nil
            }
        }
        if let c = current, c.lo <= 160, 160 <= c.hi { run = c }
        let detected = try XCTUnwrap(run, "探针列应存在含带中点的连续内容段（fill 帧）")
        let center = (detected.lo + detected.hi) / 2
        print("FILMSTRIP_FILL probe x=\(probeX): content rows \(detected.lo)…\(detected.hi) "
            + "(band rows 40…280, expected full 40…280)")
        XCTAssertLessThanOrEqual(detected.lo, 42, "内容达带顶（无 letterbox 顶留空）")
        XCTAssertGreaterThanOrEqual(detected.hi, 278, "内容达带底（无 letterbox 底留空）")
        XCTAssertGreaterThan(detected.hi - detected.lo, 200,
            "内容段 ≈ 带全高 240px（fill ≠ letterbox 帧高 47px）")
        XCTAssertEqual(center, 160, accuracy: 6, "裁切居中（内容段中点 = 带中点 160）")
    }

    // MARK: 时间线画布离屏渲染（Task 19b 快照夹具）

    /// 时间线画布单独成窗离屏渲染（暗色 appearance；画布铺满内容区，尺寸即请求值）。
    @MainActor
    private func renderTimelineCanvas(model: ZoomEditorModel, zoom: Double,
                                      size: CGSize) throws -> Data {
        model.timelineZoom = zoom
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let canvas = ZoomTimelineCanvas()
        canvas.model = model
        window.contentView = canvas
        defer { window.contentView = nil }
        spin(0.2) // appearance 传播 / 布局落位
        let bounds = canvas.bounds
        print("GRIDLINE_SNAPSHOT canvas bounds=\(bounds) scale=\(window.backingScaleFactor)")
        guard abs(bounds.width - size.width) < 1, abs(bounds.height - size.height) < 1 else {
            throw EditorSnapshot.SnapshotError.contentViewNotSized(bounds)
        }
        guard let rep = canvas.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw EditorSnapshot.SnapshotError.noBitmapRep
        }
        canvas.cacheDisplay(in: bounds, to: rep)
        // 平铺到不透明暗底（生产中画布叠在 controlBackgroundColor 卡面上，画布自身背景
        // 是半透明白系墨——透明位图直接看会全幅发白；jy.png 对照须与 App 观感同底色）。
        // 走裸 CGContext（实测 `NSGraphicsContext(bitmapImageRep:)` 在本环境恒 nil）。
        let pixelsWide = rep.pixelsWide, pixelsHigh = rep.pixelsHigh
        let bytesPerRow = pixelsWide * 4
        let byteCount = bytesPerRow * pixelsHigh
        let memory = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        memory.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        defer { memory.deallocate() }
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB), "sRGB 色彩空间")
        let context = try XCTUnwrap(CGContext(
            data: memory, width: pixelsWide, height: pixelsHigh,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), "平铺位图上下文")
        let appearance = try XCTUnwrap(NSAppearance(named: .darkAqua), "暗色 appearance")
        var backdrop = NSColor.controlBackgroundColor.cgColor
        appearance.performAsCurrentDrawingAppearance {
            backdrop = NSColor.controlBackgroundColor.cgColor
        }
        context.setFillColor(backdrop)
        context.fill(CGRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh))
        if let cg = rep.cgImage {
            context.interpolationQuality = .none
            context.draw(cg, in: CGRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh))
        }
        var plane: UnsafeMutablePointer<UInt8>? = memory.assumingMemoryBound(to: UInt8.self)
        guard let flat = NSBitmapImageRep(
            bitmapDataPlanes: &plane, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: bytesPerRow, bitsPerPixel: 32),
            let data = flat.representation(using: .png, properties: [:]), !data.isEmpty else {
            throw EditorSnapshot.SnapshotError.emptyPNG
        }
        return data
    }

    /// PNG 落盘（尽力）+ xcresult 附件（keepAlways——沙盒下可靠取图通道）。
    @MainActor
    private func attachGridlineSnapshot(_ png: Data, name: String) throws {
        let outputDirectory = EditorSnapshotTests.outputDirectory
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        try? png.write(to: outputDirectory.appendingPathComponent(name))
        print("GRIDLINE_SNAPSHOT_PNG=\((outputDirectory.appendingPathComponent(name)).path) bytes=\(png.count)")
        let attachment = XCTAttachment(uniformTypeIdentifier: "public.png", name: name, payload: png)
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// 音频子行（画布底部 16pt）逐设备列平均亮度（0-255）：位图已平铺到不透明暗底，
    /// 白系格线墨在 RGB 通道强信号（alpha 0.10 → Δ≈+22、0.06 → Δ≈+13）。避开左右
    /// 3pt（播放头/teal 竖边）与子行上缘 1pt（分界细线）、视图底缘 0.5pt。
    private func audioLaneColumnLuminances(png: Data, canvasSize: CGSize) throws -> [Double] {
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png), "PNG 解码")
        guard let base = rep.bitmapData, rep.bitsPerSample == 8, !rep.isPlanar else { return [] }
        let bytesPerPixel = rep.bitsPerPixel / 8
        let bytesPerRow = rep.bytesPerRow
        let deviceScale = CGFloat(rep.pixelsHigh) / canvasSize.height
        let marginX = Int(3 * deviceScale)
        let y0 = rep.pixelsHigh - Int(16 * deviceScale) + Int(1 * deviceScale)
        let y1 = rep.pixelsHigh - Int(0.5 * deviceScale)
        guard y0 < y1 else { return [] }
        var result: [Double] = []
        result.reserveCapacity(rep.pixelsWide)
        for x in marginX..<(rep.pixelsWide - marginX) {
            var sum = 0.0
            for y in y0..<y1 {
                let pixel = base + y * bytesPerRow + x * bytesPerPixel
                sum += (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / 3
            }
            result.append(sum / Double(y1 - y0))
        }
        return result
    }

    /// 格线检出：列亮度偏离全列中位数（= 空白背景基线）超过阈值（0-255）的设备列数。
    private func detectGridlineColumns(_ luminances: [Double],
                                       threshold: Double) -> (count: Int, maxDelta: Double) {
        guard !luminances.isEmpty else { return (0, 0) }
        let sorted = luminances.sorted()
        let baseline = sorted[sorted.count / 2]
        var count = 0
        var maxDelta = 0.0
        for value in luminances {
            let delta = abs(value - baseline)
            if delta > threshold { count += 1 }
            maxDelta = max(maxDelta, delta)
        }
        return (count, maxDelta)
    }

    /// 小步推进主运行循环（探针是同步函数，不能 await）。
    private func spin(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    /// 深度优先找第一个指定类型的子视图。
    private func firstSubview<T: NSView>(of type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for sub in root.subviews {
            if let match = firstSubview(of: type, in: sub) { return match }
        }
        return nil
    }

    /// Phase B-2 素材库快照：主源固定首卡 + 导入两张池来源（一张已插入 → 插入/删除
    /// 置灰，一张未插入 → 两按钮可用），快照导出到 `docs/.../2026-12-06-media-pool.png`。
    @MainActor
    func testMediaPoolSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPoolSnapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源录屏.mp4")
        let poolAURL = directory.appendingPathComponent("片头素材.mp4")
        let poolBURL = directory.appendingPathComponent("片尾素材.mp4")
        try await ColorRampMovieFixture.makeMovie(
            at: mainURL, seconds: 4, startLevel: 120, endLevel: 220)
        try await ColorRampMovieFixture.makeMovie(
            at: poolAURL, seconds: 2, startLevel: 170, endLevel: 230)
        try await ColorRampMovieFixture.makeMovie(
            at: poolBURL, seconds: 3, startLevel: 70, endLevel: 220)

        let item = RecordingFileMetadata(
            id: mainURL, url: mainURL, name: mainURL.lastPathComponent,
            sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        // 主源卡片缩略图取 filmstrip 首帧：渲染前等到位（同 editor-smoke 口径）。
        model.loadFilmstrip()
        let filmstripDeadline = Date().addingTimeInterval(5)
        while model.filmstrips[model.clips.first?.sourceID] == nil, Date() < filmstripDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(model.filmstrips[model.clips.first?.sourceID], "主源 filmstrip 应就绪（主源卡片缩略图）")

        // 预览解析直连夹具 URL（不依赖沙盒书签解析，快照只关心素材页）。
        model.previewRebuildDebounceForTesting = 0.01
        let poolAResult = await model.importVideoSource(from: poolAURL)
        let poolBResult = await model.importVideoSource(from: poolBURL)
        let poolAID = try XCTUnwrap(poolAResult)
        let poolBID = try XCTUnwrap(poolBResult)
        XCTAssertNotNil(model.mediaSourceInfos[poolAID]?.thumbnail, "池 A 缩略图已生成")
        XCTAssertNotNil(model.mediaSourceInfos[poolBID]?.thumbnail, "池 B 缩略图已生成")
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: [poolAID: poolAURL, poolBID: poolBURL]), {})
        }
        // 插入池 A → 其卡片「插入末尾/删除」置灰；池 B 保持可用（快照对比按钮态）。
        model.insertSourceToTimeline(id: poolAID)
        XCTAssertTrue(model.isSourceInserted(id: poolAID))
        XCTAssertFalse(model.isSourceInserted(id: poolBID))
        await model.awaitPreviewBuildForTesting()

        let png = try EditorSnapshot.render(model: model, viewModel: vm)
        // 尽力直写仓库 docs（测试宿主沙盒通常拒绝；可靠取图走 xcresult 附件，见下）。
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let docsURL = repoRoot
            .appendingPathComponent("docs/superpowers/reviews/2026-12-06-media-pool.png")
        try? FileManager.default.createDirectory(
            at: docsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? png.write(to: docsURL)
        print("MEDIA_POOL_SNAPSHOT_PNG=\(docsURL.path) bytes=\(png.count)")

        let attachment = XCTAttachment(
            uniformTypeIdentifier: "public.png", name: "media-pool.png", payload: png)
        attachment.lifetime = .keepAlways
        add(attachment)

        // 不是一片空白：整图与左侧素材栏各自要有内容（卡片/文字/缩略图）。
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png), "PNG 解码")
        XCTAssertGreaterThan(PixelStats.summarize(rep).distinctColors, 40,
                             "整窗快照应有内容")
        let leftWidth = max(Int(Double(rep.pixelsWide) * 0.2), 1)
        let leftRegion = CGRect(x: 0, y: 0, width: leftWidth, height: rep.pixelsHigh)
        XCTAssertGreaterThan(PixelStats.summarize(rep, region: leftRegion).distinctColors, 15,
                             "左侧素材栏应有卡片内容")
        model.prepareForClose()
    }

    /// 从 `view` 沿 superview 链向上走到 `root`（含）。`root` 不在链上时走到尽头。
    /// 探针与新测试共用（变换可能落在 AVPlayerView 之上任意一层）。
    private func ancestorChain(from view: NSView, upTo root: NSView?) -> [NSView] {
        var result: [NSView] = []
        var current: NSView? = view
        while let v = current {
            result.append(v)
            if let root, v === root { break }
            current = v.superview
        }
        return result
    }

    /// 承载 `PlayerPreview` 的 SwiftUI representable 宿主视图：`.scaleEffect` /
    /// `.rotationEffect` 的 layer.affineTransform 落在这层（探针实证）。Task 15 把预览改为
    /// 容器后，AVPlayerView 的直接父视图是容器本身——变换仍在 SwiftUI 的
    /// `AppKitPlatformViewHost` 上（容器之上），故沿祖先链按层名定位。
    private func playerHostView(in root: NSView) -> NSView? {
        guard let playerView = firstSubview(of: AVPlayerView.self, in: root) else { return nil }
        for ancestor in ancestorChain(from: playerView, upTo: root).dropFirst() {
            if String(describing: type(of: ancestor)).contains("AppKitPlatformViewHost") {
                return ancestor
            }
        }
        return playerView.superview?.superview // 兜底：容器之上的一层
    }
}
