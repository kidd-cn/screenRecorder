import AppKit
import AVFoundation
import Foundation

/// 导出服务缝（P8/T16，编排层注入面）：ExportCore 为 enum 静态函数面不可替换——VM
/// 编排经此缝注入假实现做无头测试（进度 hop / 失败通知 / 建议名三钉点直达）。生产默认
/// 实现 `ExportCoreService` 原样转发 T15 静态函数；消费契约（ExportCore 钉定）：进度
/// 0…1 单调不减、终值恰一次、主线程外调用（UI 侧自行 hop），输出命名冲突惯例在
/// ExportCore 命名助手内。
protocol ExportServing {
    func exportGIF(
        from url: URL, options: GIFExportOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL

    func compress(
        from url: URL, preset: CompressionPreset, progress: @escaping (Double) -> Void
    ) async throws -> URL
}

/// 缩放渲染缝（P9/T18）：OfflineZoomRenderer 为 enum 静态函数面不可替换——编辑器编排
/// 经此缝注入假实现做无头测试（ExportServing 同纪律）。消费契约（T17 钉定）：进度
/// 0…1 严格递增、终值恰一次、主线程外调用（UI/编排侧自行 hop）。
protocol ZoomRendering {
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL

    /// 混合模式变体（02.png Task 6）：既有实现（含无头测试假件）缺省落 extension
    /// 转发（blendMode 丢弃）；生产实现覆写本要求真转发。协议要求（非 extension
    /// 普通方法）——存在 existential 调用须走动态派发到具体 witness。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL

    /// 目标地址变体（02.png Task 10c 导出片段）：同 Task 6 模式——协议要求（存在 existential
    /// 调用须动态派发到具体 witness），既有实现（含无头测试假件）缺省落 extension 转发
    ///（destinationURL 丢弃，落 blendMode 变体）；生产实现覆写本要求真转发（`<原名>_片段.mp4`
    /// 经缝落到渲染器 `render(destinationURL:)`）。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, destinationURL: URL?, options: ExportVideoOptions,
        progress: @escaping (Double) -> Void
    ) async throws -> URL

    /// 原声音量变体（Task 18b 音频混音）：同 Task 6/10c 模式——协议要求（存在 existential
    /// 调用须动态派发到具体 witness），既有实现（含无头测试假件）缺省落 extension 转发
    ///（sourceVolume 丢弃，落 destinationURL 变体）；生产实现覆写本要求真转发（渲染器构造
    /// `editDocument` 时传入，两条音频路径按既有机制消费——0 = 消除原声）。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, destinationURL: URL?, sourceVolume: Double,
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL

    /// 多源变体（多源拼接 Phase A-2）：媒体池 + 来源 URL 解析结果经缝透传到渲染器
    ///（re-validate 携带 `mediaSources`，逐片段 reader 按 `poolSourceURLs` 开来源）。
    /// 同既有变体模式——协议要求（existential 调用动态派发），既有假件经 extension
    /// 缺省转发（两参丢弃）；生产实现覆写真转发。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, destinationURL: URL?, sourceVolume: Double,
        mediaSources: [EditMediaSource], poolSourceURLs: [String: URL],
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL

    /// 覆盖轨叠层变体（C-1 Task 4）：叠层元素经缝透传到渲染器（成品轴，渲染侧
    /// validate）。同既有变体模式——协议要求（existential 调用动态派发），既有假件
    /// 经 extension 缺省转发（参数丢弃）；生产实现覆写真转发。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, overlays: [EditOverlay],
        destinationURL: URL?, sourceVolume: Double,
        mediaSources: [EditMediaSource], poolSourceURLs: [String: URL],
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL
}

