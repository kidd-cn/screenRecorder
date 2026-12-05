import Combine
import XCTest

@testable import Hummingbird

@MainActor
final class RecordingListViewModelTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingListViewModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
    }

    private func writeFakeRecordings() throws {
        try Data().write(to: directory.appendingPathComponent("录屏_2026-10-25_09-00-00.mp4"))
        try Data().write(to: directory.appendingPathComponent("录屏_2026-10-25_10-00-00.mp4"))
    }

    private func makeViewModel() -> RecordingListViewModel {
        RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 }
        )
    }

    func testRefreshPopulatesItemsWithInjectedDurations() async throws {
        try writeFakeRecordings()
        let vm = makeViewModel()
        XCTAssertEqual(vm.items, [])

        await vm.refresh()

        XCTAssertEqual(vm.items.count, 2)
        XCTAssertEqual(vm.items.map(\.duration), [42.0, 42.0])
    }

    func testDeleteRemovesItemFromContents() async throws {
        try writeFakeRecordings()
        let vm = makeViewModel()
        await vm.refresh()
        XCTAssertEqual(vm.items.count, 2)

        vm.delete(vm.items[0])

        XCTAssertEqual(vm.items.count, 1)
    }

    func testDeleteReflectsInStoreContents() async throws {
        try writeFakeRecordings()
        let store = RecordingFileStore(baseDirectory: directory)
        let vm = RecordingListViewModel(store: store, durationProvider: { _ in 42.0 })
        await vm.refresh()

        vm.delete(vm.items[0])

        XCTAssertEqual(store.contents().count, 1)
    }

    // MARK: - T17 审查发现修复（T18 落实）：store 取数缝在 refresh/delete 时刻读当前 store

    /// 固定 store 拷贝会在「偏好设置换输出目录」后静默读旧目录——模型必须经
    /// `storeProvider` 缝在每次 refresh/delete 时取装配层当前 store。
    func testStoreProviderIsReadAtRefreshTimeTracksDirectoryChange() async throws {
        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingListViewModelTests-A-\(UUID().uuidString)", isDirectory: true)
        let dirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingListViewModelTests-B-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        try Data().write(to: dirA.appendingPathComponent("录屏_2026-10-25_09-00-00.mp4"))
        try Data().write(to: dirB.appendingPathComponent("录屏_2026-10-26_10-00-00.mp4"))
        try Data().write(to: dirB.appendingPathComponent("录屏_2026-10-26_11-00-00.mp4"))

        let box = StoreBox(store: RecordingFileStore(baseDirectory: dirA))
        let vm = RecordingListViewModel(
            storeProvider: { [box] in box.store },
            durationProvider: { _ in 1.0 })
        await vm.refresh()
        XCTAssertEqual(vm.items.count, 1, "初始 provider 指向 A：只见 A 目录文件")

        box.store = RecordingFileStore(baseDirectory: dirB) // 装配层换装输出目录
        await vm.refresh()
        XCTAssertEqual(vm.items.count, 2, "换目录后 refresh 必须读新目录（固定拷贝会静默读旧）")

        vm.delete(vm.items[0])
        XCTAssertEqual(RecordingFileStore(baseDirectory: dirB).contents().count, 1, "delete 同样作用于当前 store")
        XCTAssertEqual(RecordingFileStore(baseDirectory: dirA).contents().count, 1, "旧目录不得被误删")
    }

    /// 审查修复轮 1 #4：rename 抛错（重名/权限等）时错误照抛（视图层据此告警），但列表
    /// 仍以 refresh 复核磁盘——失败路径不吞掉磁盘现状。
    func testRenameFailureStillRefreshesItemsFromDisk() async throws {
        try writeFakeRecordings()
        let store = RecordingFileStore(baseDirectory: directory)
        let vm = RecordingListViewModel(store: store, durationProvider: { _ in 1.0 })
        await vm.refresh()
        XCTAssertEqual(vm.items.count, 2)
        // 刷新后磁盘上多出的新文件：列表此刻尚不可见
        try Data().write(to: directory.appendingPathComponent("录屏_2026-10-25_11-00-00.mp4"))

        // 重名冲突：items[1]（09-00-00）改名为已存在的 10-00-00 → fileWriteFileExists
        do {
            try await vm.rename(vm.items[1], to: "录屏_2026-10-25_10-00-00.mp4")
            XCTFail("重名重命名应抛错")
        } catch {
            XCTAssertTrue(error is CocoaError, "重名冲突应为 CocoaError：\(error)")
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }

        XCTAssertEqual(vm.items.count, 3, "失败后 refresh 复核磁盘：新文件应出现在列表")
        XCTAssertEqual(vm.items.first?.name, "录屏_2026-10-25_11-00-00.mp4")
    }

    /// 可换装的 store 容器（模拟装配层 updateOutputDirectory 换装点）。
    private final class StoreBox: @unchecked Sendable {
        var store: RecordingFileStore
        init(store: RecordingFileStore) { self.store = store }
    }

    // MARK: - P8 导出编排（T16）：ExportServing/ExportNotifying 缝无头直达

    /// 可注入导出缝与通知缝的模型构造（既有 makeViewModel 保持缺省缝零改动）。
    private func makeViewModel(
        exportService: ExportServing,
        notifier: ExportNotifying?
    ) -> RecordingListViewModel {
        RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 },
            exportService: exportService,
            notifier: notifier)
    }

    private func makeItem(named name: String) -> RecordingFileMetadata {
        RecordingFileMetadata(
            id: directory.appendingPathComponent(name),
            url: directory.appendingPathComponent(name),
            name: name,
            sizeBytes: 0,
            createdAt: nil,
            duration: nil)
    }

    /// T15 契约「进度回调主线程外调用」→ 模型转发必须 @MainActor hop。判别面：`@Published`
    /// 的 Combine sink 在写入线程同步触发——全部非 nil 投递必须带 `Thread.isMainThread`。
    func testExportProgressHopsToMain() async throws {
        let vm = makeViewModel(exportService: OffMainProgressExporter(), notifier: nil)

        var deliveries: [(value: Double, onMain: Bool)] = []
        let offMainValueDelivered = expectation(description: "假缝主线程外推送的 0.42 送达主线程")
        let cancellable = vm.$exportProgress.sink { value in
            guard let value else { return } // 完成复位(nil)不计
            deliveries.append((value, Thread.isMainThread))
            if value == 0.42 { offMainValueDelivered.fulfill() }
        }
        defer { cancellable.cancel() }

        await vm.exportGIF(makeItem(named: "录屏_2026-10-25_09-00-00.mp4"), options: GIFExportOptions())
        await fulfillment(of: [offMainValueDelivered], timeout: 5)

        XCTAssertEqual(deliveries.map(\.value), [0.0, 0.42], "进度序列：模型置 0 + 假缝主线程外推送的 0.42")
        XCTAssertTrue(
            deliveries.allSatisfy(\.onMain),
            "全部进度投递必须发生在主线程（T15 主线程外回调 → VM hop 契约）：\(deliveries)")
        XCTAssertNil(vm.exportProgress, "导出完成后进度复位空闲")
    }

    /// 假缝抛错（T15 ExportError 文案族）→ 失败必须以通知呈现（errorDescription 原样
    /// 透传），不发完成通知，进度复位空闲。
    func testExportFailureSurfacesNotification() async throws {
        let spy = SpyExportNotifier()
        let vm = makeViewModel(
            exportService: ThrowingExporter(error: ExportError.gifEncodingFailed),
            notifier: spy)
        let item = makeItem(named: "录屏_2026-10-25_09-00-00.mp4")

        await vm.exportGIF(item, options: GIFExportOptions())

        XCTAssertEqual(
            spy.failureMessages,
            ["导出失败：GIF 编码失败，请重试"],
            "失败必须以通知呈现（ExportError errorDescription 原样透传）")
        XCTAssertTrue(spy.completedURLs.isEmpty, "失败路径不得发完成通知")
        XCTAssertNil(vm.exportProgress, "失败后进度复位空闲")
    }

    /// 建议输出名（小窗预填）：`<原名>_gif.gif` 形（brief 钉定）；冲突沿用扩展名前
    /// " (n)" 自 2 递增惯例（复用 ExportCore 命名助手——单一事实源）；压缩为
    /// `<原名>_压缩.mp4`。
    func testExportSuggestedDestinationName() async throws {
        let vm = makeViewModel()
        let item = makeItem(named: "录屏_2026-10-25_09-00-00.mp4")

        XCTAssertEqual(vm.suggestedGIFDestinationName(for: item), "录屏_2026-10-25_09-00-00_gif.gif")

        try Data().write(to: directory.appendingPathComponent("录屏_2026-10-25_09-00-00_gif.gif"))
        XCTAssertEqual(
            vm.suggestedGIFDestinationName(for: item),
            "录屏_2026-10-25_09-00-00_gif (2).gif",
            "冲突沿用 \" (n)\" 惯例")

        XCTAssertEqual(
            vm.suggestedCompressedDestinationName(for: item),
            "录屏_2026-10-25_09-00-00_压缩.mp4")
    }

    // MARK: - Q4 移出列表（记账不删文件）

    /// 内存版 RemovedListStore 夹具：集合存内存盒，write 收到的集合逐次留痕（同
    /// RecordingFileStoreTests 的 Q4 夹具纪律——记账断言面）。
    private final class RemovedListBox {
        var current: Set<String> = []
        private(set) var writes: [Set<String>] = []

        func write(_ set: Set<String>) {
            current = set
            writes.append(set)
        }
    }

    /// Q4：removeFromList → 记账持久化（store.write 收到该 path）→ refresh 后列表
    /// 不含该条目；磁盘文件原地保留（记账不删文件）。移出与过滤读同一账本实例
    ///（生产装配同款——同一 RemovedListStore 传入 fileStore 与 VM）。
    func testRemoveFromListPersistsAndRefreshes() async throws {
        try writeFakeRecordings()
        let box = RemovedListBox()
        let removedList = RemovedListStore(read: { box.current }, write: { box.write($0) })
        let store = RecordingFileStore(baseDirectory: directory, removedList: removedList)
        let vm = RecordingListViewModel(
            store: store, durationProvider: { _ in 42.0 }, removedList: removedList)
        await vm.refresh()
        XCTAssertEqual(vm.items.count, 2)

        let target = vm.items[0]
        await vm.removeFromList(target)

        XCTAssertEqual(box.writes, [[target.url.path]], "记账持久化：store.write 收到移出路径")
        XCTAssertFalse(vm.items.contains(where: { $0.id == target.id }), "刷新后列表不含已移出条目")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.url.path),
                      "文件保留原地（记账不删文件）")
    }

    // MARK: - Q6 编辑导出后动作（reveal / 删除原始文件，三重校验防误删；仅缩放渲染编排挂钩）

    /// Q6 夹具：恒返回固定输出 URL 的假渲染缝，返回前落一个**非空**真实文件——VM 的
    /// 输出现状取数（存在性/字节数，喂给纯函数 `PostExportActions.plan`）走生产同款
    /// FileManager，测试以真实文件驱动（同 writeFakeRecordings 纪律，不另设统计缝）。
    private final class NonEmptyFileZoomRenderer: ZoomRendering {
        let outputURL: URL
        init(outputURL: URL) { self.outputURL = outputURL }

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            options: ExportVideoOptions, progress: @escaping (Double) -> Void
        ) async throws -> URL {
            try Data("zoomed".utf8).write(to: outputURL)
            return outputURL
        }
    }

    /// prefs 双开 + 删除缝删成（返回 true）→ 执行顺序钉定（reveal 先于 delete，
    /// Finder 焦点不被删除动作抢走）+ reveal 恒指向新成片 + delete 作用于原始成片
    /// 且搭载草稿（`<成片>.zoomdraft.json`）+ 完成通知带 originalDeleted=true。
    func testRenderZoomNotifiesOriginalDeletedTrue() async throws {
        let originalName = "录屏_2026-11-08_09-00-00.mp4"
        let originalURL = directory.appendingPathComponent(originalName)
        try Data("raw".utf8).write(to: originalURL)
        let outputURL = directory.appendingPathComponent("录屏_2026-11-08_09-00-00_缩放.mp4")

        var eventLog: [String] = []
        var revealCalls: [URL] = []
        var deleteCalls: [(original: URL, draft: URL?)] = []
        let spy = SpyExportNotifier()
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 },
            notifier: spy,
            zoomRenderer: NonEmptyFileZoomRenderer(outputURL: outputURL),
            postExportPrefs: { (true, true) },
            revealInFinder: { revealCalls.append($0); eventLog.append("reveal") },
            deleteOriginalAndDraft: { original, draft in
                deleteCalls.append((original, draft))
                eventLog.append("delete")
                return true
            })
        let item = makeItem(named: originalName)

        await vm.renderZoom(
            item, segments: [], options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264))

        XCTAssertEqual(eventLog, ["reveal", "delete"], "顺序钉定：reveal 在前执行")
        XCTAssertEqual(revealCalls, [outputURL], "reveal 恒指向新成片")
        XCTAssertEqual(deleteCalls.map(\.original), [originalURL], "delete 作用于原始成片")
        XCTAssertEqual(
            deleteCalls.first?.draft, RecordingListViewModel.draftURL(for: originalURL),
            "草稿随 delete 搭载")
        XCTAssertEqual(spy.completedURLs, [outputURL], "完成通知指向新成片")
        XCTAssertEqual(
            spy.completedOriginalDeleted, [true], "删除缝删成 → 通知载荷 originalDeleted=true")
    }

    /// 导出成功即清编辑草稿（2026-11-21 用户裁定「原文件要么删除，要么保留原样」）：
    /// **保留分支**（删除开关关）也必须清掉 `.zoomdraft.json`——原文件不得残留编辑信息；
    /// 删除分支随原文件清过，此处幂等。失败路径不清（catch 分支不触达）。
    func testRenderZoomClearsDraftOnSuccessEvenWhenOriginalKept() async throws {
        let originalName = "录屏_2026-11-21_19-30-00.mp4"
        let originalURL = directory.appendingPathComponent(originalName)
        try Data("raw".utf8).write(to: originalURL)
        let outputURL = directory.appendingPathComponent("录屏_2026-11-21_19-30-00_缩放.mp4")
        let draftURL = RecordingListViewModel.draftURL(for: originalURL)
        // 预置草稿（用户编辑过的形态）
        try JSONEncoder().encode(
            EditDocument(clips: [EditClip(sourceStart: 1, sourceEnd: 2)], zoomSegments: [])).write(to: draftURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: draftURL.path), "前置：草稿在盘")

        let spy = SpyExportNotifier()
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 },
            notifier: spy,
            zoomRenderer: NonEmptyFileZoomRenderer(outputURL: outputURL),
            postExportPrefs: { (false, false) }) // 保留分支：不 reveal 不删除

        let item = makeItem(named: originalName)
        await vm.renderZoom(
            item, segments: [], clips: [], options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264))

        XCTAssertFalse(FileManager.default.fileExists(atPath: draftURL.path),
                       "导出成功后草稿已清（保留分支也清）")
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path),
                      "原文件保留原样")
        XCTAssertEqual(spy.completedOriginalDeleted, [false], "未删原文件")
    }

    /// 删除缝删败（返回 false——生产闭包校验不过/删除抛错的真实形态）→ 通知载荷
    /// originalDeleted=false（不谎报已删），reveal 照常先行，完成通知照发。
    func testRenderZoomNotifiesOriginalDeletedFalseWhenDeleteFails() async throws {
        let originalName = "录屏_2026-11-08_10-00-00.mp4"
        let originalURL = directory.appendingPathComponent(originalName)
        try Data("raw".utf8).write(to: originalURL)
        let outputURL = directory.appendingPathComponent("录屏_2026-11-08_10-00-00_缩放.mp4")

        var deleteCallCount = 0
        let spy = SpyExportNotifier()
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 },
            notifier: spy,
            zoomRenderer: NonEmptyFileZoomRenderer(outputURL: outputURL),
            postExportPrefs: { (true, true) },
            revealInFinder: { _ in },
            deleteOriginalAndDraft: { _, _ in
                deleteCallCount += 1
                return false
            })
        let item = makeItem(named: originalName)

        await vm.renderZoom(
            item, segments: [], options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264))

        XCTAssertEqual(deleteCallCount, 1, "删除动作被计划并执行（校验在缝内失败）")
        XCTAssertEqual(spy.completedURLs, [outputURL], "删除失败不吞完成通知")
        XCTAssertEqual(
            spy.completedOriginalDeleted, [false], "删除缝删败 → 通知载荷 originalDeleted=false")
    }

    // MARK: - 原声音量透传（Task 18b：音频混音与消除原声）

    /// 捕获原声音量的假渲染缝：实现基础重载（协议必需，无缺省）+ sourceVolume 变体
    ///（记录经缝传入的 sourceVolume / destinationURL），落一个非空真实文件返回
    ///（同 NonEmptyFileZoomRenderer / DestinationHonoringZoomRenderer 纪律）。
    private final class SourceVolumeCapturingZoomRenderer: ZoomRendering {
        let outputURL: URL
        private let lock = NSLock()
        private var capturedStorage: (sourceVolume: Double, destinationURL: URL?)?
        var captured: (sourceVolume: Double, destinationURL: URL?)? {
            lock.lock()
            defer { lock.unlock() }
            return capturedStorage
        }

        init(outputURL: URL) { self.outputURL = outputURL }

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            options: ExportVideoOptions, progress: @escaping (Double) -> Void
        ) async throws -> URL {
            try Data("zoomed".utf8).write(to: outputURL)
            return outputURL
        }

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            blendMode: EditBlendMode, destinationURL: URL?, sourceVolume: Double,
            options: ExportVideoOptions, progress: @escaping (Double) -> Void
        ) async throws -> URL {
            lock.lock()
            capturedStorage = (sourceVolume, destinationURL)
            lock.unlock()
            try Data("zoomed".utf8).write(to: outputURL)
            return outputURL
        }
    }

    /// `renderZoom` 把原声音量透传到渲染缝（参数断言，参照 destinationURL 透传的既有测法）；
    /// 缺省 1（既有调用零改动）。变异验证：透传改走 destinationURL 变体（丢 sourceVolume）→ 红。
    func testRenderZoomForwardsSourceVolumeToSeam() async throws {
        let outputURL = directory.appendingPathComponent("透传夹具_缩放.mp4")
        let seam = SourceVolumeCapturingZoomRenderer(outputURL: outputURL)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 },
            zoomRenderer: seam)
        let item = makeItem(named: "录屏_2026-12-04_10-00-00.mp4")
        let options = ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264)

        await vm.renderZoom(item, segments: [], sourceVolume: 0.3, options: options)
        XCTAssertEqual(seam.captured?.sourceVolume ?? -1, 0.3, accuracy: 1e-9,
                       "原声音量经缝透传到渲染器")
        XCTAssertNil(seam.captured?.destinationURL, "整片导出不带目标地址覆盖")

        await vm.renderZoom(item, segments: [], options: options)
        XCTAssertEqual(seam.captured?.sourceVolume ?? -1, 1, accuracy: 1e-9,
                       "缺省 1（既有调用零改动）")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path),
                      "编排成功路径照常（假件落盘）")
    }

    // MARK: - 多源透传（Phase A-2：媒体池 + 来源 URL 经缝到渲染器）

    /// 捕获多源参数的假渲染缝：实现协议基础重载（无缺省）+ 多源变体；记录经缝传入的
    /// clips（用于验证 re-validate 携带媒体池）、mediaSources、poolSourceURLs，落一个
    /// 非空真实文件返回（既有 fake 同纪律）。
    private final class MultiSourceCapturingZoomRenderer: ZoomRendering {
        let outputURL: URL
        private let lock = NSLock()
        private var capturedStorage:
            (clips: [EditClip], mediaSources: [EditMediaSource], poolURLs: [String: URL])?
        var captured: (clips: [EditClip], mediaSources: [EditMediaSource],
                       poolURLs: [String: URL])? {
            lock.lock()
            defer { lock.unlock() }
            return capturedStorage
        }

        init(outputURL: URL) { self.outputURL = outputURL }

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            options: ExportVideoOptions, progress: @escaping (Double) -> Void
        ) async throws -> URL {
            try Data("zoomed".utf8).write(to: outputURL)
            return outputURL
        }

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            blendMode: EditBlendMode, destinationURL: URL?, sourceVolume: Double,
            mediaSources: [EditMediaSource], poolSourceURLs: [String: URL],
            options: ExportVideoOptions, progress: @escaping (Double) -> Void
        ) async throws -> URL {
            lock.lock()
            capturedStorage = (clips, mediaSources, poolSourceURLs)
            lock.unlock()
            try Data("zoomed".utf8).write(to: outputURL)
            return outputURL
        }
    }

    /// 整片导出：mediaSources / poolSourceURLs 经缝到达渲染器；且 `renderZoom` 内部的
    /// re-validate 携带媒体池——池来源片段不被当悬空丢弃（评审点名的隐患；变异：
    /// 去掉 re-validate 的 mediaSources → 捕获 clips 少一段 → 红）。
    func testRenderZoomForwardsMediaSourcesAndPoolURLsToSeam() async throws {
        let outputURL = directory.appendingPathComponent("多源透传_缩放.mp4")
        let seam = MultiSourceCapturingZoomRenderer(outputURL: outputURL)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 }, zoomRenderer: seam)
        let item = makeItem(named: "多源透传.mp4")
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "b.mp4")
        let poolURL = directory.appendingPathComponent("b.mp4")
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),
                     EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")]

        await vm.renderZoom(
            item, segments: [], clips: clips, mediaSources: [pool],
            poolSourceURLs: ["pool-b": poolURL],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264))

        let captured = try XCTUnwrap(seam.captured, "多源变体应被调用（生产缝存在性）")
        XCTAssertEqual(captured.mediaSources, [pool], "媒体池经缝透传")
        XCTAssertEqual(captured.poolURLs, ["pool-b": poolURL], "来源 URL 解析结果经缝透传")
        XCTAssertEqual(captured.clips.map(\.sourceID), [nil, "pool-b"] as [String?],
                       "re-validate 携带媒体池——池来源片段不被当悬空丢弃")
    }

    /// 片段导出：poolSourceURLs 与文档媒体池经缝到达渲染器（子文档带池来源时不被
    /// 重校验丢弃）。
    func testRenderClipForwardsPoolSourceURLsAndDocumentMediaSources() async throws {
        let outputURL = directory.appendingPathComponent("片段多源.mp4")
        let seam = MultiSourceCapturingZoomRenderer(outputURL: outputURL)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 }, zoomRenderer: seam)
        let item = makeItem(named: "片段多源.mp4")
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "b.mp4")
        let poolURL = directory.appendingPathComponent("b.mp4")
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool])

        await vm.renderClip(
            item, document: document, poolSourceURLs: ["pool-b": poolURL],
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264))

        let captured = try XCTUnwrap(seam.captured, "多源变体应被调用")
        XCTAssertEqual(captured.mediaSources, [pool], "文档媒体池经缝透传")
        XCTAssertEqual(captured.poolURLs, ["pool-b": poolURL], "池来源 URL 经缝透传")
        XCTAssertEqual(captured.clips.first?.sourceID, "pool-b",
                       "片段重校验携带媒体池——池来源片段保留")
    }

    // MARK: - 导出片段（02.png Task 10c 独立入口：不删原片、不清草稿、不走导出后动作）

    /// 遵从目标地址的假渲染缝：把 VM 经缝传入的 `destinationURL` 落成非空真实文件并原样返回
    ///（返回值即透传地址——`<原名>_片段.mp4` 经缝到达渲染器的证明）；nil 落兜底地址。
    /// 基础重载为协议必需（无缺省实现），行为同兜底。
    private struct DestinationHonoringZoomRenderer: ZoomRendering {
        let fallbackURL: URL

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            options: ExportVideoOptions, progress: @escaping (Double) -> Void
        ) async throws -> URL {
            try Data("clip".utf8).write(to: fallbackURL)
            return fallbackURL
        }

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            blendMode: EditBlendMode, destinationURL: URL?, options: ExportVideoOptions,
            progress: @escaping (Double) -> Void
        ) async throws -> URL {
            let url = destinationURL ?? fallbackURL
            try Data("clip".utf8).write(to: url)
            return url
        }
    }

    /// 可门控假渲染缝（互门钉测）：进入即置位 entered、挂在续体上等测试放行；放行后写真实
    /// `.mp4` 空文件返回。只实现基础重载——blendMode / destinationURL 变体经 extension 缺省
    /// 转发落回本件（整片导出与片段导出两条调用链都进同一扇门）。续体**多槽**存放、放行门
    /// 一次放行全部：门失效时被误放进来的第二个调用不会覆盖第一个的续体（单槽会让先入者
    /// 永久挂起，测试只能靠超时变红——多槽下按断言快速失败）。可变状态全在 NSLock 内
    ///（ZoomEditorLogicTests GatedZoomRenderer 同纪律）。
    private final class GatedClipZoomRenderer: ZoomRendering, @unchecked Sendable {
        let entered = XCTestExpectation(description: "渲染缝进入")
        private let outputURL: URL
        private let lock = NSLock()
        private var continuations: [CheckedContinuation<Void, Error>] = []
        private var callCountStorage = 0

        init(outputURL: URL) {
            self.outputURL = outputURL
        }

        var callCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return callCountStorage
        }

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            options: ExportVideoOptions, progress: @escaping (Double) -> Void
        ) async throws -> URL {
            record()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                storeContinuation(continuation)
                DispatchQueue.global().async { self.entered.fulfill() }
            }
            try? Data().write(to: outputURL)
            return outputURL
        }

        /// 放行门：恢复全部挂起的续体（在异步函数体外的同步方法内存取/恢复）。
        func resumeGate() {
            lock.lock()
            let pending = continuations
            continuations = []
            lock.unlock()
            pending.forEach { $0.resume() }
        }

        private func record() {
            lock.lock()
            defer { lock.unlock() }
            callCountStorage += 1
        }

        private func storeContinuation(_ continuation: CheckedContinuation<Void, Error>) {
            lock.lock()
            defer { lock.unlock() }
            continuations.append(continuation)
        }
    }

    /// Task 10c #3：偏好「导出后 reveal」「导出后删除原片」双开（整片导出会 reveal 并删原片），
    /// `renderClip` 成功后原片仍在、草稿文件仍在、删除缝与 reveal 缝零调用、完成通知
    /// `originalDeleted == false`。
    func testRenderClipKeepsOriginalAndDraftAndSkipsPostExportActions() async throws {
        let originalName = "录屏_2026-11-29_09-00-00.mp4"
        let originalURL = directory.appendingPathComponent(originalName)
        try Data("raw".utf8).write(to: originalURL)
        let outputURL = directory.appendingPathComponent("录屏_2026-11-29_09-00-00_片段.mp4")
        let draftURL = RecordingListViewModel.draftURL(for: originalURL)
        // 预置草稿（用户编辑过的形态）
        try JSONEncoder().encode(
            EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 1)], zoomSegments: [])).write(to: draftURL)

        var revealCalls: [URL] = []
        var deleteCalls: [URL] = []
        let spy = SpyExportNotifier()
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 },
            notifier: spy,
            zoomRenderer: NonEmptyFileZoomRenderer(outputURL: outputURL),
            postExportPrefs: { (true, true) }, // 双开：整片导出会 reveal + 删原片
            revealInFinder: { revealCalls.append($0) },
            deleteOriginalAndDraft: { original, _ in
                // 生产同款效果：缝被调用即真删原片（「原片仍在」同时钉住误删与误走后动作两条路径）
                deleteCalls.append(original)
                try? FileManager.default.removeItem(at: original)
                return true
            })
        let document = EditDocument(clips: [EditClip(sourceStart: 1, sourceEnd: 2)], zoomSegments: [])

        let rendered = await vm.renderClip(
            makeItem(named: originalName), document: document,
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264))

        XCTAssertEqual(rendered, outputURL, "产物地址被返回")
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path), "原片仍在（不走导出后动作）")
        XCTAssertTrue(FileManager.default.fileExists(atPath: draftURL.path), "编辑草稿仍在（不清草稿）")
        XCTAssertTrue(deleteCalls.isEmpty, "删除缝未被调用")
        XCTAssertTrue(revealCalls.isEmpty, "reveal 缝未被调用")
        XCTAssertEqual(spy.completedURLs, [outputURL], "完成通知指向产物")
        XCTAssertEqual(spy.completedOriginalDeleted, [false], "完成通知 originalDeleted == false")
        XCTAssertTrue(spy.failureMessages.isEmpty, "成功路径无失败通知")
        XCTAssertNil(vm.zoomRenderProgress, "完成后进度复位空闲")
    }

    /// Task 10c #4：产物地址（`<原名>_片段.mp4`，经缝透传到渲染器）被返回并自动入列。
    func testRenderClipEnrollsAndReturnsOutput() async throws {
        let originalName = "录屏_2026-11-29_10-00-00.mp4"
        let originalURL = directory.appendingPathComponent(originalName)
        try Data("raw".utf8).write(to: originalURL)
        let expectedOutput = OfflineZoomRenderer.clipDestinationURL(for: originalURL)
        XCTAssertEqual(expectedOutput.lastPathComponent, "录屏_2026-11-29_10-00-00_片段.mp4", "前置：片段命名")
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 },
            zoomRenderer: DestinationHonoringZoomRenderer(
                fallbackURL: directory.appendingPathComponent("兜底.mp4")))

        let rendered = await vm.renderClip(
            makeItem(named: originalName),
            document: EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 1)], zoomSegments: []),
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264))

        XCTAssertEqual(rendered, expectedOutput, "返回 = 经缝传入的目标地址（`_片段` 命名透传到渲染器）")
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedOutput.path), "产物在盘")
        XCTAssertEqual(
            Set(vm.items.map(\.url.lastPathComponent)),
            ["录屏_2026-11-29_10-00-00.mp4", "录屏_2026-11-29_10-00-00_片段.mp4"],
            "成功后自动入列（refresh——产物在列表里可见）")
        XCTAssertNil(vm.zoomRenderProgress, "完成后进度复位空闲")
    }

    /// Task 10c #5：单飞门互门——整片导出进行中时 `renderClip` 返回 nil（渲染缝零调用、不排队）；
    /// 反之片段导出进行中时 `renderZoom` 同样返回 nil。被拒请求在独立 Task 里发起、先断言缝
    /// 调用数再放行：门失效时被误放进缝的请求不会把测试本身挂死（直接 await 被拒请求会等到
    /// 放行门，而放行在它之后），而是按断言快速失败。
    func testRenderClipRespectsSingleFlightGate() async throws {
        let item = makeItem(named: "录屏_2026-11-29_11-00-00.mp4")
        let document = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 1)], zoomSegments: [])
        let options = ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264)
        func makeViewModel(_ seam: GatedClipZoomRenderer) -> RecordingListViewModel {
            RecordingListViewModel(
                store: RecordingFileStore(baseDirectory: directory),
                durationProvider: { _ in 42.0 },
                zoomRenderer: seam)
        }

        // 整片导出进行中 → renderClip 返回 nil
        let fullSeam = GatedClipZoomRenderer(outputURL: directory.appendingPathComponent("互门A_缩放.mp4"))
        let fullVM = makeViewModel(fullSeam)
        let fullRun = Task { await fullVM.renderZoom(item, segments: [], options: options) }
        await fulfillment(of: [fullSeam.entered], timeout: 5)
        let clipAttempt = Task { await fullVM.renderClip(item, document: document, options: options) }
        try await Task.sleep(nanoseconds: 200_000_000) // 给被拒请求一个运行窗口（门有效 → 早已返回 nil）
        XCTAssertEqual(fullSeam.callCount, 1, "整片导出进行中 → 片段导出不触达渲染缝")
        fullSeam.resumeGate()
        let rejectedClip = await clipAttempt.value
        XCTAssertNil(rejectedClip, "整片导出进行中 → renderClip 被单飞门拒绝返回 nil")
        _ = await fullRun.value
        XCTAssertEqual(fullSeam.callCount, 1, "被拒绝的请求不排队——整片导出完成后片段导出不复活")
        XCTAssertNil(fullVM.zoomRenderProgress)

        // 片段导出进行中 → renderZoom 返回 nil
        let clipSeam = GatedClipZoomRenderer(outputURL: directory.appendingPathComponent("互门B_片段.mp4"))
        let clipVM = makeViewModel(clipSeam)
        let clipRun = Task { await clipVM.renderClip(item, document: document, options: options) }
        await fulfillment(of: [clipSeam.entered], timeout: 5)
        let zoomAttempt = Task { await clipVM.renderZoom(item, segments: [], options: options) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(clipSeam.callCount, 1, "片段导出进行中 → 整片导出不触达渲染缝")
        clipSeam.resumeGate()
        let rejectedZoom = await zoomAttempt.value
        XCTAssertNil(rejectedZoom, "片段导出进行中 → renderZoom 被单飞门拒绝返回 nil")
        let clipOutput = await clipRun.value
        XCTAssertNotNil(clipOutput, "放行后片段导出正常完成")
        XCTAssertEqual(clipSeam.callCount, 1, "被拒绝的请求不排队——片段导出完成后整片导出不复活")
        XCTAssertNil(clipVM.zoomRenderProgress)
    }

    /// 恒抛错的假渲染缝（失败路径无头直达；只实现基础重载，变体经 extension 缺省落回）。
    private struct ThrowingZoomRenderer: ZoomRendering {
        let error: Error

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            options: ExportVideoOptions, progress: @escaping (Double) -> Void
        ) async throws -> URL {
            throw error
        }
    }

    /// Task 10c 补（brief 第 3 部分「失败：同 `renderZoom` 透传错误通知，返回 nil」）：渲染缝
    /// 抛错 → 返回 nil、失败通知 errorDescription 原样透传、无完成通知、进度复位空闲。
    func testRenderClipFailureSurfacesNotificationWithoutCompletion() async throws {
        let spy = SpyExportNotifier()
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 },
            notifier: spy,
            zoomRenderer: ThrowingZoomRenderer(error: OfflineZoomRenderer.RenderError.noRenderableSamples))

        let rendered = await vm.renderClip(
            makeItem(named: "录屏_2026-11-29_12-00-00.mp4"),
            document: EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 1)], zoomSegments: []),
            options: ExportVideoOptions(fps: nil, maxHeight: nil, codec: .h264))

        XCTAssertNil(rendered, "失败返回 nil")
        XCTAssertEqual(
            spy.failureMessages, ["缩放导出失败：源不含可解码的媒体样本"],
            "失败必须以通知呈现（errorDescription 原样透传，runExport 同纪律）")
        XCTAssertTrue(spy.completedURLs.isEmpty, "失败路径不得发完成通知")
        XCTAssertNil(vm.zoomRenderProgress, "失败后进度复位空闲")
    }
}

