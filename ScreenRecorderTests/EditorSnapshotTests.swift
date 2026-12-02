import XCTest
import AppKit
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
    static func render(model: ZoomEditorModel, viewModel: RecordingListViewModel,
                       size: CGSize = CGSize(width: 1440, height: 900)) throws -> Data {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: ZoomEditorView(model: model, viewModel: viewModel))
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
        while model.filmstrip == nil, Date().timeIntervalSince(loadStarted) < 5 {
            try await Task.sleep(for: .milliseconds(50))
        }
        let filmstripWait = Date().timeIntervalSince(loadStarted)
        XCTAssertNotNil(model.filmstrip, "缩略图应在 5s 内到位（夹具有视频轨）")
        XCTAssertEqual(model.waveform.count, 0, "夹具无音轨 → 波形为空")

        let started = Date()
        let png = try EditorSnapshot.render(model: model, viewModel: vm)
        let elapsed = Date().timeIntervalSince(started)

        let outputDirectory = Self.outputDirectory
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = outputDirectory.appendingPathComponent("editor-smoke.png")
        try png.write(to: outputURL)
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
}