extension ZoomRendering {
    /// blendMode 缺省实现（既有假实现零改动缝）：丢弃 blendMode 落旧签名——假件
    /// 消费面只钉进度/编排语义，混合模式与其无关。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await render(sourceURL: sourceURL, segments: segments, clips: clips,
                         keyframes: keyframes, transitions: transitions, transform: transform,
                         adjust: adjust, options: options, progress: progress)
    }

    /// destinationURL 缺省实现（既有假实现零改动缝）：丢弃 destinationURL 落 blendMode
    /// 变体——假件消费面只钉进度/编排语义，落盘地址与其无关。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, destinationURL: URL?, options: ExportVideoOptions,
        progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await render(sourceURL: sourceURL, segments: segments, clips: clips,
                         keyframes: keyframes, transitions: transitions, transform: transform,
                         adjust: adjust, blendMode: blendMode, options: options, progress: progress)
    }

    /// sourceVolume 缺省实现（既有假实现零改动缝）：丢弃 sourceVolume 落 destinationURL
    /// 变体——假件消费面只钉进度/编排语义，原声音量与其无关。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, destinationURL: URL?, sourceVolume: Double,
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await render(sourceURL: sourceURL, segments: segments, clips: clips,
                         keyframes: keyframes, transitions: transitions, transform: transform,
                         adjust: adjust, blendMode: blendMode, destinationURL: destinationURL,
                         options: options, progress: progress)
    }

    /// 多源变体缺省实现（既有假实现零改动缝）：丢弃 mediaSources / poolSourceURLs 落
    /// sourceVolume 变体——假件只钉编排/进度语义，多源参数与其无关。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, destinationURL: URL?, sourceVolume: Double,
        mediaSources: [EditMediaSource], poolSourceURLs: [String: URL],
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await render(
            sourceURL: sourceURL, segments: segments, clips: clips, keyframes: keyframes,
            transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, destinationURL: destinationURL, sourceVolume: sourceVolume,
            options: options, progress: progress)
    }

    /// 叠层变体缺省实现（既有假实现零改动缝）：丢弃 overlays 落多源变体——假件只钉
    /// 编排/进度语义，叠层元素与其无关。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, overlays: [EditOverlay],
        destinationURL: URL?, sourceVolume: Double,
        mediaSources: [EditMediaSource], poolSourceURLs: [String: URL],
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await render(
            sourceURL: sourceURL, segments: segments, clips: clips, keyframes: keyframes,
            transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, destinationURL: destinationURL, sourceVolume: sourceVolume,
            mediaSources: mediaSources, poolSourceURLs: poolSourceURLs,
            options: options, progress: progress)
    }
}

/// `ZoomRendering` 生产实现：直调 OfflineZoomRenderer 静态函数（T17 消费契约零损耗转发）。
struct OfflineZoomRendererService: ZoomRendering {
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: segments, clips: clips, keyframes: keyframes,
            transitions: transitions, transform: transform, adjust: adjust,
            options: options, progress: progress)
    }

    /// 混合模式真转发（覆写 extension 缺省——blendMode 落渲染器 blend 分派）。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: segments, clips: clips, keyframes: keyframes,
            transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, options: options, progress: progress)
    }

    /// 目标地址真转发（覆写 extension 缺省——destinationURL 落渲染器 `render(destinationURL:)`）。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, destinationURL: URL?, options: ExportVideoOptions,
        progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: segments, clips: clips, keyframes: keyframes,
            transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, destinationURL: destinationURL,
            options: options, progress: progress)
    }

    /// 原声音量真转发（覆写 extension 缺省——sourceVolume 落渲染器 `editDocument`）。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, destinationURL: URL?, sourceVolume: Double,
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: segments, clips: clips, keyframes: keyframes,
            transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, sourceVolume: sourceVolume, destinationURL: destinationURL,
            options: options, progress: progress)
    }

    /// 多源真转发（覆写 extension 缺省——mediaSources / poolSourceURLs 落渲染器）。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, destinationURL: URL?, sourceVolume: Double,
        mediaSources: [EditMediaSource], poolSourceURLs: [String: URL],
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: segments, clips: clips, keyframes: keyframes,
            transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, sourceVolume: sourceVolume, destinationURL: destinationURL,
            mediaSources: mediaSources, poolSourceURLs: poolSourceURLs,
            options: options, progress: progress)
    }

    /// 叠层真转发（覆写 extension 缺省——overlays 落渲染器，C-1 Task 4）。
    func render(
        sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
        transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
        blendMode: EditBlendMode, overlays: [EditOverlay],
        destinationURL: URL?, sourceVolume: Double,
        mediaSources: [EditMediaSource], poolSourceURLs: [String: URL],
        options: ExportVideoOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await OfflineZoomRenderer.render(
            sourceURL: sourceURL, segments: segments, clips: clips, keyframes: keyframes,
            transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, overlays: overlays, sourceVolume: sourceVolume,
            destinationURL: destinationURL,
            mediaSources: mediaSources, poolSourceURLs: poolSourceURLs,
            options: options, progress: progress)
    }
}

/// `ExportServing` 生产实现：直调 ExportCore 静态函数（T15 消费契约零损耗转发）。
struct ExportCoreService: ExportServing {
    func exportGIF(
        from url: URL, options: GIFExportOptions, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await ExportCore.exportGIF(from: url, options: options, progress: progress)
    }

    func compress(
        from url: URL, preset: CompressionPreset, progress: @escaping (Double) -> Void
    ) async throws -> URL {
        try await ExportCore.compress(from: url, preset: preset, progress: progress)
    }
}