// MARK: - P8 导出编排测试替身（T16）：ExportCore 为 enum 静态面不可替换，经缝注入假实现

/// 主线程外推送进度的假导出服务：模拟 T15 契约「进度回调在主线程外」；返回前自身
/// hop 主线程一次——VM 续体晚于进度 hop 入队（主队列 FIFO），hop 必先执行，断言不受
/// 「晚到 hop 被代际校验丢弃」竞态干扰。
private final class OffMainProgressExporter: ExportServing {
    func exportGIF(
        from url: URL, options: GIFExportOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                progress(0.42)
                continuation.resume()
            }
        }
        await MainActor.run {}
        return url
    }

    func compress(
        from url: URL, preset: CompressionPreset, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        url
    }
}

/// 恒抛错的假导出服务：失败路径无头直达。
private struct ThrowingExporter: ExportServing {
    let error: Error

    func exportGIF(
        from url: URL, options: GIFExportOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        throw error
    }

    func compress(
        from url: URL, preset: CompressionPreset, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        throw error
    }
}

/// ExportNotifying spy：收集导出完成/失败通知供断言（同 CaptureControllerTests SpyNotifier 纪律）。
@MainActor
private final class SpyExportNotifier: ExportNotifying {
    var completedURLs: [URL] = []
    /// 与 completedURLs 同序：每次完成通知的 originalDeleted 载荷（Q6）。
    var completedOriginalDeleted: [Bool] = []
    var failureMessages: [String] = []

    func notifyExportCompleted(fileURL: URL, originalDeleted: Bool) {
        completedURLs.append(fileURL)
        completedOriginalDeleted.append(originalDeleted)
    }
    func notifyExportFailed(message: String) { failureMessages.append(message) }
}
