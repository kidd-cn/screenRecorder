import CoreGraphics
import Foundation
import XCTest

@testable import Hummingbird

/// EditOverlay 覆盖轨基建钉测（C-1 Task 1 / Task 3）：模型 validate 收口（时间/rect/opacity
/// 钳制、短元素/退化/非有限丢弃、重复 id 保留先者）、草稿格式兼容（旧稿无 overlays 键整文档
/// 可解码、未知 kind / 坏元素逐项跳过不弃稿）、编辑器模型统一闸（setOverlayTimeRange /
/// removeOverlay / addOverlayForTesting 走 applyOverlayEdit——validate + 撤销栈 + 草稿落盘）、
/// 预览叠层内容矩形映射（aspectFit 信箱/左右黑边对齐视频而非视图）。
/// C-2 Task 1 追加：文本字段（kind/内容/字体/字号/描边/入场）validate 钳制与非有限口径、
/// Codable 兜默认（缺键样式全兜 init 缺省）与全字段恒等回环。
@MainActor
final class OverlayModelTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OverlayModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
    }

    private func makeViewModel() -> RecordingListViewModel {
        RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory),
            durationProvider: { _ in 42.0 })
    }

    private func makeItem(named name: String) -> RecordingFileMetadata {
        RecordingFileMetadata(
            id: directory.appendingPathComponent(name),
            url: directory.appendingPathComponent(name),
            name: name, sizeBytes: 0, createdAt: nil, duration: nil)
    }

    private static func draftURL(for item: RecordingFileMetadata) -> URL {
        RecordingListViewModel.draftURL(for: item.url)
    }

    /// 常用归一化 rect（左上原点）。
    private static let box = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)

    /// 20s 成片（两片段各 10s）+ 可选预置叠层：经草稿落盘 → 编辑器装载（装载面 +
    /// `clipsDocument` 携带面一并钉测——漏带则首个闸编辑必然失配）。
    private func makeLoadedModel(
        overlay: EditOverlay? = nil, named name: String = "录屏_2026-12-18_10-00-00.mp4"
    ) throws -> (vm: RecordingListViewModel, item: RecordingFileMetadata, model: ZoomEditorModel) {
        let vm = makeViewModel()
        let item = makeItem(named: name)
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 10), EditClip(sourceStart: 10, sourceEnd: 20)],
            zoomSegments: [],
            overlays: overlay.map { [$0] } ?? [])
        try vm.saveDraft(document, for: item)
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        return (vm, item, model)
    }

    // MARK: - EditOverlay.validate（模型收口）

    /// 时间钳 [0, duration]（[8,20) @ duration=10 → [8,10)）；rect 分量越界钳 0…1；
    /// width/height ≤ 0 丢弃；opacity 越界钳 0…1；非有限值整元素丢弃。
    func testValidateClampsTimesAndRect() {
        // 时间钳制：成品轴半开 [start, end)，越界端点钳进 [0, duration]
        let time = EditOverlay.validate(
            [EditOverlay(start: 8, end: 20, rect: Self.box)], duration: 10)
        XCTAssertEqual(time.count, 1, "合法元素存活")
        XCTAssertEqual(time[0].start, 8)
        XCTAssertEqual(time[0].end, 10, "end 越界钳 duration")

        let startClamped = EditOverlay.validate(
            [EditOverlay(start: -2, end: 5, rect: Self.box)], duration: 10)
        XCTAssertEqual(startClamped.map(\.start), [0], "start 负值钳 0")

        // rect 分量越界钳 0…1（左上原点归一化）
        let rect = EditOverlay.validate(
            [EditOverlay(start: 0, end: 5, rect: CGRect(x: -0.2, y: 1.5, width: 2.0, height: 0.4))],
            duration: 10)
        XCTAssertEqual(rect.count, 1)
        XCTAssertEqual(rect[0].rect, CGRect(x: 0, y: 1, width: 1, height: 0.4))

        // width/height ≤ 0 → 丢弃
        XCTAssertEqual(
            EditOverlay.validate(
                [EditOverlay(start: 0, end: 5, rect: CGRect(x: 0.1, y: 0.1, width: 0, height: 0.3)),
                 EditOverlay(start: 0, end: 5, rect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: -0.2))],
                duration: 10),
            [], "零宽 / 负高元素丢弃")

        // opacity 越界钳 0…1
        let opacity = EditOverlay.validate(
            [EditOverlay(start: 0, end: 5, rect: Self.box, opacity: 1.7),
             EditOverlay(start: 0, end: 5, rect: Self.box, opacity: -0.5)],
            duration: 10)
        XCTAssertEqual(opacity.map(\.opacity), [1, 0])

        // 非有限值（时间/rect/opacity 任一）整元素丢弃（延续关键帧口径——钳制救不了 NaN）
        XCTAssertEqual(
            EditOverlay.validate(
                [EditOverlay(start: .nan, end: 5, rect: Self.box),
                 EditOverlay(start: 0, end: .infinity, rect: Self.box),
                 EditOverlay(start: 0, end: 5, rect: CGRect(x: .nan, y: 0, width: 0.3, height: 0.3)),
                 EditOverlay(start: 0, end: 5, rect: Self.box, opacity: .nan)],
                duration: 10),
            [])
    }

    /// 时长 < 0.05 丢弃（含钳到 duration 后跨度退化的元素）；重复 id 保留先者；id 不改写。
    func testValidateDropsTooShortAndDedupesIDs() {
        // 锚 0 的区间避开「大数减法」浮点噪声（2.05 − 2 ≈ 0.0499 < 0.05，锚定数据曾误判）
        XCTAssertEqual(
            EditOverlay.validate([EditOverlay(start: 0, end: 0.0499, rect: Self.box)], duration: 10),
            [], "时长 < 0.05 丢弃")
        XCTAssertEqual(
            EditOverlay.validate([EditOverlay(start: 0, end: 0.05, rect: Self.box)], duration: 10).count,
            1, "时长 == 0.05 存活")

        // start 越界钳到 duration → 跨度退化 → 丢弃
        XCTAssertEqual(
            EditOverlay.validate([EditOverlay(start: 11, end: 12, rect: Self.box)], duration: 10),
            [], "钳后退化丢弃")

        // 重复 id 保留先者；id 不改写（UUID 字符串 = 元素身份）
        let first = EditOverlay(id: "dup", start: 0, end: 2, rect: Self.box)
        let second = EditOverlay(id: "dup", start: 4, end: 6, rect: Self.box)
        XCTAssertEqual(EditOverlay.validate([first, second], duration: 10), [first], "重复 id 保留先者")
        XCTAssertEqual(EditOverlay.validate([first], duration: 10)[0].id, "dup", "id 不改写")
    }

    // MARK: - 文本字段（C-2 Task 1：kind/内容/字体/字号/描边/入场）

    /// fontSize/strokeWidth 越界钳 0…1、非有限整元素丢弃（延续既有口径——钳制救不了 NaN）；
    /// text 内容不约束——空文本合法存活（渲染层跳过；剪映允许空文本占位）。
    func testValidateClampsTextFontMetrics() {
        let clamped = EditOverlay.validate(
            [EditOverlay(start: 0, end: 5, rect: Self.box, fontSize: 1.7, strokeWidth: -0.5),
             EditOverlay(start: 0, end: 5, rect: Self.box, fontSize: -0.5, strokeWidth: 1.7)],
            duration: 10)
        XCTAssertEqual(clamped.count, 2)
        XCTAssertEqual(clamped[0].fontSize, 1, "fontSize 越上界钳 1")
        XCTAssertEqual(clamped[0].strokeWidth, 0, "strokeWidth 越下界钳 0")
        XCTAssertEqual(clamped[1].fontSize, 0, "fontSize 越下界钳 0")
        XCTAssertEqual(clamped[1].strokeWidth, 1, "strokeWidth 越上界钳 1")

        XCTAssertEqual(
            EditOverlay.validate(
                [EditOverlay(start: 0, end: 5, rect: Self.box, fontSize: .nan),
                 EditOverlay(start: 0, end: 5, rect: Self.box, strokeWidth: .nan)],
                duration: 10),
            [], "fontSize / strokeWidth 非有限整元素丢弃")

        XCTAssertEqual(
            EditOverlay.validate([EditOverlay(start: 0, end: 5, rect: Self.box, text: "")],
                                 duration: 10).map(\.text),
            [""], "空文本合法存活（模型不拒）")
    }

    /// 手写 JSON kind:"text" 仅含 id/start/end/rect/text → 样式键缺省兜 init 默认
    ///（fontName "system" / fontSize 0.08 / strokeHex "" / strokeWidth 0 / entrance none；
    /// 整文档可解码——Task 2 渲染兜底的前提）。
    func testDecodeTextElementMissingStyleKeysDefaults() throws {
        let json = """
        {"clips":[{"sourceStart":0,"sourceEnd":10}],"zoomSegments":[],
         "overlays":[
           {"id":"t1","kind":"text","start":1,"end":2,
            "rect":[[0.1,0.2],[0.3,0.4]],"text":"你好"}
         ]}
        """
        let document = try JSONDecoder().decode(EditDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document.overlays.count, 1, "kind text 元素整文档可解码")
        let overlay = document.overlays[0]
        XCTAssertEqual(overlay.kind, .text)
        XCTAssertEqual(overlay.text, "你好")
        XCTAssertEqual(overlay.fontName, "system")
        XCTAssertEqual(overlay.fontSize, 0.08)
        XCTAssertEqual(overlay.strokeHex, "")
        XCTAssertEqual(overlay.strokeWidth, 0)
        XCTAssertEqual(overlay.entrance, .none)
    }

    /// 旧 box JSON（C-1 形态，无任何文本键）→ 解码后 kind==.box 且新字段全默认
    ///（与 C-1 元素逐位相等——Review Focus 4：box 渲染路径不变的前提）。
    func testDecodeBoxElementFromOldDraftUnchanged() throws {
        let json = """
        {"clips":[{"sourceStart":0,"sourceEnd":10}],"zoomSegments":[],
         "overlays":[
           {"id":"b1","kind":"box","start":1,"end":2,
            "rect":[[0.1,0.2],[0.3,0.4]],"fillHex":"#FF3B30","opacity":0.5}
         ]}
        """
        let document = try JSONDecoder().decode(EditDocument.self, from: Data(json.utf8))
        XCTAssertEqual(
            document.overlays,
            [EditOverlay(id: "b1", start: 1, end: 2,
                         rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))],
            "C-1 box JSON 解码 == C-1 全默认元素（Equatable 全字段比对）")
    }

    /// 全字段文本元素 encode → decode 恒等（Equatable；六键无条件写出）。
    func testEncodeRoundTripsTextFields() throws {
        let overlay = EditOverlay(
            id: "full", kind: .text, start: 1, end: 2, rect: Self.box,
            fillHex: "#FFD60A", opacity: 0.8, text: "标题",
            fontName: "PingFangSC-Regular", fontSize: 0.2,
            strokeHex: "#000000", strokeWidth: 0.012, entrance: .fade)
        let decoded = try JSONDecoder().decode(
            EditOverlay.self, from: JSONEncoder().encode(overlay))
        XCTAssertEqual(decoded, overlay, "encode → decode 恒等")
    }

    // MARK: - 草稿格式兼容

    /// 旧文档 JSON 无 overlays 键 → 整文档可解码、overlays == []（零迁移）。
    func testDecodeOldDraftWithoutOverlaysKey() throws {
        let json = """
        {"clips":[{"sourceStart":0,"sourceEnd":10}],"zoomSegments":[]}
        """
        let document = try JSONDecoder().decode(EditDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document.overlays, [], "缺键兜默认空数组")
        XCTAssertEqual(document.clips.map(\.sourceEnd), [10], "整文档解码不受影响")
    }

    /// 未知 kind（新版写入、旧版读取）与坏元素 → 逐项跳过、其余保留、文档不抛错（前向兼容）。
    /// （C-2 起 kind "text" 已是合法 case——未知示例换 "sticker"，期望不变。）
    func testDecodeSkipsUnknownKindKeepsRest() throws {
        let json = """
        {"clips":[{"sourceStart":0,"sourceEnd":10}],"zoomSegments":[],
         "overlays":[
           {"id":"future","kind":"sticker","start":1,"end":2,
            "rect":[[0.1,0.2],[0.3,0.4]],"fillHex":"#000000","opacity":0.5},
           {"id":"box1","kind":"box","start":1,"end":2,
            "rect":[[0.1,0.2],[0.3,0.4]],"fillHex":"#FF3B30","opacity":0.5},
           {"id":"broken","kind":"box","start":"oops",
            "rect":[[0.1,0.2],[0.3,0.4]],"opacity":0.5}
         ]}
        """
        let document = try JSONDecoder().decode(EditDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document.overlays.map(\.id), ["box1"], "未知 kind 与坏元素跳过、合法元素保留")
        XCTAssertEqual(document.overlays[0].rect, CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
        XCTAssertEqual(document.overlays[0].kind, .box)
    }

    // MARK: - 模型统一闸（applyOverlayEdit：validate + 撤销栈 + 草稿落盘）

    /// setOverlayTimeRange 闸内 validate + 钳制：越界端点钳到输出时长内；钳后退化
    ///（< 最短时长）的元素被 validate 丢弃；撤销栈 / 草稿落盘随闸生效。
    func testSetOverlayTimeRangeClampsAndValidate() throws {
        let overlay = EditOverlay(id: "o1", start: 2, end: 5, rect: Self.box)
        let (vm, item, model) = try makeLoadedModel(overlay: overlay)
        XCTAssertEqual(model.overlays.map(\.id), ["o1"], "草稿装载面（clipsDocument 携带面钉测）")

        // 越界端点钳到输出时长内（两片段各 10s → 输出时长 20）
        model.setOverlayTimeRange(id: "o1", start: 15, end: 1005)
        XCTAssertEqual(model.overlays.count, 1)
        XCTAssertEqual(model.overlays[0].start, 15)
        XCTAssertEqual(model.overlays[0].end, 20, "end 越界经 validate 钳到输出时长")

        // 整体越界：钳到 [20, 20] 跨度退化 → 元素被 validate 丢弃
        model.setOverlayTimeRange(id: "o1", start: 999, end: 1005)
        XCTAssertEqual(model.overlays, [], "钳后退化元素丢弃")

        // 统一闸纪律：撤销栈 + 草稿落盘
        XCTAssertTrue(model.canUndo, "闸压撤销栈")
        model.undo()
        XCTAssertEqual(model.overlays.map { [$0.start, $0.end] }, [[15, 20]], "撤销回到上一闸态")
        XCTAssertEqual(
            vm.loadDraft(for: item, sourceDuration: 42).overlays.map { [$0.start, $0.end] },
            [[15, 20]], "草稿随闸落盘（loadDraft 再验）")
    }

    /// removeOverlay 顺带清除指向被删元素的选中态；指向未删元素的选中态保留。
    func testRemoveOverlayClearsSelection() throws {
        let (vm, item, model) = try makeLoadedModel()
        let first = EditOverlay(id: "a", start: 1, end: 3, rect: Self.box)
        let second = EditOverlay(id: "b", start: 4, end: 6, rect: Self.box)
        model.addOverlayForTesting(first)
        model.addOverlayForTesting(second)
        XCTAssertEqual(model.overlays.map(\.id), ["a", "b"], "测试缝入口经统一闸落库")

        model.selectedOverlayID = "b"
        model.removeOverlay(id: "a")
        XCTAssertEqual(model.selectedOverlayID, "b", "指向未删元素的选中态保留")
        XCTAssertEqual(model.overlays.map(\.id), ["b"])
        XCTAssertEqual(
            vm.loadDraft(for: item, sourceDuration: 42).overlays.map(\.id), ["b"], "草稿随闸落盘")

        model.removeOverlay(id: "b")
        XCTAssertNil(model.selectedOverlayID, "选中态指向被删元素 → 置 nil")
        XCTAssertEqual(model.overlays, [])
    }

    // MARK: - 时间线叠层车道（C-1 Task 5：选择/删除/拖拽提交模型面）

    /// 车道点击流（模型层，镜像画布 mouseDown/⌫ 的模型侧效果）：selectedOverlayID 置位
    /// → removeOverlay → overlays 空且选择清。
    func testSelectOverlayViaHitThenDelete() throws {
        let (_, _, model) = try makeLoadedModel()
        let overlay = EditOverlay(id: "lane", start: 1, end: 3, rect: Self.box)
        model.addOverlayForTesting(overlay)
        model.selectedOverlayID = "lane" // mouseDown overlayHit 命中
        XCTAssertEqual(model.selectedOverlayID, "lane")
        model.removeOverlay(id: "lane") // ⌫ / 后续删除入口
        XCTAssertEqual(model.overlays, [], "删除后 overlays 空")
        XCTAssertNil(model.selectedOverlayID, "指向被删元素的选中态清除")
    }

    /// 拖拽提交等长性（画布 mouseUp → setOverlayTimeRange）：等长新窗经闸后跨度不变
    ///（整块拖动语义）；越界端点经 validate 钳制不炸。
    func testOverlayDragCommitPreservesLength() throws {
        let overlay = EditOverlay(id: "drag", start: 2, end: 5, rect: Self.box)
        let (_, _, model) = try makeLoadedModel(overlay: overlay)

        // 等长平移 [2,5) → [6,9)：跨度 3 不变
        model.setOverlayTimeRange(id: "drag", start: 6, end: 9)
        XCTAssertEqual(model.overlays.count, 1)
        XCTAssertEqual(model.overlays[0].start, 6, accuracy: 1e-9)
        XCTAssertEqual(model.overlays[0].end, 9, accuracy: 1e-9)
        XCTAssertEqual(model.overlays[0].end - model.overlays[0].start, 3, accuracy: 1e-9,
                       "等长新窗：跨度不变（整块拖动）")

        // 越界拖拽：end 越界钳到输出时长 20（validate 兜底，不炸）
        model.setOverlayTimeRange(id: "drag", start: 18, end: 25)
        XCTAssertEqual(model.overlays[0].start, 18, accuracy: 1e-9)
        XCTAssertEqual(model.overlays[0].end, 20, accuracy: 1e-9, "越界端点经 validate 钳制")
    }

    // MARK: - PreviewOverlayView 内容矩形映射（C-1 Task 3）

    /// 方形视频（100×100）入 2:1 视图（200×100）→ aspectFit 等比 1× 居中：上下铺满、
    /// 左右各 50pt 黑边（pillarbox），内容矩形 {{50, 0}, {100, 100}}——归一化叠层对齐
    /// **视频内容**而非视图矩形（Review Focus 2：resizeAspect 下两者不等）。
    func testOverlayContentRectLetterboxesPillarbox() {
        let rect = PreviewOverlayView.overlayContentRect(
            viewSize: CGSize(width: 200, height: 100),
            videoSize: CGSize(width: 100, height: 100))
        XCTAssertEqual(rect, CGRect(x: 50, y: 0, width: 100, height: 100))
    }

    /// videoSize .zero（无播放条目/尺寸未就绪）→ 回退视图全幅（叠层映射不丢）。
    func testOverlayContentRectFallsBackToViewBounds() {
        let viewSize = CGSize(width: 320, height: 180)
        XCTAssertEqual(
            PreviewOverlayView.overlayContentRect(viewSize: viewSize, videoSize: .zero),
            CGRect(origin: .zero, size: viewSize))
    }

    /// videoSize 宽或高 ≤ 0（含非有限——aspectFit 公式防除零/防 NaN）→ 同零值回退全幅。
    func testOverlayContentRectInvalidVideoSizeIgnores() {
        let viewSize = CGSize(width: 320, height: 180)
        XCTAssertEqual(
            PreviewOverlayView.overlayContentRect(
                viewSize: viewSize, videoSize: CGSize(width: -1, height: 100)),
            CGRect(origin: .zero, size: viewSize), "负宽回退全幅")
        XCTAssertEqual(
            PreviewOverlayView.overlayContentRect(
                viewSize: viewSize, videoSize: CGSize(width: 100, height: 0)),
            CGRect(origin: .zero, size: viewSize), "零高回退全幅")
        XCTAssertEqual(
            PreviewOverlayView.overlayContentRect(
                viewSize: viewSize, videoSize: CGSize(width: CGFloat.infinity, height: 100)),
            CGRect(origin: .zero, size: viewSize), "非有限宽回退全幅")
    }
}