/// 导出通知缝（P8/T16）：完成/失败通知出口。生产实现接 `UNRecordingNotifier`（App 层
/// extension，T11 新通知类型进 notifier 先例）；测试注入 spy——UNUserNotificationCenter
/// 在无头测试进程不可用，必须可替换（同 `RecordingNotifying` 缝纪律）。通知是尽力而为
/// 的副通道，成片落盘才是主契约。Q6：完成通知携带 `originalDeleted`（编辑导出后动作
/// 是否真的删了原始文件）——文案钉定 true 时正文追加「（原始文件已删除）」，删除必须
/// 向用户显名（spec 安全纪律）。
@MainActor
protocol ExportNotifying: AnyObject {
    func notifyExportCompleted(fileURL: URL, originalDeleted: Bool)
    func notifyExportFailed(message: String)
}

/// 文件列表窗口（Task 18）消费的列表模型：refresh 拉取目录 + 异步补齐时长，delete/rename
/// 同步磁盘与 items；P8 起承载导出编排（调 ExportCore、进度转发主线程、错误以通知呈现）。
///
/// store 取数缝（T17 审查发现修复，本任务落实）：视图模型不持有 store 结构体固定拷贝——
/// 偏好设置换输出目录后装配层整只换装 `fileStore`（`updateOutputDirectory`）并同步换入
/// 控制器，固定拷贝会静默读旧目录。refresh/delete/rename 时刻经 `storeProvider` 取
/// 当前 store，列表与装配层永远一致。
@MainActor
final class RecordingListViewModel: ObservableObject {
    @Published var items: [RecordingFileMetadata] = []

    /// 进行中导出的进度（P8，GIF/压缩小窗进度条消费）：nil = 空闲；0…1 = 进行中。
    /// ExportCore 回调在主线程外（T15 契约）——写路径一律经 `runExport` 的 @MainActor hop。
    @Published private(set) var exportProgress: Double?

    /// 进行中缩放渲染的进度（T18，编辑器小窗进度条消费）：nil = 空闲；0…1 = 进行中。
    /// OfflineZoomRenderer 回调在主线程外（T17 契约）——写路径一律经 `runZoomRender`
    /// 的 @MainActor hop（整片导出 `renderZoom` 与片段导出 `renderClip` 共用）。GIF/压缩
    /// 与缩放渲染两条编排经忙布尔**互门**（一方进行中则另一方入口直接忽略——见
    /// `runExport` / `runZoomRender`）。
    @Published private(set) var zoomRenderProgress: Double?

    /// 当前 store 取数缝（装配层提供）。
    private let storeProvider: () -> RecordingFileStore
    private let durationProvider: (URL) async throws -> TimeInterval?
    private let exportService: ExportServing
    private let zoomRenderer: ZoomRendering
    private let notifier: ExportNotifying?
    /// 已移出条目记账缝（Q4）：`removeFromList` 的持久化出口；缺省空集 + write no-op
    /// ——既有用例零改动。生产装配与 fileStore 注入**同一实例**（过滤在 store.contents()
    /// 读同一账本，记账与列表一致）。
    private let removedList: RemovedListStore
    /// 编辑导出后动作三缝（Q6，均带缺省——既有用例零改动；仅 `renderZoom` 成功路径
    /// 消费，GIF/压缩导出不挂钩）：
    /// - `postExportPrefs`：**导出完成时刻**读偏好（导出事件语义，非开录快照——两次
    ///   导出之间改偏好即时生效），返回（reveal 开关，删除原始开关）；
    /// - `revealAction`：Finder 定位缝（生产 = NSWorkspace.activateFileViewerSelecting，
    ///   恒指向新成片）；
    /// - `deleteOriginalAndDraft`：删除缝——生产闭包在删除前**再做一道**存在 + 字节
    ///   > 0 校验（纵深防御第二道，第一道在 `PostExportActions.plan`），删原始后草稿
    ///   尽力而为随删；返回是否真的删了原始（完成通知 `originalDeleted` 载荷的真源）。
    private let postExportPrefs: () -> (reveal: Bool, deleteOriginal: Bool)
    private let revealAction: (URL) -> Void
    private let deleteOriginalAndDraft: (URL, URL?) -> Bool

    /// 进行中导出代际（非 Published，主 actor 独占）：**单调递增、不复用**——进度 hop
    /// 的代际校验（见 `runExport`）；`defer` 出场即换代，本代结束后晚到的 hop 不得穿
    /// 守卫冒充下一代（T16 归位回收形态的停放缺陷修复，与 `zoomRenderRunID` 同形态）。
    private var exportRunID = 0

    /// 导出单飞忙布尔（与代数解耦）：进行中判定只看本布尔，不复用 0/1 回收。
    private var exportInFlight = false

    /// 缩放渲染运行代数（T18，主 actor 独占）：**单调递增、不复用**——只作进度 hop 的
    /// 代际校验（本代结束后晚到的 hop 被丢弃）；T16 `exportRunID` 归位回收形态的已知
    /// 停放缺陷（相邻代语义不成立）在此不复制（controller 对 T18 运行态的立法形态）。
    private var zoomRenderRunID = 0

    /// 缩放渲染单飞忙布尔（T18）：进行中判定只看本布尔，与代数解耦（不复用 0/1 回收）。
    private var zoomRenderInFlight = false

    /// 默认实现放闭包便于测试注入（真实实现仅在生产使用，测试注入假 .mp4 也能拿到时长）。
    /// 参数为 throwing：AVAsset.load(.duration) 可抛（损坏/不可读文件），refresh 侧以 try? 归一为 nil。
    /// 导出/通知/渲染缝缺省生产实现与 nil——既有测试零改动；生产装配显式传 `UNRecordingNotifier`。
    init(
        storeProvider: @escaping () -> RecordingFileStore,
        durationProvider: @escaping (URL) async throws -> TimeInterval? = { try await AVURLAsset(url: $0).load(.duration).seconds },
        exportService: ExportServing = ExportCoreService(),
        notifier: ExportNotifying? = nil,
        zoomRenderer: ZoomRendering = OfflineZoomRendererService(),
        removedList: RemovedListStore = RemovedListStore(read: { [] }, write: { _ in }),
        postExportPrefs: @escaping () -> (reveal: Bool, deleteOriginal: Bool) = { (false, false) },
        revealInFinder: @escaping (URL) -> Void = { _ in },
        deleteOriginalAndDraft: @escaping (URL, URL?) -> Bool = { _, _ in false }
    ) {
        self.storeProvider = storeProvider
        self.durationProvider = durationProvider
        self.exportService = exportService
        self.notifier = notifier
        self.zoomRenderer = zoomRenderer
        self.removedList = removedList
        self.postExportPrefs = postExportPrefs
        self.revealAction = revealInFinder
        self.deleteOriginalAndDraft = deleteOriginalAndDraft
    }

    /// 固定 store 便捷构造（既有测试与一次性场景）：取数缝恒返回该 store。
    convenience init(
        store: RecordingFileStore,
        durationProvider: @escaping (URL) async throws -> TimeInterval? = { try await AVURLAsset(url: $0).load(.duration).seconds },
        exportService: ExportServing = ExportCoreService(),
        notifier: ExportNotifying? = nil,
        zoomRenderer: ZoomRendering = OfflineZoomRendererService(),
        removedList: RemovedListStore = RemovedListStore(read: { [] }, write: { _ in }),
        postExportPrefs: @escaping () -> (reveal: Bool, deleteOriginal: Bool) = { (false, false) },
        revealInFinder: @escaping (URL) -> Void = { _ in },
        deleteOriginalAndDraft: @escaping (URL, URL?) -> Bool = { _, _ in false }
    ) {
        self.init(
            storeProvider: { store }, durationProvider: durationProvider,
            exportService: exportService, notifier: notifier, zoomRenderer: zoomRenderer,
            removedList: removedList, postExportPrefs: postExportPrefs,
            revealInFinder: revealInFinder, deleteOriginalAndDraft: deleteOriginalAndDraft)
    }

    /// 重新扫描目录并补齐每条时长；读取失败按 nil 处理。store 在调用时刻经缝取当前值
    ///（换输出目录后刷新即见新目录）。
    func refresh() async {
        var current = storeProvider().contents()
        for index in current.indices {
            current[index].duration = try? await durationProvider(current[index].url)
        }
        items = current
    }

    /// 删除磁盘文件并同步移除列表项；删除失败以 refresh 复核。作用于当前 store。
    /// T18：缩放分段草稿（`<成片>.zoomdraft.json`）随成片一并删除——草稿是成片的
    /// 派生物，不留孤儿草稿。
    func delete(_ item: RecordingFileMetadata) {
        storeProvider().delete(item.url)
        try? FileManager.default.removeItem(at: Self.draftURL(for: item.url))
        items.removeAll { $0.id == item.id }
    }

    /// 移出列表（Q4，记账不删文件）：路径入已移出集合（经账本缝持久化）并 refresh
    /// 复核列表——条目消失而磁盘文件原地保留。记账按绝对路径：同名文件日后重现或
    /// 改名产生的新路径不在集合 → 条目照常出现；集合中的 stale 路径由 contents()
    /// 自愈剔除（见 RecordingFileStore.contents）。作用于**账本缝自身**（不随
    /// storeProvider 换目录——账本实例由装配层与 fileStore 共用同一只）。
    func removeFromList(_ item: RecordingFileMetadata) async {
        removedList.remove(item.url.path)
        await refresh()
    }

    /// 同目录内重命名并刷新列表；失败（重名/权限等）时错误照抛给视图层做告警，但列表
    /// 同样以 refresh 复核磁盘现状（审查修复轮 1 #4：失败后列表仍与磁盘一致）。作用于
    /// 当前 store。T18：缩放分段草稿随成片更名（成片改名后旧名草稿会成孤儿，永无随删
    /// 机会——移动为尽力而为，移动失败不阻断重命名主流程）。
    func rename(_ item: RecordingFileMetadata, to: String) async throws {
        let oldDraftURL = Self.draftURL(for: item.url)
        do {
            try storeProvider().rename(item.url, toName: to)
        } catch {
            await refresh()
            throw error
        }
        let newDraftURL = Self.draftURL(
            for: storeProvider().baseDirectory.appendingPathComponent(to))
        if FileManager.default.fileExists(atPath: oldDraftURL.path) {
            try? FileManager.default.moveItem(at: oldDraftURL, to: newDraftURL)
        }
        await refresh()
    }

    /// 在 Finder 中定位并选中该文件。
    func revealInFinder(_ item: RecordingFileMetadata) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    // MARK: - 导出编排（P8）

    /// 建议 GIF 输出名（小窗预填）：`<原名>_gif.gif`；冲突 " (n)" 惯例在 ExportCore
    /// 命名助手（单一事实源，含对真实目录的存在性探测）。
    func suggestedGIFDestinationName(for item: RecordingFileMetadata) -> String {
        ExportCore.gifDestinationURL(for: item.url).lastPathComponent
    }

    /// 建议压缩输出名（小窗预填）：`<原名>_压缩.mp4`（同上单一事实源）。
    func suggestedCompressedDestinationName(for item: RecordingFileMetadata) -> String {
        ExportCore.compressedDestinationURL(for: item.url).lastPathComponent
    }

    /// 导出 GIF（参数档位即 `GIFExportOptions`，UI Picker 只出档位集合不另造档）。
    func exportGIF(_ item: RecordingFileMetadata, options: GIFExportOptions) async {
        await runExport(.gif(url: item.url, options: options))
    }

    /// 压缩导出（参数档位即 `CompressionPreset`）。
    func compress(_ item: RecordingFileMetadata, preset: CompressionPreset) async {
        await runExport(.compress(url: item.url, preset: preset))
    }

    /// 导出计划（编排层私有）：源 + 参数的枚举，`run(_:)` 经缝调 ExportCore 对应入口。
    private enum ExportPlan {
        case gif(url: URL, options: GIFExportOptions)
        case compress(url: URL, preset: CompressionPreset)

        func run(_ service: ExportServing, progress: @escaping (Double) -> Void) async throws -> URL {
            switch self {
            case .gif(let url, let options):
                return try await service.exportGIF(from: url, options: options, progress: progress)
            case .compress(let url, let preset):
                return try await service.compress(from: url, preset: preset, progress: progress)
            }
        }
    }

    /// 导出编排共用主体：单飞门（GIF/压缩 × 缩放渲染互门）+ 进度 @MainActor hop +
    /// 完成/失败通知。
    /// - 单飞：进行中（`exportInFlight`）忽略新请求（UI 侧「开始导出」按钮同禁用）；
    ///   缩放渲染进行中（`zoomRenderInFlight`）同样忽略（互门）；
    /// - 进度 hop：T15 回调主线程外——`@Sendable` 缝闭包（不携带模型 actor 隔离）内
    ///   `Task { @MainActor }` 写 `exportProgress`；`exportRunID` 代际校验丢弃本代结束
    ///   后晚到的 hop（终值 1.0 晚于复位会卡死空闲判定），`max` 保 hop 乱序下仍单调
    ///   （T15 本就单调不减，此处仅护 hop 重排）；
    /// - 失败：ExportError 文案族 errorDescription 完整行透传通知缝（「导出失败：…」）；
    ///   非 ExportError 透出系统本地化描述（重命名失败 NSAlert 同纪律）；
    /// - 成功：完成通知（`notifySaved` 对称文案）。
    private func runExport(_ plan: ExportPlan) async {
        guard !exportInFlight, !zoomRenderInFlight else { return }
        exportInFlight = true
        exportRunID += 1
        let runID = exportRunID
        exportProgress = 0
        defer {
            exportRunID += 1 // 出场即换代：本代结束后晚到的 hop 不得穿守卫冒充下一代
            exportInFlight = false
            exportProgress = nil
        }

        let forward: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let self, self.exportRunID == runID else { return }
                self.exportProgress = max(self.exportProgress ?? 0, value)
            }
        }
        do {
            let outputURL = try await plan.run(exportService, progress: forward)
            // Q6 范围钉定：编辑导出后动作**仅挂缩放分段编辑器导出**（renderZoom）——
            // GIF/压缩导出无原始文件删除语义（输出即唯一产物），originalDeleted 恒 false。
            notifier?.notifyExportCompleted(fileURL: outputURL, originalDeleted: false)
        } catch {
            notifier?.notifyExportFailed(
                message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    // MARK: - 剪辑草稿持久化（剪辑 v1：EditDocument = 剪除段 + 缩放段，P9/T18 沿革）

    /// 草稿文件 URL：`<成片>.zoomdraft.json`——**成片全名追加** `.zoomdraft.json` 后缀
    ///（含原扩展名），与成片同目录。字面读法（成片 = 含扩展名的文件）且同名不同扩展的
    /// 成片（`foo.mp4` / `foo.m4a`）草稿互不串档。文件名沿用既有（剪辑 v1 只换载荷
    /// 格式），删除/重命名随删随移的既有生命周期零改动。
    static func draftURL(for movieURL: URL) -> URL {
        movieURL.appendingPathExtension("zoomdraft.json")
    }

    /// 读草稿（剪辑 v2 片段流 + 旧版迁移）：v2 `EditDocument{clips, zoomSegments}` →
    /// 直接用；v1 `EditDocument{cuts, zoomSegments}`（剪除段标记形态）→ 波纹折叠迁移为
    /// clips；v0 纯 `[ZoomSegment]` 数组 → clips 空。文件缺失/全败 → 空文档（模型侧
    /// 时长就绪后置单 clip 全程）。全部过 validate（再用前的闸）。
    func loadDraft(for item: RecordingFileMetadata, sourceDuration: TimeInterval) -> EditDocument {
        guard let data = try? Data(contentsOf: Self.draftURL(for: item.url)) else {
            return EditDocument.empty
        }
        // 版本路由（键嗅探）：v1 JSON 含 "cuts" 键——v2 解码器对它会「成功」解出空
        // clips（decodeIfPresent 缺省），必须先嗅探再路由，否则 v1 迁移分支永远不可达。
        let hasCutsKey = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?
            .keys.contains("cuts") ?? false
        if hasCutsKey {
            struct LegacyV1Document: Codable {
                var cuts: [CutSegment]
                var zoomSegments: [ZoomSegment]?
            }
            if let legacy = try? JSONDecoder().decode(LegacyV1Document.self, from: data) {
                var migrated = EditDocument.migrating(
                    cuts: legacy.cuts.map { ($0.start, $0.end) },
                    duration: max(sourceDuration, 0))
                migrated.zoomSegments = ZoomSegment.validate(legacy.zoomSegments ?? [])
                return EditDocument.validate(migrated)
            }
        }
        if let decoded = try? JSONDecoder().decode(EditDocument.self, from: data) {
            return EditDocument.validate(decoded)
        }
        if let legacy = try? JSONDecoder().decode([ZoomSegment].self, from: data) {
            return EditDocument(clips: [], zoomSegments: ZoomSegment.validate(legacy))
        }
        return EditDocument.empty
    }

    /// 写草稿：先过 `EditDocument.validate`（**存**前的闸——编辑器统一闸之后的第二道
    /// 防线，幂等）再原子落盘；磁盘失败照抛（调用方编辑器侧尽力而为 `try?`）。
    /// （剪辑 v2 片段流载荷；v1 草稿在 loadDraft 侧迁移。）
    func saveDraft(_ document: EditDocument, for item: RecordingFileMetadata) throws {
        let data = try JSONEncoder().encode(EditDocument.validate(document))
        try data.write(to: Self.draftURL(for: item.url), options: [.atomic])
    }

    // MARK: - 缩放渲染编排（P9/T18）

    /// 建议编辑导出名（编辑器小窗预填，剪辑 v2 分流）：文档含剪辑痕迹 →
    /// `<原名>_剪辑.mp4`；纯缩放段 → `<原名>_缩放.mp4`。冲突 " (n)" 惯例在
    /// OfflineZoomRenderer 命名助手（单一事实源，含对真实目录的存在性探测）。
    func suggestedEditedDestinationName(for item: RecordingFileMetadata, hasEdits: Bool) -> String {
        let url = hasEdits
            ? OfflineZoomRenderer.editedDestinationURL(for: item.url)
            : OfflineZoomRenderer.zoomedDestinationURL(for: item.url)
        return url.lastPathComponent
    }

    /// 缩放渲染编排共用核心（02.png Task 10c 抽取——`renderZoom` 与 `renderClip` 共用同一份
    /// 编排，**不得**再复制第二份）：单飞门 + 代际 + 进度 @MainActor hop + 成功后自动入列 +
    /// 完成/失败通知；两个入口各自只保留「传什么 / 成功后做什么」的差异。
    /// - `render`：渲染缝调用（progress 即本代 hop 闭包）——入口在此决定走哪个重载、传哪些
    ///   字段（validate 亦在各入口做）；
    /// - `onSuccess`：成功后的差异动作（refresh 之后、完成通知之前执行），返回值即完成通知的
    ///   `originalDeleted` 载荷（`renderZoom`：导出后动作 + 清草稿；`renderClip`：恒 false）；
    /// - 失败：errorDescription 透传通知缝（runExport 同纪律），返回 nil；被单飞门拒绝同样 nil。
    /// - 单飞（T18 立法形态）：进行中（`zoomRenderInFlight`）或 GIF/压缩导出进行中
    ///   （`exportInFlight`）忽略新请求（互门——原「并发无害」停放项收口）；代数
    ///   `zoomRenderRunID` 单调递增不复用（T16 exportRunID 回收停放缺陷不复制）；
    /// - 进度 hop：T17 回调主线程外且严格递增——`@Sendable` 缝闭包内 `Task { @MainActor }`
    ///   写 `zoomRenderProgress`，代际校验丢晚到 hop，`max` 护 hop 重排（runExport 同款）；
    /// - 出场：defer 内 `zoomRenderRunID += 1` 换代——本代结束后晚到的 hop 被代际
    ///   校验丢弃，不冒充下一代（钉测 testLateProgressHopFromFinishedGenerationIsDropped）。
    private func runZoomRender(
        render: (_ progress: @escaping @Sendable (Double) -> Void) async throws -> URL,
        onSuccess: (URL) -> Bool
    ) async -> URL? {
        guard !zoomRenderInFlight, !exportInFlight else { return nil }
        zoomRenderInFlight = true
        zoomRenderRunID += 1
        let runID = zoomRenderRunID
        zoomRenderProgress = 0
        defer {
            zoomRenderRunID += 1 // 出场即换代：本代结束后晚到的 hop 不得穿守卫冒充下一代
            zoomRenderInFlight = false
            zoomRenderProgress = nil
        }

        let forward: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let self, self.zoomRenderRunID == runID else { return }
                self.zoomRenderProgress = max(self.zoomRenderProgress ?? 0, value)
            }
        }
        do {
            let outputURL = try await render(forward)
            await refresh() // 自动入列（成功产物立即可见；_压缩.mp4 先例）
            let originalDeleted = onSuccess(outputURL)
            notifier?.notifyExportCompleted(fileURL: outputURL, originalDeleted: originalDeleted)
            return outputURL
        } catch {
            notifier?.notifyExportFailed(
                message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            return nil
        }
    }

    /// 缩放渲染编排（编辑器「开始导出」，整片导出）：编排经 `runZoomRender` 共用核心（单飞
    /// 门 / 代际 / 进度 hop / 自动入列 / 通知）。本入口的差异：
    /// - validate：编辑器统一闸已过 validate，编排边界再过一道（幂等）——渲染缝的
    ///   「**用**」前置闸不依赖调用方自律；
    /// - `sourceVolume`（Task 18b 原声音量接线）：经缝透传到渲染器 `editDocument`（缺省 1，
    ///   既有调用零改动；0 = 消除原声）——导出与预览同源；
    /// - 成功（`onSuccess`）：编辑导出后动作（Q6：`PostExportActions.plan` 纯函数计划 →
    ///   按序执行 reveal → delete）→ 清编辑草稿；完成通知携带 `originalDeleted`。输出现状
    ///   （存在性/字节数）以生产同款 FileManager 现场取数喂 plan（计划面纯函数不做 IO）；
    ///   删除动作的真删结果（delete 缝返回值）即通知载荷——谎报「已删」与「误删」同罪；
    /// - **不**走本入口导出片段——导出后动作会按偏好删原片、且无条件清草稿，见 `renderClip`。
    @discardableResult
    func renderZoom(_ item: RecordingFileMetadata, segments: [ZoomSegment],
                    clips: [EditClip] = [], keyframes: [EditKeyframe] = [],
                    transitions: [Int: EditTransition] = [:],
                    transform: EditTransform = .identity, adjust: EditAdjust = .identity,
                    blendMode: EditBlendMode = .normal,
                    overlays: [EditOverlay] = [],
                    sourceVolume: Double = 1,
                    mediaSources: [EditMediaSource] = [],
                    poolSourceURLs: [String: URL] = [:],
                    options: ExportVideoOptions) async -> URL? {
        await runZoomRender(
            render: { progress in
                // 多源（Phase A-2）：重校验必须携带媒体池——否则带 sourceID 的片段会
                // 被当悬空丢弃，多源导出为空（评审点名的隐患）。
                try await zoomRenderer.render(
                    sourceURL: item.url, segments: ZoomSegment.validate(segments),
                    clips: EditDocument.validate(EditDocument(
                        clips: clips, zoomSegments: [], mediaSources: mediaSources)).clips,
                    keyframes: EditKeyframe.validate(keyframes),
                    transitions: transitions,
                    transform: transform.validated,
                    adjust: adjust.validated,
                    blendMode: blendMode,
                    overlays: overlays,
                    destinationURL: nil, sourceVolume: sourceVolume,
                    mediaSources: mediaSources, poolSourceURLs: poolSourceURLs,
                    options: options, progress: progress)
            },
            onSuccess: { outputURL in
                // Q6 编辑导出后动作（仅本编排挂钩）：偏好**导出完成时刻**读缝（两次导出间
                // 改偏好即时生效）→ 输出现状现场取数（存在性/字节数）→ 纯函数 plan（顺序
                // 钉定 reveal 在前；delete 三重校验：开关开 && 在盘 && 字节 > 0）→ 按序执行
                // → 完成通知携带 originalDeleted（= delete 缝是否真删了原始）。缺动作时
                // 载荷恒 false，不谎报。
                let prefs = postExportPrefs()
                let fm = FileManager.default
                let outputExists = fm.fileExists(atPath: outputURL.path)
                let outputBytes = (try? fm.attributesOfItem(atPath: outputURL.path))
                    .flatMap { $0[.size] as? Int64 } ?? 0
                let actions = PostExportActions.plan(
                    revealEnabled: prefs.reveal, deleteEnabled: prefs.deleteOriginal,
                    outputURL: outputURL, outputExists: outputExists, outputBytes: outputBytes,
                    originalURL: item.url, draftURL: Self.draftURL(for: item.url))
                var originalDeleted = false
                for action in actions {
                    switch action {
                    case .revealInFinder(let url):
                        revealAction(url)
                    case .deleteOriginal(let original, let draft):
                        if deleteOriginalAndDraft(original, draft) {
                            originalDeleted = true
                        }
                    }
                }
                // 导出成功即清编辑草稿（2026-11-21 用户裁定「原文件要么删除，要么保留原样」
                // ——保留分支不得残留 .zoomdraft.json 编辑信息；删除分支已随原文件清过，此处
                // 幂等无害）。清后重开编辑器 = 全新编辑。尽力而为 try?（草稿是便利持久化）。
                try? FileManager.default.removeItem(at: Self.draftURL(for: item.url))
                return originalDeleted
            })
    }

    /// 导出片段（02.png Task 10c 独立入口；编辑器「导出片段」按钮归 Task 14 接线）：**不走**
    /// `renderZoom`——整片导出成功后会执行「导出后动作」（按偏好 reveal 到访达、**删除原片**）
    /// 并**无条件清编辑草稿**；片段导出若借道它，用户开了「导出后删除原片」时源录屏被删、
    /// 没开时正在编辑的草稿也被清，产物还会与整片导出同名互串。编排经 `runZoomRender`
    /// 共用核心（单飞门 / 代际 / 进度 hop / 自动入列 / 通知与 `renderZoom` **同一份**），
    /// 本入口的差异：
    /// - 目标地址 = `OfflineZoomRenderer.clipDestinationURL(for:)`（`<原名>_片段.mp4`，冲突
    ///   惯例），经缝 `destinationURL` 传入渲染器；
    /// - 文档过 `EditDocument.validate` 后取 clips / keyframes / zoomSegments / transform /
    ///   adjust / blendMode 传缝（transitions 恒空——子文档本就无接缝）；
    /// - 成功：refresh（自动入列）+ 完成通知 `originalDeleted: false`；**不**执行导出后动作
    ///   （不 reveal、不删原片）、**不**删草稿；
    /// - 失败：同 `renderZoom` 透传错误通知，返回 nil。
    @discardableResult
    func renderClip(_ item: RecordingFileMetadata, document: EditDocument,
                    poolSourceURLs: [String: URL] = [:],
                    options: ExportVideoOptions) async -> URL? {
        let validated = EditDocument.validate(document)
        return await runZoomRender(
            render: { progress in
                // 多源（Phase A-2）：单片段子文档的来源引用随 mediaSources 一并透传——
                // 池来源片段的重校验不能当悬空丢弃。
                try await zoomRenderer.render(
                    sourceURL: item.url, segments: validated.zoomSegments,
                    clips: validated.clips, keyframes: EditKeyframe.validate(validated.keyframes),
                    transitions: [:], transform: validated.transform, adjust: validated.adjust,
                    blendMode: validated.blendMode,
                    destinationURL: OfflineZoomRenderer.clipDestinationURL(for: item.url),
                    sourceVolume: validated.sourceVolume,
                    mediaSources: validated.mediaSources, poolSourceURLs: poolSourceURLs,
                    options: options, progress: progress)
            },
            onSuccess: { _ in false })
    }
}
