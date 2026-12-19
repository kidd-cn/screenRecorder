import AVFoundation
import XCTest

@testable import Hummingbird

/// 画面面板模型层钉测（Task 13a）：Y 关键帧写接口加固 / T 写入口合并 / U 行级重置 /
/// V 等比缩放开关 / Z 单轴对齐。全部逻辑在模型层，不碰面板 UI。
/// 装配同 `TransformKeyframeModelTests`（真实影片夹具，4s——播放头落点 1/2/3s 需在成片时长内）。
@MainActor
final class InspectorPanelModelTests: XCTestCase {
    private func makeModel() async throws -> (model: ZoomEditorModel, listViewModel: RecordingListViewModel) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InspectorPanel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("画面面板夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()
        return (model, vm)
    }

    /// 草稿修改时间（`loadMediaInfo` 已写过一次草稿 → 非 nil）。
    private func draftModificationDate(of model: ZoomEditorModel) -> Date? {
        let url = RecordingListViewModel.draftURL(for: model.item.url)
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// 与上一次草稿落盘拉开时间戳（保证其后的重写 mtime 严格更晚）。
    private func separateDraftTimestamp() async {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    /// 断言草稿 mtime 严格晚于基准（两者皆须非 nil）。
    private func assertDraftRewritten(after baseline: Date?, of model: ZoomEditorModel, _ message: String,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let now = draftModificationDate(of: model)
        XCTAssertNotNil(now, "草稿存在", file: file, line: line)
        XCTAssertNotNil(baseline, "基准 mtime 非 nil", file: file, line: line)
        guard let now, let baseline else { return }
        XCTAssertGreaterThan(now, baseline, message, file: file, line: line)
    }

    // MARK: Ruling T（写入口合并：一次手势 = 一条撤销 + 一次落盘）

    /// 合并期内连续 3 次改缩放 → undo() 一次回到手势前的值（栈里只有一条）。
    func testCoalescedEditUndoesWholeGestureInOneStep() async throws {
        let (model, _) = try await makeModel()
        model.beginCoalescedEdit()
        model.setTransformValue(.scale, 1.1)
        model.setTransformValue(.scale, 1.2)
        model.setTransformValue(.scale, 1.3)
        model.endCoalescedEdit()
        XCTAssertEqual(model.transform.scale, 1.3, accuracy: 1e-9, "期内每次写都落到模型（预览实时）")
        model.undo()
        XCTAssertEqual(model.transform.scale, 1.0, accuracy: 1e-9, "一次 undo 回到手势前")
        XCTAssertFalse(model.canUndo, "整段手势只压了一条撤销记录")
        model.redo()
        XCTAssertEqual(model.transform.scale, 1.3, accuracy: 1e-9, "redo 回到手势末态")
    }

    /// 合并期内草稿不被重写（mtime 不变、盘上仍是手势前的值），结束后重写一次。
    func testCoalescedEditDefersDraftWriteUntilEnd() async throws {
        let (model, vm) = try await makeModel()
        // 与 loadMediaInfo 的那次落盘拉开时间戳，保证 end 的重写严格更晚
        await separateDraftTimestamp()
        let before = draftModificationDate(of: model)
        XCTAssertNotNil(before, "loadMediaInfo 已写过草稿")

        model.beginCoalescedEdit()
        model.setTransformValue(.scale, 2.0)
        model.setTransformValue(.scale, 2.5)
        XCTAssertEqual(draftModificationDate(of: model), before, "合并期内草稿不被重写")
        XCTAssertEqual(loadDraft(model, vm).transform.scale, 1.0, accuracy: 1e-9, "盘上仍是手势前的值")

        model.endCoalescedEdit()
        assertDraftRewritten(after: before, of: model, "结束后草稿被重写一次")
        XCTAssertEqual(loadDraft(model, vm).transform.scale, 2.5, accuracy: 1e-9, "盘上是手势末态")
    }

    /// 合并期内的无变化编辑：不压栈、也不算「期内已有变化」——其后的首次真变化仍按首次压栈。
    func testCoalescedNoOpBeforeFirstRealChangeStillPushesOnce() async throws {
        let (model, _) = try await makeModel()
        model.beginCoalescedEdit()
        model.setTransformValue(.scale, 1.0) // 无变化（Task 10a 直接返回）
        model.setTransformValue(.scale, 1.5) // 首次真变化 → 压栈
        model.setTransformValue(.scale, 1.5) // 无变化
        model.endCoalescedEdit()
        XCTAssertTrue(model.canUndo)
        model.undo()
        XCTAssertEqual(model.transform.scale, 1.0, accuracy: 1e-9)
        XCTAssertFalse(model.canUndo, "恰一条：无变化编辑没压栈、也没抢走「首次」名额")
    }

    /// 整个合并期只有无变化编辑 → end 什么都不做：不存草稿（mtime 不变）、不压栈。
    func testCoalescedSessionWithoutChangesDoesNothing() async throws {
        let (model, _) = try await makeModel()
        await separateDraftTimestamp()
        let before = draftModificationDate(of: model)
        XCTAssertNotNil(before)
        model.beginCoalescedEdit()
        model.setTransformValue(.scale, 1.0)
        model.setTransformValue(.offsetX, 0)
        model.endCoalescedEdit()
        XCTAssertEqual(draftModificationDate(of: model), before, "无变化 → 结束时不存草稿")
        XCTAssertFalse(model.canUndo, "无变化 → 不压栈")
    }

    /// 未合并时逐次压栈（现状不变）。
    func testUncoalescedEditsPushUndoPerEdit() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 1.1)
        model.setTransformValue(.scale, 1.2)
        model.setTransformValue(.scale, 1.3)
        model.undo()
        XCTAssertEqual(model.transform.scale, 1.2, accuracy: 1e-9)
        model.undo()
        XCTAssertEqual(model.transform.scale, 1.1, accuracy: 1e-9)
        model.undo()
        XCTAssertEqual(model.transform.scale, 1.0, accuracy: 1e-9)
        XCTAssertFalse(model.canUndo)
    }

    /// 嵌套（begin 两次 end 两次）：口径为计数——最外层 end 才收口；内层 end 不存草稿、
    /// 内层 end 之后到外层 end 之间的编辑仍并入同一手势。
    func testNestedCoalescedEditClosesAtOutermostEnd() async throws {
        let (model, vm) = try await makeModel()
        await separateDraftTimestamp()
        let before = draftModificationDate(of: model)
        XCTAssertNotNil(before)
        model.beginCoalescedEdit()
        model.beginCoalescedEdit()
        model.setTransformValue(.scale, 1.5)
        model.endCoalescedEdit() // 内层：仍在合并期
        XCTAssertEqual(draftModificationDate(of: model), before, "内层 end 不收口、不存草稿")
        XCTAssertEqual(loadDraft(model, vm).transform.scale, 1.0, accuracy: 1e-9)
        model.setTransformValue(.scale, 1.8)
        model.endCoalescedEdit() // 外层：收口
        assertDraftRewritten(after: before, of: model, "外层 end 收口存草稿")
        XCTAssertEqual(loadDraft(model, vm).transform.scale, 1.8, accuracy: 1e-9)
        model.undo()
        XCTAssertEqual(model.transform.scale, 1.0, accuracy: 1e-9, "两次编辑同属一条撤销记录")
        XCTAssertFalse(model.canUndo)
    }

    /// 合并期内手滑 ⌘Z（undo 弹掉本手势唯一那条记录）后继续编辑：标记必须复位，
    /// 否则其后编辑因「期内已变化」不再压栈（不可撤销）、且 undo 残留的 redo 不会被清
    ///（事后 redo 会跳走新状态）。修法：undo / redo 里复位合并期标记，撤销语义本身不动。
    func testUndoInsideCoalescedEditResetsMarkerSoNextEditIsUndoableAndClearsRedo() async throws {
        let (model, _) = try await makeModel()
        model.beginCoalescedEdit()
        model.setTransformValue(.scale, 1.5) // 期内首次真变化 → 压一条
        XCTAssertTrue(model.canUndo)
        model.undo() // 手势走到一半被撤销
        XCTAssertEqual(model.transform.scale, 1.0, accuracy: 1e-9, "撤销回到手势前")
        XCTAssertTrue(model.canRedo, "撤销留下 redo")

        model.setTransformValue(.scale, 2.0) // 复位后必须重新压栈
        model.endCoalescedEdit()
        XCTAssertFalse(model.canRedo, "新编辑清掉 undo 残留的 redo（不再可能事后跳走新状态）")
        XCTAssertTrue(model.canUndo)
        model.undo()
        XCTAssertEqual(model.transform.scale, 1.0, accuracy: 1e-9,
                       "第二次编辑可被单独撤销（标记没卡在「已变化」，没有漏压栈）")
        XCTAssertFalse(model.canUndo, "恰一条：undo 后新编辑又压了一条")
    }

    /// 未 begin 就 end：不崩、不错位——什么都不做，其后的 begin/end 照常工作。
    func testEndCoalescedEditWithoutBeginIsNoOp() async throws {
        let (model, _) = try await makeModel()
        await separateDraftTimestamp()
        let before = draftModificationDate(of: model)
        XCTAssertNotNil(before)
        model.endCoalescedEdit()
        XCTAssertEqual(draftModificationDate(of: model), before, "多余的 end 不存草稿")
        XCTAssertFalse(model.canUndo)

        model.beginCoalescedEdit()
        model.setTransformValue(.scale, 1.5)
        model.endCoalescedEdit()
        assertDraftRewritten(after: before, of: model, "多余的 end 没有吞掉下一次合并期")
        model.undo()
        XCTAssertEqual(model.transform.scale, 1.0, accuracy: 1e-9)
    }

    private func loadDraft(_ model: ZoomEditorModel, _ vm: RecordingListViewModel) -> EditDocument {
        vm.loadDraft(for: model.item, sourceDuration: 4)
    }

    // MARK: Ruling U（行级重置）

    /// 有关键帧时重置 → 摘掉该属性全部关键帧（全 nil 帧删除）+ 静态值回默认；前后 false / true。
    func testResetTransformPropertyClearsKeyframesAndRestoresDefault() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 1.5) // 静态
        model.seek(to: 1); model.toggleTransformKeyframe(.scale) // 帧 @1 = 1.5
        model.seek(to: 3); model.toggleTransformKeyframe(.scale) // 帧 @3 = 1.5
        XCTAssertEqual(model.transformKeyframeTimes(.scale), [1, 3])
        XCTAssertFalse(model.isTransformPropertyDefault(.scale), "有关键帧 → 非默认")

        model.resetTransformProperty(.scale)
        XCTAssertTrue(model.transformKeyframeTimes(.scale).isEmpty, "关键帧清空")
        XCTAssertTrue(model.keyframes.isEmpty, "帧因此全 nil → 整帧删除")
        XCTAssertEqual(model.transform.scale, 1.0, accuracy: 1e-9, "静态值回默认")
        XCTAssertTrue(model.isTransformPropertyDefault(.scale))
    }

    /// 其它属性的关键帧不受影响：同帧上的音量保留（scale 置 nil）、他属性的帧原样。
    func testResetTransformPropertyKeepsOtherPropertiesKeyframes() async throws {
        let (model, _) = try await makeModel()
        model.addKeyframe(at: 1, volume: 0.5)
        model.seek(to: 1); model.toggleTransformKeyframe(.scale) // 并入 @1：scale + volume
        model.seek(to: 2); model.toggleTransformKeyframe(.offsetX) // @2：offsetX
        model.seek(to: 3); model.toggleTransformKeyframe(.scale) // @3：scale
        XCTAssertEqual(model.keyframes.count, 3)

        model.resetTransformProperty(.scale)
        XCTAssertTrue(model.transformKeyframeTimes(.scale).isEmpty)
        XCTAssertEqual(model.transformKeyframeTimes(.offsetX), [2], "他属性关键帧不受影响")
        XCTAssertEqual(model.keyframes.count, 2, "@3 全 nil 删除；@1（volume）、@2（offsetX）留")
        XCTAssertEqual(model.keyframes[0].outputTime, 1, accuracy: 1e-9)
        XCTAssertNil(model.keyframes[0].scale, "@1 只摘 scale")
        XCTAssertEqual(model.keyframes[0].volume ?? 0, 0.5, accuracy: 1e-9, "同帧音量保留")
        XCTAssertEqual(model.keyframes[1].outputTime, 2, accuracy: 1e-9)
        XCTAssertNotNil(model.keyframes[1].offsetX)
    }

    /// 六个变换属性逐一：恒等 → true；静态非默认 → false；重置 → true；静态默认但有关键帧 → false。
    /// scaleY 的默认是 nil（等比）。
    func testIsTransformPropertyDefaultAndResetPerProperty() async throws {
        let (model, _) = try await makeModel()
        let nonDefault: [(EditKeyframe.Property, Double)] = [
            (.scale, 1.5), (.scaleY, 1.2), (.offsetX, 0.1), (.offsetY, -0.2),
            (.rotationDegrees, 15), (.cornerRadius, 0.1),
        ]
        for (property, value) in nonDefault {
            XCTAssertTrue(model.isTransformPropertyDefault(property), "\(property) 恒等为默认")
            model.setTransformValue(property, value)
            XCTAssertFalse(model.isTransformPropertyDefault(property), "\(property) 静态非默认 → false")
            model.resetTransformProperty(property)
            XCTAssertTrue(model.isTransformPropertyDefault(property), "\(property) 重置后 → true")
            // 静态已是默认、但该属性有帧 → 仍非默认；重置摘帧
            model.seek(to: 1)
            model.toggleTransformKeyframe(property)
            XCTAssertFalse(model.isTransformPropertyDefault(property), "\(property) 有关键帧 → false")
            model.resetTransformProperty(property)
            XCTAssertTrue(model.isTransformPropertyDefault(property))
        }
        XCTAssertTrue(model.transform.isIdentity)
        XCTAssertNil(model.transform.scaleY, "scaleY 默认 nil（等比）")
        XCTAssertTrue(model.keyframes.isEmpty)
    }

    /// 已是默认且无关键帧 → 重置是无变化编辑：不压栈。
    func testResetTransformPropertyWhenAlreadyDefaultIsNoOp() async throws {
        let (model, _) = try await makeModel()
        model.resetTransformProperty(.scale)
        XCTAssertFalse(model.canUndo, "无变化不压栈")
    }

    // MARK: Ruling V（等比缩放开关）

    /// 等比下关 → scaleY = 播放头处**生效** scale（插值，非静态）且画面不变；再开 → scaleY nil。
    func testProportionalScaleOffWritesEffectiveScaleAndKeepsPicture() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 1.5) // 静态 1.5
        model.seek(to: 1); model.toggleTransformKeyframe(.scale)
        model.setTransformValue(.scale, 1.0) // 帧 @1 = 1.0
        model.seek(to: 3); model.setTransformValue(.scale, 3.0) // 帧间 → 落帧 @3 = 3.0
        model.seek(to: 2) // @2 插值 = 2.0
        XCTAssertTrue(model.isProportionalScale)
        let before = model.effectiveTransform(atOutputTime: 2)
        XCTAssertEqual(before.scale, 2.0, accuracy: 1e-9)

        model.setProportionalScale(false)
        XCTAssertEqual(model.transform.scaleY ?? 0, 2.0, accuracy: 1e-9, "scaleY = 播放头处生效 scale")
        XCTAssertNotEqual(model.transform.scaleY ?? 0, model.transform.scale, "不取静态 1.5")
        XCTAssertFalse(model.isProportionalScale)
        // 画面不变：nil scaleY 在渲染侧解析为跟随 scale（OfflineZoomRenderer `scaleY ?? scale`）；
        // 结构体的 scaleY 由 nil → 2.0 本身不等，故比较解析后的纵向缩放及其余字段。
        let after = model.effectiveTransform(atOutputTime: 2)
        XCTAssertEqual(after.scale, before.scale, accuracy: 1e-9)
        XCTAssertEqual(after.scaleY ?? after.scale, before.scaleY ?? before.scale, accuracy: 1e-9, "纵向缩放所见不变")
        XCTAssertEqual(after.offsetX, before.offsetX, accuracy: 1e-9)
        XCTAssertEqual(after.offsetY, before.offsetY, accuracy: 1e-9)
        XCTAssertEqual(after.rotationDegrees, before.rotationDegrees, accuracy: 1e-9)
        XCTAssertEqual(after.cornerRadius, before.cornerRadius, accuracy: 1e-9)
        XCTAssertEqual(after.flipH, before.flipH)

        model.setProportionalScale(true)
        XCTAssertNil(model.transform.scaleY)
        XCTAssertTrue(model.isProportionalScale)
    }

    /// 关时 scaleY 已有值 → 不改动（也不压栈）。
    func testProportionalScaleOffKeepsExistingScaleY() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scaleY, 1.2) // 显式非等比（静态）
        XCTAssertFalse(model.isProportionalScale)
        XCTAssertTrue(model.canUndo)
        model.setProportionalScale(false)
        XCTAssertEqual(model.transform.scaleY ?? 0, 1.2, accuracy: 1e-9, "已有值不改动")
        model.undo()
        XCTAssertNil(model.transform.scaleY, "只有 setTransformValue 那一条——setProportionalScale(false) 没压栈")
    }

    /// scaleY 有关键帧 → isProportionalScale == false；开启后关键帧被摘掉。已等比时开启是无变化。
    func testProportionalScaleOnRemovesScaleYKeyframes() async throws {
        let (model, _) = try await makeModel()
        XCTAssertTrue(model.isProportionalScale)
        model.setProportionalScale(true)
        XCTAssertFalse(model.canUndo, "已等比 → 无变化不压栈")

        model.seek(to: 1); model.toggleTransformKeyframe(.scaleY) // @1：scaleY = 生效 scale 1.0
        model.seek(to: 3); model.toggleTransformKeyframe(.scaleY)
        XCTAssertEqual(model.transformKeyframeTimes(.scaleY), [1, 3])
        XCTAssertFalse(model.isProportionalScale, "scaleY 有关键帧 → 非等比（静态 scaleY 仍 nil）")
        XCTAssertNil(model.transform.scaleY)

        model.setProportionalScale(true)
        XCTAssertTrue(model.transformKeyframeTimes(.scaleY).isEmpty, "scaleY 关键帧被摘掉")
        XCTAssertTrue(model.keyframes.isEmpty, "帧因此全 nil → 删除")
        XCTAssertNil(model.transform.scaleY)
        XCTAssertTrue(model.isProportionalScale)
    }

    // MARK: Ruling Z（单轴对齐）

    /// 六个方向各自只动一个轴，另一轴保持原值。scale 0.5 → margin 0.25。
    func testAlignTransformMovesOnlyOneAxis() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 0.5)
        let margin = 0.25
        let horizontal: [(InspectorAlignment, Double)] = [
            (.left, -margin), (.centerHorizontally, 0), (.right, margin),
        ]
        for (alignment, expectedX) in horizontal {
            model.setTransformValue(.offsetX, 0.1)
            model.setTransformValue(.offsetY, 0.2)
            model.alignTransform(alignment)
            XCTAssertEqual(model.transform.offsetX, expectedX, accuracy: 1e-9, "\(alignment) 只动 X")
            XCTAssertEqual(model.transform.offsetY, 0.2, accuracy: 1e-9, "\(alignment) 不动 Y")
        }
        let vertical: [(InspectorAlignment, Double)] = [
            (.top, margin), (.centerVertically, 0), (.bottom, -margin),
        ]
        for (alignment, expectedY) in vertical {
            model.setTransformValue(.offsetX, 0.1)
            model.setTransformValue(.offsetY, 0.2)
            model.alignTransform(alignment)
            XCTAssertEqual(model.transform.offsetY, expectedY, accuracy: 1e-9, "\(alignment) 只动 Y")
            XCTAssertEqual(model.transform.offsetX, 0.1, accuracy: 1e-9, "\(alignment) 不动 X")
        }
    }

    /// margin 取播放头处**生效**缩放，不是静态 `transform.scale`（控制者裁定：影响所见效果的量一律
    /// 取生效值——scale 有关键帧、播放头在帧间时静态值 ≠ 用户所见，按静态算对齐会偏离画面）。
    /// 静态 0.5；scale 帧 @1 = 0.4、@3 = 0.8 → @2 插值 0.6 → margin = (1 − 0.6)/2 = 0.2；
    /// 若按静态 0.5 算则是 0.25。两值都在 1 以下、都不被钳位影响，口径差异可见。
    func testAlignTransformMarginUsesEffectiveScaleAtPlayhead() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 0.5) // 静态 0.5（无帧 → 静态路径）
        model.seek(to: 1); model.toggleTransformKeyframe(.scale) // @1 = 生效 0.5
        model.setTransformValue(.scale, 0.4) // @1 = 0.4
        model.seek(to: 3); model.toggleTransformKeyframe(.scale) // 帧间无帧 → 落帧 @3 = 生效 0.4
        model.setTransformValue(.scale, 0.8) // @3 = 0.8
        XCTAssertEqual(model.transformKeyframeTimes(.scale), [1, 3])
        XCTAssertEqual(model.transform.scale, 0.5, accuracy: 1e-9, "静态仍是 0.5（帧不改写静态）")
        model.seek(to: 2)
        XCTAssertEqual(model.effectiveTransform(atOutputTime: 2).scale, 0.6, accuracy: 1e-9, "@2 插值生效 0.6")

        model.alignTransform(.left)
        XCTAssertEqual(model.transform.offsetX, -0.2, accuracy: 1e-9,
                       "margin 按生效 0.6 算 = 0.2（按静态 0.5 会是 0.25）")
        model.alignTransform(.right)
        XCTAssertEqual(model.transform.offsetX, 0.2, accuracy: 1e-9)
        model.alignTransform(.top)
        XCTAssertEqual(model.transform.offsetY, 0.2, accuracy: 1e-9, "垂直向同一 margin")
        model.alignTransform(.bottom)
        XCTAssertEqual(model.transform.offsetY, -0.2, accuracy: 1e-9)
    }

    /// 顶/底对齐用**生效的纵向缩放**（`scaleY ?? scale`），不是恒取 scale——非等比模式
    /// （scaleY ≠ scale）下按 scale 算上下贴不到边。scale = 1.0、scaleY = 2.0 时：
    /// top → offsetY = (1 − 2.0)/2 = −0.5（方向与数值都按 scaleY），bottom → +0.5；
    /// 横向仍按 scale（= 1.0 → margin 0）。
    func testAlignTransformVerticalUsesScaleYWhenNonProportional() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 1.0)
        model.setTransformValue(.scaleY, 2.0)
        model.setTransformValue(.offsetX, 0.1)

        model.alignTransform(.top)
        XCTAssertEqual(model.transform.offsetY, -0.5, accuracy: 1e-9,
                       "top = (1 − scaleY)/2 = −0.5（不是按 scale=1 得到的 0）")
        XCTAssertEqual(model.transform.offsetX, 0.1, accuracy: 1e-9, "横向不动")

        model.alignTransform(.bottom)
        XCTAssertEqual(model.transform.offsetY, 0.5, accuracy: 1e-9, "bottom = +0.5")

        model.alignTransform(.left)
        XCTAssertEqual(model.transform.offsetX, 0.0, accuracy: 1e-9,
                       "横向仍按 scale=1 → margin 0（不取 scaleY）")
        XCTAssertEqual(model.transform.offsetY, 0.5, accuracy: 1e-9, "纵向不动")
    }

    /// 纵向 margin 同样取播放头处**生效**的 `scaleY`（有 scaleY 关键帧、播放头在帧间时插值）。
    /// scaleY 帧 @1 = 1.0、@3 = 2.0 → @2 插值 1.5 → margin = (1 − 1.5)/2 = −0.25。
    func testAlignTransformVerticalUsesEffectiveScaleYAtPlayhead() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 1.0)
        model.seek(to: 1); model.toggleTransformKeyframe(.scaleY) // @1 = 生效 1.0
        model.seek(to: 3); model.setTransformValue(.scaleY, 2.0) // 落帧 @3 = 2.0
        model.seek(to: 2)
        XCTAssertEqual(model.effectiveTransform(atOutputTime: 2).scaleY ?? 0, 1.5,
                       accuracy: 1e-9, "@2 纵向插值 1.5")

        model.alignTransform(.top)
        XCTAssertEqual(model.transform.offsetY, -0.25, accuracy: 1e-9,
                       "margin 按生效 scaleY 1.5 算 = −0.25")
        model.alignTransform(.bottom)
        XCTAssertEqual(model.transform.offsetY, 0.25, accuracy: 1e-9)
    }

    /// 带符号 margin = `(1 − 生效 scale) / 2`，**不钳位**（控制者裁定：修复既有缺陷——旧
    /// `max(…, 0)` 在 scale ≥ 1 时恒为 0，放大溢出画布时对齐反而无效/回中）。
    /// 内容居中时占 `[(1 − s)/2, (1 + s)/2]`：左缘移到 0 的位移 = `(s − 1)/2`，右缘移到 1 的位移 =
    /// `(1 − s)/2` = margin；故左 → `−margin`、右 → `+margin` 同时覆盖两个区间。
    /// - scale 0.5：margin = +0.25 → 左 −0.25、右 +0.25（与旧口径一致）
    /// - scale 1.5：margin = −0.25 → 左 +0.25、右 −0.25（旧口径给 0 = 回中，错误）
    func testAlignTransformSignedMarginCoversBothScaleRegions() async throws {
        let (model, _) = try await makeModel()
        // 缩小（内容小于画布）：margin 正
        model.setTransformValue(.scale, 0.5)
        model.alignTransform(.left)
        XCTAssertEqual(model.transform.offsetX, -0.25, accuracy: 1e-9, "scale 0.5 左对齐 → −0.25")
        model.alignTransform(.right)
        XCTAssertEqual(model.transform.offsetX, 0.25, accuracy: 1e-9, "scale 0.5 右对齐 → +0.25")
        model.alignTransform(.top)
        XCTAssertEqual(model.transform.offsetY, 0.25, accuracy: 1e-9, "scale 0.5 顶对齐 → +0.25（y 向上）")
        model.alignTransform(.bottom)
        XCTAssertEqual(model.transform.offsetY, -0.25, accuracy: 1e-9, "scale 0.5 底对齐 → −0.25")

        // 放大（内容超出画布）：margin 负——贴边方向与缩小态相反，且不再被钳成 0
        model.setTransformValue(.offsetX, 0)
        model.setTransformValue(.offsetY, 0)
        model.setTransformValue(.scale, 1.5)
        model.alignTransform(.left)
        XCTAssertEqual(model.transform.offsetX, 0.25, accuracy: 1e-9, "scale 1.5 左对齐 → +0.25")
        model.alignTransform(.right)
        XCTAssertEqual(model.transform.offsetX, -0.25, accuracy: 1e-9, "scale 1.5 右对齐 → −0.25")
        model.alignTransform(.top)
        XCTAssertEqual(model.transform.offsetY, -0.25, accuracy: 1e-9, "scale 1.5 顶对齐 → −0.25")
        model.alignTransform(.bottom)
        XCTAssertEqual(model.transform.offsetY, 0.25, accuracy: 1e-9, "scale 1.5 底对齐 → +0.25")
    }

    /// scale = 2.0：margin = −0.5；左 → +0.5、右 → −0.5（旧钳位口径为 0，内容回中）。
    func testAlignTransformWorksWhenScaleDoubled() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 2.0)
        model.setTransformValue(.offsetX, 0.1)
        model.setTransformValue(.offsetY, -0.1)
        model.alignTransform(.left)
        XCTAssertEqual(model.transform.offsetX, 0.5, accuracy: 1e-9)
        XCTAssertEqual(model.transform.offsetY, -0.1, accuracy: 1e-9, "另一轴不动")
        model.alignTransform(.bottom)
        XCTAssertEqual(model.transform.offsetY, 0.5, accuracy: 1e-9, "bottom = −margin = +0.5")
        XCTAssertEqual(model.transform.offsetX, 0.5, accuracy: 1e-9, "另一轴不动")
    }

    /// Q3（快赢批）：scale 4 → 带符号 margin = (1 − 4)/2 = −1.5 → left = +1.5、right = −1.5
    ///（offset 量程 ±1 时代贴边失败——1.5 被钳成 1 饱和；±2 量程下自然合法）。
    func testAlignTransformAtScaleFourUsesFullMargin() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 4.0)
        model.alignTransform(.left)
        XCTAssertEqual(model.transform.offsetX, 1.5, accuracy: 1e-9,
                       "scale 4 左对齐 = −margin = +1.5（±1 量程会饱和成 1）")
        model.alignTransform(.right)
        XCTAssertEqual(model.transform.offsetX, -1.5, accuracy: 1e-9, "scale 4 右对齐 = −1.5")
        model.alignTransform(.top)
        XCTAssertEqual(model.transform.offsetY, -1.5, accuracy: 1e-9, "纵向同一 margin（等比 scale 4）")
        model.alignTransform(.bottom)
        XCTAssertEqual(model.transform.offsetY, 1.5, accuracy: 1e-9)
    }

    /// 偏移已有关键帧且播放头在帧上 → 改的是该帧（不是被关键帧盖住的静态字段）；帧间 → 落新帧。
    func testAlignTransformEditsKeyframeWhenOffsetHasKeyframesAtPlayhead() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 0.5)
        model.seek(to: 1); model.toggleTransformKeyframe(.offsetX) // @1 = 0
        model.seek(to: 3); model.toggleTransformKeyframe(.offsetX) // @3 = 0
        XCTAssertEqual(model.transformKeyframeTimes(.offsetX), [1, 3])

        model.seek(to: 1)
        model.alignTransform(.right)
        XCTAssertEqual(model.transformKeyframeTimes(.offsetX), [1, 3], "播放头在帧上 → 不增帧")
        XCTAssertEqual(model.keyframes.first { $0.outputTime == 1 }?.offsetX ?? 0, 0.25, accuracy: 1e-9,
                       "改的是 @1 那一帧")
        XCTAssertEqual(model.transform.offsetX, 0, accuracy: 1e-9, "静态字段不被改写")
        XCTAssertEqual(model.effectiveTransform(atOutputTime: 1).offsetX, 0.25, accuracy: 1e-9,
                       "播放头处所见 = 对齐后（按钮不是没反应）")

        model.seek(to: 2)
        model.alignTransform(.left)
        XCTAssertEqual(model.transformKeyframeTimes(.offsetX), [1, 2, 3], "帧间 → 落新帧")
        XCTAssertEqual(model.keyframes.first { $0.outputTime == 2 }?.offsetX ?? 0, -0.25, accuracy: 1e-9)
    }

    /// 对齐只动一个轴：另一轴若有关键帧也不受波及。
    func testAlignTransformLeavesOtherAxisKeyframesIntact() async throws {
        let (model, _) = try await makeModel()
        model.setTransformValue(.scale, 0.5)
        model.seek(to: 1); model.toggleTransformKeyframe(.offsetY) // @1：offsetY = 0
        model.alignTransform(.right)
        XCTAssertEqual(model.transformKeyframeTimes(.offsetY), [1], "Y 轴帧原样")
        XCTAssertEqual(model.keyframes.first?.offsetY ?? 0, 0, accuracy: 1e-9)
        XCTAssertEqual(model.transform.offsetX, 0.25, accuracy: 1e-9)
    }

    // MARK: Ruling Z（组件侧：对齐条签名）

    /// 六 case、顺序同 brief；两个「居中」的符号可区分（旧 (0, 0) 口径分不开——Ruling Z 的起因）。
    /// 纯函数钉：`AlignmentButtonRow` 的回调本身是 SwiftUI 视图内部，无法在模型层测试里触达。
    func testInspectorAlignmentCasesAndSymbols() {
        XCTAssertEqual(InspectorAlignment.allCases,
                       [.left, .centerHorizontally, .right, .top, .centerVertically, .bottom])
        let symbols = InspectorAlignment.allCases.map { ZoomInspectorSymbols.alignmentSymbol(for: $0) }
        XCTAssertEqual(Set(symbols).count, 6, "六向符号互不相同（水平居中 ≠ 垂直居中）")
    }

    // MARK: Ruling Y（关键帧写接口加固）

    /// 非有限值入口守卫：NaN 经「并入同刻帧」会让 validate 把整帧丢掉，连带丢掉该帧上的音量。
    func testNonFiniteValueIsIgnoredAndKeepsSameTimeVolumeFrame() async throws {
        let (model, _) = try await makeModel()
        model.addKeyframe(at: 0, volume: 0.5) // 播放头 @0
        model.toggleTransformKeyframe(.scale) // 并入同刻帧：scale 1.0 + volume 0.5
        XCTAssertEqual(model.keyframes.count, 1)
        let before = model.clipsDocument

        model.setTransformValue(.scale, .nan)
        XCTAssertEqual(model.keyframes.count, 1, "同刻帧未被 validate 丢掉")
        guard let frame = model.keyframes.first else { return }
        XCTAssertEqual(model.clipsDocument, before, "NaN 不改文档（落帧路径）")
        XCTAssertEqual(frame.volume ?? 0, 0.5, accuracy: 1e-9, "同刻已有的音量帧还在")
        XCTAssertEqual(frame.scale ?? 0, 1.0, accuracy: 1e-9, "帧上 scale 原值不动")
        // 非有限值不压栈：一次 undo 回到的是 toggle 之前（scale 帧尚无、volume 帧已在），
        // 而不是停在原地——若 NaN 压了栈，undo 只会回到 == before 的现状。
        model.undo()
        XCTAssertNotEqual(model.clipsDocument, before, "undo 越过了 NaN 之前的那条记录")
        XCTAssertEqual(model.keyframes.first?.scale, nil, "回到 toggle 之前：帧上无 scale")
        XCTAssertEqual(model.keyframes.first?.volume ?? 0, 0.5, accuracy: 1e-9, "volume 帧仍在")

        // 静态路径（该属性现已无帧）同样拒收 ±∞：不写静态字段、不算一次编辑（redo 未清）
        XCTAssertEqual(model.transform.scale, 1.0, accuracy: 1e-9)
        XCTAssertTrue(model.canRedo)
        model.setTransformValue(.scale, .infinity)
        model.setTransformValue(.scale, -.infinity)
        XCTAssertEqual(model.transform.scale, 1.0, accuracy: 1e-9, "±∞ 不写静态字段")
        XCTAssertTrue(model.canRedo, "±∞ 未被当作编辑")
    }

    /// keyframeKeyPaths 表完整性的行为钉（表与断言皆私有、无法直接单测）：六个变换属性都必须能经
    /// 「落帧」路径写到帧上——漏配 keyPath 的属性会静默无操作。每轮只留一帧，轮末删掉。
    func testEveryTransformPropertyWritesThroughKeyframePath() async throws {

        let (model, _) = try await makeModel()
        let cases: [(EditKeyframe.Property, Double)] = [
            (.scale, 1.5), (.scaleY, 1.2), (.offsetX, 0.1), (.offsetY, -0.2),
            (.rotationDegrees, 15), (.cornerRadius, 0.1),
        ]
        for (property, value) in cases {
            model.seek(to: 1)
            model.toggleTransformKeyframe(property) // 先落一帧 → 该属性进入「已有关键帧」
            model.setTransformValue(property, value)
            // nil → NaN：accuracy 比较恒假，等价于「必须写上了」
            XCTAssertEqual(model.keyframes.first?.value(of: property) ?? .nan, value, accuracy: 1e-9,
                           "\(property) 经 keyPath 写入帧")
            XCTAssertEqual(model.keyframes.count, 1)
            model.removeKeyframe(at: 0)
        }
    }

    // MARK: 播放时钟 × seek（Task 15 评审 Important 1：合成窗内 seek 不被旧时钟覆盖）

    /// 构造「[0,2) + 倒放 [2,4)」文档并把播放头停在倒放窗中间（3s）。
    @MainActor
    private func makeReversedPlaybackModel() async throws -> ZoomEditorModel {
        let (model, _) = try await makeModel()
        model.seek(to: 2)
        model.splitAtPlayhead()
        model.seek(to: 3)
        model.toggleReversedAtPlayhead()
        XCTAssertEqual(model.clips.count, 2)
        XCTAssertTrue(model.clips[1].reversed)
        XCTAssertEqual(model.playhead, 3, accuracy: 1e-9)
        return model
    }

    /// 播放中（已进入倒放合成窗）拖到窗内另一处：播放头必须从落点续推，不能被旧墙钟
    /// 锚点（3s）覆盖回去。旧实现不做复位 → tick 会把落点覆盖成 anchor 附近。
    @MainActor
    func testSeekInsideSynthWindowIsNotOverwrittenByClock() async throws {
        let model = try await makeReversedPlaybackModel()
        model.togglePlay() // 从窗内起播 → 合成时钟接管、播放器暂停
        XCTAssertTrue(model.isPlaying)
        model.seek(to: 3.5) // 仍在倒放窗内
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertGreaterThan(model.playhead, 3.3, "应从新落点 3.5 续推（旧实现被拉回 ~3.0）")
        XCTAssertLessThan(model.playhead, 3.9)
        XCTAssertTrue(model.isPlaying)
        model.togglePlay()
    }

    /// 播放中从倒放合成窗拖到普通段：必须退出合成状态并恢复播放，播放头不能被旧时钟
    /// 拉回倒放窗。旧实现不复位 → tick 把播放头覆盖成 ≥2 的窗内位置。
    @MainActor
    func testSeekFromSynthWindowToNormalResumesPlayback() async throws {
        let model = try await makeReversedPlaybackModel()
        model.togglePlay()
        XCTAssertTrue(model.isPlaying)
        model.seek(to: 0.5) // 拖回正向段
        XCTAssertTrue(model.isPlaying, "从合成窗拖出后应继续播放")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertLessThan(model.playhead, 1.5, "播放头不应被旧合成时钟拉回倒放窗（≥2）")
        XCTAssertGreaterThanOrEqual(model.playhead, 0.5 - 1e-9)
        model.togglePlay()
    }

    /// 原生传输控件暂停（直接 `player.pause()`，不经过 `endPlayback`）：ticker 连续
    /// **两拍**观察到 `.paused` 才接受暂停并停表（一拍去抖：`play()` 到真正开播之间可能
    /// 偶发一拍 `.paused`），且**不得**把 `player.rate` 写回非 0（那会重新起播）。
    /// 手动调 `playbackTick()`（内部测试缝）而不是靠 Timer/0.25s 观察器赛跑。
    @MainActor
    func testNativePauseIsAcceptedAfterTwoTicksAndRateNotRewritten() async throws {
        let (model, _) = try await makeModel()
        model.togglePlay()
        XCTAssertTrue(model.isPlaying)
        // 让播放器真正进入 playing。起播瞬间观察器可能把 `.waitingToPlayAtSpecifiedRate`
        // 误记为暂停（既有 0.25s 观察器语义）——若模型已认为停播则重新起播，建立
        // 「模型在播 + 播放器在播」的测试前提。
        try await Task.sleep(for: .milliseconds(120))
        if !model.isPlaying { model.togglePlay() }
        XCTAssertTrue(model.isPlaying, "暂停前模型仍在播")
        XCTAssertGreaterThan(model.player.rate, 0, "播放器确实在播（rate > 0）")
        model.player.pause() // 模拟 AVPlayerView 悬浮控件暂停
        XCTAssertEqual(model.player.rate, 0, accuracy: 1e-9, "原生暂停后 rate = 0")
        // `timeControlStatus` 的 `.paused` 转换是异步的（rate 已 0 但状态可能仍 playing）：
        // 等它落定；生产 30Hz timer 在此期间也可能贡献一拍去抖计数，故只断言最终效果。
        var pausedObserved = false
        for _ in 0..<100 {
            if model.player.timeControlStatus == .paused { pausedObserved = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(pausedObserved, "播放器进入 paused")
        // 连续拍（timer 与手动拍共同）观察到 .paused → 接受暂停、停表；允许起播 seek
        // 尚未落定时先有几拍早退（pending 闸），最多等 ~2s。
        for _ in 0..<200 {
            model.playbackTick()
            if !model.isPlaying { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isPlaying, "连续两拍 .paused 接受原生暂停（不依赖 0.25s 观察器）")
        XCTAssertEqual(model.player.rate, 0, accuracy: 1e-9,
                       "ticker 不得把已暂停播放器的 rate 写回（否则暂停被抢回）")
    }

    /// 控制者复跑复现的根因（确定性钉）：模型自己的 seek 还在飞时，播放器可能短暂
    /// `.paused`——ticker 不得把它当成用户原生暂停。此处先在暂停态发起模型 seek
    /// （`pendingSeekSource` 同步置位、完成回调异步），随后同一轮同步连拍两拍：
    /// 有 pending 前置 → 两拍均早退、`isPlaying` 保持；移除前置则两拍 `.paused`
    /// 触发去抖接受、`isPlaying` 被错误置 false。pending 落定后仍必须能接受原生暂停。
    @MainActor
    func testModelSeekInFlightIsNotMistakenForNativePause() async throws {
        let (model, _) = try await makeModel()
        model.togglePlay()
        defer { if model.isPlaying { model.togglePlay() } }
        var started = false
        for _ in 0..<200 {
            if model.player.timeControlStatus != .paused || model.player.rate > 0 {
                started = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(started, "播放器开播")
        model.player.pause() // 原生暂停
        var pausedObserved = false
        for _ in 0..<100 {
            if model.player.timeControlStatus == .paused { pausedObserved = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(pausedObserved)
        XCTAssertTrue(model.isPlaying, "模型尚未接受暂停（ticker 尚未连拍）")

        model.seek(to: 0.5) // 模型 seek：pendingSeekSource 同步置位，播放器仍 paused
        model.playbackTick() // 同一轮同步两拍：seek 在飞时都不得计原生暂停
        model.playbackTick()
        XCTAssertTrue(model.isPlaying, "seek 在飞期间的 .paused 不得被当成原生暂停（否则按播放会自己停）")

        // pending 落定后，原生暂停仍应在连续拍内被接受（证明不是永远不停）。
        var accepted = false
        for _ in 0..<200 {
            model.playbackTick()
            if !model.isPlaying { accepted = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(accepted, "seek 落定后仍接受原生暂停")
    }

    // MARK: 合成窗播放端到端（评审 I4：真实 AVPlayer + 手动 ticker 接线）

    /// 构造 `[normal [0,1), frozen@1 0.5s, reversed [1,2), normal [2,4)]`（4s 夹具）：
    /// 定格窗输出 [1,1.5)、倒放窗 [1.5,2.5) 相邻，尾随普通段 [2.5,4.5)。
    @MainActor
    private func makeAdjacentSynthPlaybackModel() async throws -> ZoomEditorModel {
        let (model, _) = try await makeModel()
        model.seek(to: 1)
        model.freezeAtPlayhead(duration: 0.5) // [0,1) + frozen@1(0.5) + [1,4)
        model.seek(to: 2.5)                  // 源 2 的输出位置（定格窗尾 1.5 + 1）
        model.splitAtPlayhead()              // [0,1) + frozen + [1,2) + [2,4)
        model.seek(to: 1.6)                  // 落在源 [1,2) 段
        model.selectedClipIndex = nil        // 清掉 freeze 留下的选中（否则目标错位）
        model.toggleReversedAtPlayhead()     // 该段倒放
        let document = model.clipsDocument
        XCTAssertEqual(document.clips.count, 4)
        XCTAssertEqual(document.clips[1].frozenDuration, 0.5)
        XCTAssertTrue(document.clips[2].reversed, "夹具：定格窗后紧邻倒放窗")
        XCTAssertEqual(document.clips[2].sourceStart, 1, accuracy: 1e-9)
        XCTAssertEqual(document.clips[2].sourceEnd, 2, accuracy: 1e-9)
        return model
    }

    /// 端到端 ticker：连续播放**进入**合成窗首 → 窗内推进 → 相邻合成窗直接切换 →
    /// 窗尾**退出并恢复播放**。全部经真实 AVPlayer + `playbackTick()`（Timer 亦在跑，
    /// 手动拍只是确定性的额外一拍），钉住 Task 15 最复杂运行时路径的接线。
    /// 去脆（快赢批 round 2，控制者复跑打回）：两处时序脆弱。
    /// ① 窗内推进段曾用「固定睡 150ms + 断言 playhead < 1.5」的绝对上界——负载下睡眠
    ///    超时 >0.35s 时 30Hz 墙钟已把播放头推出窗外，断言必红。改为**推进性轮询**：
    ///    紧跟进入先拍一拍钉「窗首锚点生效且仍在窗内」，随后逐拍轮询到退出（>1.5+ε），
    ///    每拍断言单调不减（墙钟推进语义）并要求观察到窗内渐进推进（严格离开窗首、
    ///    未到窗尾）——负载下只会「晚一点退出」。
    /// ② 窗尾退出检测曾逐拍喂手动 tick——恢复落定窗（seek 落定 → 传输重启）的 `.paused`
    ///    瞬态会被两拍去抖当成用户暂停，模型亲手掐死自己的恢复（详见退出段注释）。
    ///    改纯观察，节拍与生产一致。
    @MainActor
    func testTickerEntersAdvancesSwitchesAndExitsSynthWindows() async throws {
        let model = try await makeAdjacentSynthPlaybackModel()
        let document = model.clipsDocument
        model.seek(to: 0.8)
        model.togglePlay()
        defer { if model.isPlaying { model.togglePlay() } }
        // 先等播放器真正开播再手动拍 tick（起播瞬态的 `.paused` 不应被手动拍加速计数）。
        var playerStarted = false
        for _ in 0..<200 {
            if model.player.timeControlStatus != .paused || model.player.rate > 0 {
                playerStarted = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(playerStarted, "播放器开播")
        XCTAssertTrue(model.isPlaying, "起播后模型仍在播")

        // 进入：轮询 tick 直至播放头落在定格窗内（进入时被钉到窗首 1.0）
        var entered = false
        for _ in 0..<250 {
            model.playbackTick()
            if SynthPlaybackClock.window(containing: model.playhead, document: document) != nil {
                entered = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(entered, "连续播放应穿越进入定格合成窗")
        XCTAssertTrue(model.isPlaying, "合成窗内播放继续（虚拟时钟）")
        XCTAssertEqual(model.playhead, 1.0, accuracy: 0.05, "从窗首进入（不是映射跳变后的窗尾）")

        // 推进（去脆 round 2）：紧跟进入先拍一拍——墙钟虚拟时钟从**窗首锚点**起推
        //（播放器已暂停，不靠它推进），此刻仍在窗内（紧跟进入的两拍之间不依赖睡眠时长）。
        model.playbackTick()
        XCTAssertGreaterThan(model.playhead, 1.0, "窗首锚点生效：播放头离开 1.0（虚拟时钟起推）")
        XCTAssertLessThanOrEqual(model.playhead, 1.5 + 1e-6, "紧跟进入仍在定格窗内")

        // 随后轮询到退出定格窗（> 1.5 + ε）：每拍断言播放头单调不减（墙钟推进语义——
        // 不回退），且未退出前不越过窗尾上界（此刻仍在窗内不依赖睡眠时长）；并要求
        // 至少一拍观察到**窗内渐进推进**（严格离开窗首、未到窗尾）——变异「窗内推进
        // 去掉（退出立即触发）」→ 该断言红（播放头直接 1.0 → 窗尾，无窗内观测）。
        var previousInWindow = model.playhead
        var observedInWindowAdvance = false
        var exitedFrozen = false
        for _ in 0..<300 {
            model.playbackTick()
            let current = model.playhead
            XCTAssertGreaterThanOrEqual(current, previousInWindow - 1e-9,
                                        "合成窗内播放头单调不减（墙钟推进语义）")
            if current > 1.5 + 1e-6 {
                exitedFrozen = true
                break
            }
            XCTAssertLessThanOrEqual(current, 1.5 + 1e-6, "未退出定格窗前不越过窗尾")
            if current > 1.0 + 0.01, current < 1.5 - 0.01 {
                observedInWindowAdvance = true
            }
            previousInWindow = current
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(exitedFrozen, "定格窗应由虚拟墙钟推进到退出（轮询到 > 1.5 + ε）")
        XCTAssertTrue(observedInWindowAdvance, "窗内观察到渐进推进（不是立即跳到窗尾）")

        // 相邻合成窗直接切换：越过定格窗尾 → 播放头进入紧邻的倒放窗（[1.5,2.5)）且仍在播
        var switched = false
        for _ in 0..<250 {
            model.playbackTick()
            if let window = SynthPlaybackClock.window(containing: model.playhead, document: document),
               window.reversed {
                switched = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(switched, "定格窗尾应直接切到相邻倒放窗")
        XCTAssertTrue(model.isPlaying, "相邻合成窗切换期间播放不断")
        XCTAssertGreaterThanOrEqual(model.playhead, 1.5 - 1e-6)
        XCTAssertLessThan(model.playhead, 2.5)

        // 窗尾退出并恢复播放：倒放窗 [1.5,2.5) 结束后进入普通尾段，播放头不退回窗内。
        // 去脆（round 2 深挖，控制者复跑打回 + 本机 6 连跑 2 红）：退出→恢复的落定窗里
        // 播放器有几十毫秒的 `.paused` 瞬态（恢复 seek 落定 → 传输重启），ticker 的原生
        // 暂停两拍去抖（≈66ms，见 testNativePauseIsAcceptedAfterTwoTicks 注释）在测试
        // **额外手动拍**（20ms 轮询）密集喂入时会把模型自己主动的恢复误判成用户暂停——
        // 实测失败态 isPlaying=false 而 timeControlStatus == .playing（传输明明已重启）。
        // 退出检测改**纯观察**（不喂手动拍）：退出由、节拍与生产完全一致（30Hz Timer
        // 独走），恢复与去抖的赛跑不再被测试放大；语义（退出 → 恢复播放 → 播放头不回
        // 窗）照旧钉住。
        var exited = false
        for _ in 0..<300 {
            if SynthPlaybackClock.window(containing: model.playhead, document: document) == nil,
               model.playhead >= 2.5 - 1e-6 {
                exited = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(exited, "倒放窗尾应退出到普通段（30Hz Timer 独走驱动）")
        XCTAssertTrue(model.isPlaying, "退出合成窗后恢复播放")
        XCTAssertGreaterThanOrEqual(model.playhead, 2.5 - 1e-6, "恢复闸/钳制：播放头不退回倒放窗")
    }

    /// 端到端 ticker：播放器**原生控件拖动**（不经过模型 seek → 无 pending 跟踪）跨过合成窗
    /// 时必须按 seek 处理，不得被判定为「穿越」而强行回窗首重播（评审 I4 接线；
    /// 变异：删掉未跟踪跳变分支的 `entrySuppressed = true` → 本测试变红）。
    @MainActor
    func testTickerTreatsNativeDragAcrossSynthWindowAsSeek() async throws {
        let (model, _) = try await makeModel()
        model.seek(to: 1)
        model.freezeAtPlayhead(duration: 0.5) // [0,1) + frozen@1(0.5) + [1,4)
        let document = model.clipsDocument
        XCTAssertEqual(document.clips[1].frozenDuration, 0.5)
        model.seek(to: 0.5)
        // 等模型 seek 落定（当前源位置到 0.5）——固定睡眠随机器负载漂移（控制者复跑打回）。
        var seekLanded = false
        for _ in 0..<200 {
            if abs(model.player.currentTime().seconds - 0.5) < 0.1 { seekLanded = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(seekLanded, "起播前 seek 已落定（pending 闸解除）")
        model.togglePlay()
        defer { if model.isPlaying { model.togglePlay() } }
        // 起播可能在 seek 在飞/播放器尚未开播时短暂 `.paused`——轮询到真正开始播放
        // （最多 ~2s），不要用固定睡眠。
        var started = false
        for _ in 0..<200 {
            if model.player.timeControlStatus != .paused || model.player.rate > 0 {
                started = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(started, "播放器真正开播（非 paused / rate > 0）")
        XCTAssertTrue(model.isPlaying, "起播后模型仍在播（seek 在飞不得被当成原生暂停）")
        // 起播 seek 落定后 tick 才会写 lastPlaybackSourceTime（pending 期间早退）。轮询到
        // 播放头真正开始推进，确保「原生拖动」有上一拍源时间基准（否则跳变判定不成立）。
        var advancing = false
        for _ in 0..<200 {
            model.playbackTick()
            if model.playhead > 0.5 + 0.02 { advancing = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(advancing, "播放头已开始推进（lastPlaybackSourceTime 已建立）")

        // 先等播放头越过定格窗 [1, 1.5)——「合成窗内的原生拖动被忽略」是 Task 15 已记录
        // 的限制，测试不改它，而是确定性地在窗外触发拖动（负载下落点漂进窗内会让
        // window-Nil 断言必红，2026-12-04 08:08 合并复跑即此形态）。
        var pastFrozen = false
        for _ in 0..<200 {
            if model.playhead > 1.6 { pastFrozen = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(pastFrozen, "播放头已越过定格窗（窗外触发原生拖动）")

        // 原生拖动：直接 seek 播放器到源 2.5。此时定格段 [1,1.5) 已占掉成品轴 0.5s，
        // [1,4) 从成品 1.5 起 → 源 2.5 映射到成品 1.5+(2.5−1)=3.0（期望按正确映射；
        // 2026-12-04 曾误写 2.5 导致确定性红）。
        model.player.seek(to: CMTime(seconds: 2.5, preferredTimescale: 600),
                          toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        // 原生 seek 异步落定（期间真实 ticker 也可能跑过——它才是被测对象）；等到位置生效
        // 后再补一拍确定性 tick。
        var landed = false
        for _ in 0..<100 {
            if abs(model.player.currentTime().seconds - 2.5) < 0.1 { landed = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(landed, "原生拖动已生效（模型未跟踪）")
        model.playbackTick() // 确定性「拖动后下一拍」

        XCTAssertTrue(model.isPlaying, "拖动不应被当成暂停")
        XCTAssertNil(SynthPlaybackClock.window(containing: model.playhead, document: document),
                     "未跟踪跳变不得被误判为穿越合成窗")
        // 跟随拖动落点（成品 3.0 ± 播放漂移）；变异（判穿越回窗首 1.0）时此断言与精度断言同红。
        XCTAssertEqual(model.playhead, 3.0, accuracy: 0.15, "播放头跟随拖动落点（不回窗首 1.0）")
        XCTAssertGreaterThan(model.playhead, 1.6, "不落在合成窗窗首")
    }

    // MARK: 合成窗内与暂停态的原生拖动生效（快赢批 Task 5）

    /// Step 1：反向映射穿过定格占位轴。文档 [0,1) + 定格[1,1.5) + [1,4)：
    /// 源 2.5 → 输出 3.0（定格占 0.5 的既有口径——`outputCursor` 累加
    /// `displayDuration`，定格段本身不认领源时间）；源超出全部片段 → nil；
    /// 与 `sourceTime(forOutputTime:)` 互逆。
    func testOutputTimeForSourceTimeWithFreeze() {
        let document = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5),
            EditClip(sourceStart: 1, sourceEnd: 4),
        ], zoomSegments: [])
        XCTAssertEqual(try XCTUnwrap(document.outputTime(forSourceTime: 2.5)), 3.0,
                       accuracy: 1e-9, "源 2.5 落定格占位后的第三段 → 输出 3.0")
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 3.0)), 2.5,
                       accuracy: 1e-9, "逆映射互逆：成品 3.0 → 源 2.5")
        XCTAssertNil(document.outputTime(forSourceTime: 11), "源超出全部片段 → nil")
    }

    /// Step 2：合成窗**内**的原生拖动生效（此前被静默忽略——窗内 ticker 只按墙钟推进，
    /// 不读播放器位置）。窗内直接 seek 播放器到源 2.5（映射成品 3.0，避开窗口边界
    /// 1.5 ±0.1s），推进性轮询断言播放头在拖动落定后**短时间内**同步到映射值 ±0.05
    ///（时间上界区分新旧路径：旧路径窗照常走完 0.5s + 播 1.5s 才自然路过 3.0——
    /// 也会「路过」映射值，必须用时间界把它排除），且窗照常退出后继续播。
    @MainActor
    func testNativeDragInsideSynthWindowSeeksToMappedOutput() async throws {
        let model = try await makeAdjacentSynthPlaybackModel()
        let document = model.clipsDocument
        model.seek(to: 0.5)
        var seekLanded = false
        for _ in 0..<200 {
            if abs(model.player.currentTime().seconds - 0.5) < 0.1 { seekLanded = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(seekLanded, "起播前 seek 已落定")
        model.togglePlay()
        defer { if model.isPlaying { model.togglePlay() } }
        var started = false
        for _ in 0..<200 {
            if model.player.timeControlStatus != .paused || model.player.rate > 0 {
                started = true; break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(started, "播放器真正开播")
        // 轮询 tick 至进入定格窗 [1,1.5)（窗内：播放器暂停、墙钟虚拟推进）。
        var entered = false
        for _ in 0..<250 {
            model.playbackTick()
            if let window = SynthPlaybackClock.window(containing: model.playhead, document: document),
               !window.reversed {
                entered = true; break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(entered, "连续播放应进入定格合成窗")
        XCTAssertTrue(model.isPlaying, "合成窗内播放继续")

        // 原生拖动：窗内直接 seek 播放器到源 2.5（定格窗被钉在源 1.0——跳变即拖动）。
        model.player.seek(to: CMTime(seconds: 2.5, preferredTimescale: 600),
                          toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        var landed = false
        for _ in 0..<100 {
            if abs(model.player.currentTime().seconds - 2.5) < 0.1 { landed = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(landed, "原生拖动已生效（模型未跟踪）")
        // 推进性轮询（每拍手动 tick 驱动漂移检测）：拖动落定后 0.6s 内同步到映射值。
        // 手动拍与 30Hz 生产 ticker 并行——落定后一到两拍内必须落位。
        var synced = false
        let syncDeadline = Date().addingTimeInterval(0.6)
        while Date() < syncDeadline {
            if abs(model.playhead - 3.0) <= 0.05 { synced = true; break }
            model.playbackTick()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(synced, "窗内原生拖动应按映射立即 seek 到成品 3.0（不是等窗自然走完后路过）")
        XCTAssertNil(SynthPlaybackClock.window(containing: model.playhead, document: document),
                     "播放头已离开定格窗（拖出窗语义）")
        // 拖动落位后继续播放：seek → play 的起播瞬态（pending seek 落定触发的观察器
        // 回调读到的还是 `.paused`）会写一拍 isPlaying=false——与「播放中拖出合成窗」
        // 既有路径同款瞬态，0.25s 观察器在传输真正起播后自愈。推进性轮询到播放头
        // 越过 3.0 且 isPlaying 已恢复（不落固定断言在瞬态上）。
        var advancing = false
        for _ in 0..<300 {
            if model.playhead > 3.05, model.isPlaying { advancing = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(advancing, "拖动落位后继续播放（起播瞬态自愈）")
        XCTAssertTrue(model.isPlaying, "拖动不是暂停（终态仍在播）")
    }

    /// Step 3：合成路径**暂停态**的原生拖动同步播放头（暂停时 30Hz ticker 已停，
    /// 0.25s periodic 观察器是唯一同步点；seek 触发的时间跳变会触发一次观察器回调）。
    /// 暂停态直接改合成播放器时间（±0.5s 处），轮询 playhead 同步到该值 ±0.05；
    /// isPlaying 保持 false（不触发播放）。
    @MainActor
    func testCompositionPausedNativeDragSyncsPlayhead() async throws {
        // 多源首建（两源各 1s → 成品 2s；主源 [0,1) + 池源 [1,2)）。
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InspectorPanel-暂停拖动-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("暂停拖动主源.mp4")
        let poolURL = directory.appendingPathComponent("暂停拖动池源.mp4")
        try await EditorMovieFixture.makeMovie(at: mainURL, seconds: 2)
        try await EditorMovieFixture.makeMovie(at: poolURL, seconds: 2)
        let item = RecordingFileMetadata(
            id: mainURL, url: mainURL, name: mainURL.lastPathComponent,
            sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let pool = EditMediaSource(id: "pool-paused-drag", bookmark: Data(), name: "暂停拖动池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-paused-drag"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-paused-drag": poolURL]), {})
        }
        await model.awaitPreviewBuildForTesting()
        let compositionPlayer = try XCTUnwrap(model.previewCompositionPlayer, "多源文档构建合成播放器")
        defer { model.prepareForClose() }

        // 暂停态落位（不起播）：模型 seek 到 0.5，等播放器落定 + seek 完成回调清掉
        // pendingCompositionSeek（否则拖动的观察器回调会被在飞 pending 闸吞掉）。
        model.seek(to: 0.5)
        var seekLanded = false
        for _ in 0..<200 {
            if abs(compositionPlayer.currentTime().seconds - 0.5) < 0.05 {
                seekLanded = true; break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(seekLanded, "模型 seek 已落定到合成播放器")
        try await Task.sleep(for: .milliseconds(200)) // 完成回调清 pending 的落定余量
        XCTAssertEqual(model.playhead, 0.5, accuracy: 1e-6)
        XCTAssertFalse(model.isPlaying, "夹具：全程暂停态")

        // 原生拖动：暂停态直接改合成播放器时间（0.5 + 0.5 → 1.0；不经模型 seek(to:)）。
        let dragTarget = 1.0
        var lastDragIssue = Date()
        func issueDrag() {
            lastDragIssue = Date()
            compositionPlayer.seek(
                to: CMTime(seconds: dragTarget, preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        }
        issueDrag()
        // 0.25s 观察器周期内推进性轮询；若回调被在飞 pending 吞掉（无后续回调可触发），
        // 每隔 0.4s 重发一次同点拖动（等价用户反复拖到同一处——每次 seek 都触发新回调）。
        var synced = false
        let syncDeadline = Date().addingTimeInterval(2)
        while Date() < syncDeadline {
            if abs(model.playhead - dragTarget) <= 0.05 { synced = true; break }
            if Date().timeIntervalSince(lastDragIssue) > 0.4 { issueDrag() }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(synced, "暂停态原生拖动应由观察器把播放头同步到拖动落点 ±0.05")
        XCTAssertFalse(model.isPlaying, "暂停态拖动不得触发播放")
    }

    // MARK: 配音录制配乐（规格 B8 / 评审 I5）

    /// 配乐循环入点按播放头对配乐时长取模（可测纯函数缝；播放本体留真机）。
    func testVoiceoverMusicStartOffsetWrapsByTrackDuration() {
        XCTAssertEqual(ZoomEditorModel.musicStartOffset(playhead: 0, musicDuration: 12), 0)
        XCTAssertEqual(ZoomEditorModel.musicStartOffset(playhead: 3, musicDuration: 12), 3, accuracy: 1e-9)
        XCTAssertEqual(ZoomEditorModel.musicStartOffset(playhead: 15, musicDuration: 12), 3, accuracy: 1e-9,
                       "第 2 圈：15 − 12 = 3")
        XCTAssertEqual(ZoomEditorModel.musicStartOffset(playhead: 12, musicDuration: 12), 0, accuracy: 1e-9)
        XCTAssertEqual(ZoomEditorModel.musicStartOffset(playhead: -1, musicDuration: 12), 0)
        XCTAssertEqual(ZoomEditorModel.musicStartOffset(playhead: .nan, musicDuration: 12), 0)
        XCTAssertEqual(ZoomEditorModel.musicStartOffset(playhead: 5, musicDuration: 0), 0,
                       "未知时长（0）→ 从头播")
        XCTAssertEqual(ZoomEditorModel.musicStartOffset(playhead: 5, musicDuration: .infinity), 0)
    }

    /// round 3 D：录制配乐随播放时钟同步——起播/音量、拖时间线重定位、暂停/恢复、停止释放。
    @MainActor
    func testVoiceoverMusicFollowsSeekPauseAndStop() async throws {
        let (model, _) = try await makeModel()
        let audioURL = model.item.url.deletingLastPathComponent()
            .appendingPathComponent("配乐同步夹具.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
        let frameCount = AVAudioFrameCount(44100 * 3) // 3s
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        silence.frameLength = frameCount
        try file.write(from: silence)
        model.backgroundMusic = EditMusicTrack(
            bookmark: try audioURL.bookmarkData(),
            name: audioURL.lastPathComponent, volume: 0.4)

        model.startVoiceoverMusicPlayback()
        let player = try XCTUnwrap(model.voiceoverMusicPlayerForTesting, "配乐播放器已创建")
        XCTAssertTrue(player.isPlaying, "起播")
        XCTAssertEqual(player.volume, 0.4, accuracy: 0.01, "音量取配乐音量")
        XCTAssertEqual(player.currentTime,
                       ZoomEditorModel.musicStartOffset(playhead: model.playhead,
                                                        musicDuration: player.duration),
                       accuracy: 0.05, "起播入点对齐播放头")

        model.seek(to: 1.0) // 拖时间线 → 按新播放头重定位（保持播放）
        XCTAssertTrue(player.isPlaying, "seek 不改变播放状态")
        XCTAssertEqual(player.currentTime, 1.0, accuracy: 0.1, "seek 后配乐落到对应入点")

        model.pauseVoiceoverMusic() // 播放暂停 / 进入合成窗
        XCTAssertFalse(player.isPlaying)
        model.seek(to: 2.0) // 暂停态拖时间线：只重定位，不得自行起播
        XCTAssertFalse(player.isPlaying, "暂停态 seek 不恢复播放")
        XCTAssertEqual(player.currentTime, 2.0, accuracy: 0.1)
        model.resumeVoiceoverMusic()
        XCTAssertTrue(player.isPlaying, "恢复播放")
        XCTAssertEqual(player.currentTime, 2.0, accuracy: 0.2, "恢复时按播放头续播")

        model.stopVoiceoverMusicPlayback()
        XCTAssertNil(model.voiceoverMusicPlayerForTesting, "停止录制/关窗释放播放器")
    }

    /// round 4（Important）：播放中从合成窗 seek 出窗 → 配乐随播放恢复并按新播放头重定位
    ///（此前该分支只 `player.play()`——配音录制期间从定格/倒放段拖到普通段后，背景配乐
    /// 一直静音直到手动暂停再播）。变异验证：删掉 seek 出窗分支的 `resumeVoiceoverMusic()`
    /// → 本测试红（配乐保持暂停）。
    @MainActor
    func testVoiceoverMusicResumesWhenSeekLeavesSynthWindowWhilePlaying() async throws {
        let (model, _) = try await makeModel()
        model.seek(to: 1)
        model.freezeAtPlayhead(duration: 0.5) // [0,1) + frozen@1(0.5) + [1,4) → 4.5s；定格窗输出 [1,1.5)
        let audioURL = model.item.url.deletingLastPathComponent()
            .appendingPathComponent("配乐出窗夹具.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
        let frameCount = AVAudioFrameCount(44100 * 3) // 3s
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        silence.frameLength = frameCount
        try file.write(from: silence)
        model.backgroundMusic = EditMusicTrack(
            bookmark: try audioURL.bookmarkData(),
            name: audioURL.lastPathComponent, volume: 0.4)
        // 录音中（配乐播放器就位——模拟 startVoiceoverRecording 起播后的状态）
        model.startVoiceoverMusicPlayback()
        let player = try XCTUnwrap(model.voiceoverMusicPlayerForTesting, "配乐播放器已创建")
        XCTAssertTrue(player.isPlaying, "起播")
        defer { model.stopVoiceoverMusicPlayback() }
        // 播放头进定格窗起播 → enterSynthWindow → 配乐随窗静音（round 3 D 接线）
        model.seek(to: 1.1)
        model.togglePlay()
        defer { if model.isPlaying { model.togglePlay() } }
        XCTAssertTrue(model.isPlaying, "合成窗内播放继续")
        XCTAssertFalse(player.isPlaying, "合成窗内配乐静音")
        // round 4：播放中拖出窗到普通段 → 配乐恢复 + 按新播放头重定位
        model.seek(to: 3.0)
        XCTAssertTrue(player.isPlaying, "seek 出合成窗恢复配乐")
        XCTAssertEqual(player.currentTime,
                       ZoomEditorModel.musicStartOffset(playhead: 3.0, musicDuration: player.duration),
                       accuracy: 0.1, "按新播放头重定位")
    }

    /// round 4：合成窗内开始配音录制 → 配乐**不起播**（导出对合成窗静音源声，配乐在窗内
    /// 同样不响）；出窗（exitSynthWindow / seek 出窗同款 resume 接线）后续播。
    @MainActor
    func testStartingVoiceoverMusicInsideSynthWindowKeepsItPaused() async throws {
        let (model, _) = try await makeModel()
        model.seek(to: 1)
        model.freezeAtPlayhead(duration: 0.5) // 定格窗输出 [1,1.5)
        let audioURL = model.item.url.deletingLastPathComponent()
            .appendingPathComponent("配乐窗内起录夹具.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
        let frameCount = AVAudioFrameCount(44100 * 3)
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        silence.frameLength = frameCount
        try file.write(from: silence)
        model.backgroundMusic = EditMusicTrack(
            bookmark: try audioURL.bookmarkData(),
            name: audioURL.lastPathComponent, volume: 0.4)
        // 播放头进定格窗起播 → 合成窗激活（播放器暂停、虚拟时钟接管）
        model.seek(to: 1.1)
        model.togglePlay()
        defer { if model.isPlaying { model.togglePlay() } }
        XCTAssertTrue(model.isPlaying, "合成窗内播放继续")
        // 窗内开始配音录制（startVoiceoverMusicPlayback 是录音起播的测试缝）→ 配乐保持暂停
        model.startVoiceoverMusicPlayback()
        let player = try XCTUnwrap(model.voiceoverMusicPlayerForTesting, "配乐播放器已创建")
        XCTAssertFalse(player.isPlaying, "合成窗内起录：配乐不起播（round 4）")
        // 出窗（exitSynthWindow 同款接线）→ 续播
        model.resumeVoiceoverMusic()
        XCTAssertTrue(player.isPlaying, "出窗后续播")
        model.stopVoiceoverMusicPlayback()
        XCTAssertNil(model.voiceoverMusicPlayerForTesting, "停止录制释放播放器")
    }

    /// round 4：录制中**原生传输控件**暂停（AVPlayerView 悬浮键，不经过 endPlayback）→
    /// 配乐随停。ticker 两拍去抖与 0.25s 观察器两条路径都已接线（round 3 D + round 4），
    /// 由先到的路径停掉——本测试钉行为结果，不区分内部路径先后（属竞态）。
    @MainActor
    func testNativePauseDuringRecordingPausesVoiceoverMusic() async throws {
        let (model, _) = try await makeModel()
        let audioURL = model.item.url.deletingLastPathComponent()
            .appendingPathComponent("配乐原生暂停夹具.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
        let frameCount = AVAudioFrameCount(44100 * 3)
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        silence.frameLength = frameCount
        try file.write(from: silence)
        model.backgroundMusic = EditMusicTrack(
            bookmark: try audioURL.bookmarkData(),
            name: audioURL.lastPathComponent, volume: 0.4)
        model.startVoiceoverMusicPlayback() // 模拟录制中（配乐播放器就位）
        let player = try XCTUnwrap(model.voiceoverMusicPlayerForTesting)
        XCTAssertTrue(player.isPlaying, "起播")
        defer { model.stopVoiceoverMusicPlayback() }
        model.seek(to: 0.5)
        model.togglePlay() // 普通段起播
        defer { if model.isPlaying { model.togglePlay() } }
        var started = false
        for _ in 0..<200 {
            if model.player.timeControlStatus != .paused || model.player.rate > 0 {
                started = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(started, "播放器开播（起播瞬态 .paused 不算）")
        model.player.pause() // 原生传输控件暂停（不经过 endPlayback / togglePlay）
        var musicPaused = false
        for _ in 0..<200 {
            if !player.isPlaying { musicPaused = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(musicPaused, "原生暂停 → 录制配乐随停（ticker 去抖或观察器先到者生效）")
    }

    // MARK: 预览原声 + 常态配乐（Task 18b：音频混音与消除原声）

    /// 预览原声：`setSourceVolume` 同步预览播放器音量（0% = 消除原声的预览半边；导出半边由
    /// OfflineZoomRendererTests 的振幅钉测覆盖）。滑杆写入、越界钳制两条都接。
    @MainActor
    func testSetSourceVolumeSyncsPreviewPlayerVolume() async throws {
        let (model, _) = try await makeModel()
        XCTAssertEqual(model.player.volume, 1.0, accuracy: 1e-9, "默认 100%")
        model.setSourceVolume(0.3)
        XCTAssertEqual(model.player.volume, 0.3, accuracy: 1e-9, "滑杆即播放器音量（预览与导出一致）")
        model.setSourceVolume(0)
        XCTAssertEqual(model.player.volume, 0, accuracy: 1e-9, "0% = 消除原声（预览静音）")
        model.setSourceVolume(1.5)
        XCTAssertEqual(model.player.volume, 1, accuracy: 1e-9, "越界钳 0…1")
        model.setSourceVolume(-0.5)
        XCTAssertEqual(model.player.volume, 0, accuracy: 1e-9, "负值钳 0")
    }

    /// 预览原声：草稿装载同步播放器音量——重开带 sourceVolume 的草稿（init 全字段装载）
    /// 与空 clips 草稿经 `loadMediaInfo` 的迁移装载分支，两条路径都接。
    @MainActor
    func testDraftLoadSyncsPreviewPlayerVolume() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InspectorPanel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("原声装载夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let draftURL = RecordingListViewModel.draftURL(for: url)

        // 路径一：clips 非空草稿在先 → init 全字段装载（setSourceVolume 不经过）
        try JSONEncoder().encode(
            EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 4)], zoomSegments: [],
                         sourceVolume: 0.4)).write(to: draftURL)
        let reopened = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        XCTAssertEqual(reopened.sourceVolume, 0.4, accuracy: 1e-9, "草稿字段已装载")
        XCTAssertEqual(reopened.player.volume, 0.4, accuracy: 1e-9, "init 装载同步播放器音量")

        // 路径二：模型先建（默认 100%）→ 落空 clips 草稿 → loadMediaInfo 迁移装载
        try FileManager.default.removeItem(at: draftURL)
        let fresh = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        XCTAssertEqual(fresh.player.volume, 1, accuracy: 1e-9, "无草稿默认 100%")
        try JSONEncoder().encode(
            EditDocument(clips: [], zoomSegments: [], sourceVolume: 0.4)).write(to: draftURL)
        await fresh.loadMediaInfo()
        XCTAssertEqual(fresh.player.volume, 0.4, accuracy: 1e-9, "loadMediaInfo 装载同步播放器音量")
    }

    /// 常态预览配乐（Task 18b：把录制期配乐扩展为「有配乐即跟随播放」，非录制态）：
    /// 播放起配乐播（音量/循环）、seek 重定位、暂停停（播放器保留复用）、暂停态 seek 只
    /// 重定位、**合成窗内继续播**（导出语义合成窗只静源声、配乐铺满全程——与录制态钉测的
    /// 「窗内静音」是两种状态的刻意差异）、播放中拖出窗续播、删配乐停。复用配音录制同一
    /// 播放器（`voiceoverMusicPlayerForTesting` 测试缝）。
    @MainActor
    func testPreviewMusicFollowsPlaybackOutsideRecording() async throws {
        let (model, _) = try await makeModel()
        let audioURL = model.item.url.deletingLastPathComponent()
            .appendingPathComponent("预览配乐夹具.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
        let frameCount = AVAudioFrameCount(44100 * 3) // 3s
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        silence.frameLength = frameCount
        try file.write(from: silence)
        model.backgroundMusic = EditMusicTrack(
            bookmark: try audioURL.bookmarkData(),
            name: audioURL.lastPathComponent, volume: 0.4)

        // 播放 → 配乐起播（音量取配乐音量；播放器为常态新建）
        model.togglePlay()
        defer {
            if model.isPlaying { model.togglePlay() }
            model.stopVoiceoverMusicPlayback()
        }
        let music = try XCTUnwrap(model.voiceoverMusicPlayerForTesting, "播放起 → 常态配乐播放器就位")
        XCTAssertTrue(music.isPlaying, "播放中配乐播")
        XCTAssertEqual(music.volume, 0.4, accuracy: 0.01, "音量取配乐音量")

        // seek → 按播放头重定位（保持播放）
        model.seek(to: 2.0)
        XCTAssertTrue(music.isPlaying, "seek 不改变播放状态")
        XCTAssertEqual(music.currentTime, 2.0, accuracy: 0.1, "按新播放头重定位")

        // 暂停 → 配乐停；播放器保留（复用同一实例，不拆不重建）
        model.togglePlay()
        XCTAssertFalse(music.isPlaying, "暂停 → 配乐停")
        XCTAssertTrue(model.voiceoverMusicPlayerForTesting === music, "播放器保留复用")

        // 暂停态 seek 只重定位，不起播
        model.seek(to: 0.5)
        XCTAssertFalse(music.isPlaying, "暂停态 seek 不起播")
        XCTAssertEqual(music.currentTime, 0.5, accuracy: 0.1, "只重定位")

        // 合成窗内继续播：定格窗 [1.0,1.5)——源声静音（播放器暂停）但配乐照播
        model.seek(to: 1) // 在 1s 处下刀再定格（round 4 钉测同款：窗输出 [1.0,1.5)）
        model.freezeAtPlayhead(duration: 0.5) // [0,1) + frozen@1(0.5) + [1,4)
        model.seek(to: 1.1)
        model.togglePlay()
        XCTAssertTrue(model.isPlaying, "合成窗内播放继续")
        XCTAssertTrue(music.isPlaying, "合成窗内配乐继续播（导出语义：只静源声）")

        // 播放中拖出窗 → 配乐仍在播并按新播放头重定位（3s 夹具取模 → 0）
        model.seek(to: 3.0)
        XCTAssertTrue(model.isPlaying, "拖出合成窗恢复播放")
        XCTAssertTrue(music.isPlaying, "出窗配乐继续")
        XCTAssertEqual(music.currentTime,
                       ZoomEditorModel.musicStartOffset(playhead: 3.0, musicDuration: music.duration),
                       accuracy: 0.1, "按新播放头重定位")

        // 删配乐 → 停并释放
        model.removeMusic()
        XCTAssertNil(model.voiceoverMusicPlayerForTesting, "删配乐释放播放器")
    }

    // MARK: 配音落库（Task 17：模型缝——三字段携带 + 起点收口）

    /// 落库缝三字段携带：文件名 / 音量 / 起点都写进文档，且经 `clipsDocument` 回读仍在
    ///（本仓库两次踩过「加字段漏携带」）。
    func testLandVoiceoverConstructionCarriesAllThreeFields() async throws {
        let (model, _) = try await makeModel()
        model.landVoiceover(fileName: "旁白.m4a", volume: 0.6, start: 2.5)
        XCTAssertEqual(model.voiceover?.fileName, "旁白.m4a")
        XCTAssertEqual(model.voiceover?.volume ?? -1, 0.6, accuracy: 1e-9)
        XCTAssertEqual(model.voiceover?.startOutputTime ?? -1, 2.5, accuracy: 1e-9)

        let document = model.clipsDocument
        XCTAssertEqual(document.voiceover?.fileName, "旁白.m4a")
        XCTAssertEqual(document.voiceover?.volume ?? -1, 0.6, accuracy: 1e-9)
        XCTAssertEqual(document.voiceover?.startOutputTime ?? -1, 2.5, accuracy: 1e-9)
    }

    /// 起点直接写 `var` 会绕过 init 钳制——经写入口落库后应为 0（负值 / NaN / ∞）。
    func testVoiceoverStartOutputTimeClampsWhenSet() async throws {
        let (model, _) = try await makeModel()
        for (index, invalid) in [-5.0, .nan, .infinity].enumerated() {
            model.removeVoiceover() // 每次都从空槽起，确保真的走了一次落库（不被去重提前返回）
            var voiceover = EditVoiceover(
                fileName: "旁白-\(index).m4a", volume: 1, startOutputTime: 2.5)
            voiceover.startOutputTime = invalid
            model.landVoiceover(voiceover)
            XCTAssertEqual(model.voiceover?.fileName, "旁白-\(index).m4a", "落库确实发生")
            XCTAssertEqual(model.voiceover?.startOutputTime, 0, "\(invalid) → 0")
            XCTAssertEqual(model.clipsDocument.voiceover?.startOutputTime, 0, "文档读面同样归一化")
        }
    }

    // MARK: 恢复闸暂停豁免的 0.5s 有限上界（round 5，评审 g2）

    /// 核心钉测（g2）：闸持有态下用户**真暂停**——
    /// - 闸持有墙钟 < 0.5s：`.paused` 被豁免（恢复落定窗语义，快赢批 round 2）；
    /// - 闸持有墙钟 > 0.5s（回拨锚点模拟）：豁免失效，两拍去抖照常接受
    ///  （`isPlaying == false`；ticker 由下一拍 guard 停表）。
    /// 无上界时释放检查在 `.paused` 早退分支之后永不可达 → 暂停被无限期忽略。
    /// 变异验证：豁免判定去掉上界（锚点非 nil 即豁免）→ 本测试「上界」半段红。
    func testSynthExitResumeGatePauseExemptionIsBoundedToHalfSecond() async throws {
        let model = try await makeGateResumePlaybackModel()
        defer { if model.isPlaying { model.togglePlay() } }
        try await holdGateAtExit(model)
        // 对照（0.5s 内）：锚点已前推回「刚设置」（holdGateAtExit 内）→ 两拍 `.paused` 被豁免
        model.playbackTick()
        model.playbackTick()
        XCTAssertTrue(model.isPlaying, "闸持有 < 0.5s：`.paused` 被豁免（恢复落定窗语义）")
        // 上界（>0.5s）：回拨锚点 0.6s → 豁免失效 → 两拍去抖接受用户真暂停
        model.backdateSynthExitResumeWallForTesting(by: 0.6)
        model.playbackTick() // 去抖第 1 拍
        model.playbackTick() // 去抖第 2 拍 → 接受
        XCTAssertFalse(model.isPlaying, "闸持有 > 0.5s：豁免失效，用户真暂停被接受（g2）")
    }

    /// seek 清闸时豁免墙钟锚点**同步清零**（清锚点遗漏会让豁免以陈旧锚点复活）。
    func testSynthExitResumeSeekClearsWallClockAnchor() async throws {
        let model = try await makeGateResumePlaybackModel()
        defer { if model.isPlaying { model.togglePlay() } }
        try await holdGateAtExit(model)
        model.seek(to: 2.0) // 播放中拖回普通段：seek 清闸
        XCTAssertNil(model.synthExitResumePlayheadForTesting, "seek 清闸")
        XCTAssertNil(model.synthExitResumeSinceWallForTesting, "豁免锚点同步清零")
    }

    /// 正常路径：传输重启后双轴追上 → 闸释放，豁免锚点**同步清零**（此后暂停照常接受）。
    /// 不锁源、不干预——异常负载下即使豁免上界过期、暂停被接受，ticker guard 也会清闸，
    /// 两种路径锚点都必须归零（故不断言 isPlaying）。
    func testSynthExitResumeReleaseClearsWallClockAnchor() async throws {
        let model = try await makeGateResumePlaybackModel()
        defer { if model.isPlaying { model.togglePlay() } }
        // 闸刚由本测试的手动拍设置（见夹具）；让出主 actor → 真实节拍恢复传输 → 双轴追上释放
        var released = false
        for _ in 0..<250 {
            model.playbackTick()
            if model.synthExitResumePlayheadForTesting == nil { released = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(released, "双轴追上 → 闸释放")
        XCTAssertNil(model.synthExitResumeSinceWallForTesting, "闸释放 → 豁免锚点同步清零")
    }

    /// 闸持有态夹具：`[0,1) + frozen@1(0.5) + [1,4)`（4.5s）——定格窗输出 [1,1.5)，
    /// 窗尾恢复点 1.5、恢复源 1.0。起播 → 等真正开播 → 等穿越进入窗首 → 睡到窗尾前
    /// ~60ms → **无让出紧拍**到退出。退出（设闸 + 恢复 seek + play()）发生在本函数的
    /// 手动拍里且主 actor 全程不让出——真实 ticker/观察器无法穿插，闸设置与返回之间
    /// 零空窗（探针实证：主线程被占满时 AVPlayer.currentTime 不推进，紧拍不会让
    /// 传输在闸设置后自行重启）。
    private func makeGateResumePlaybackModel() async throws -> ZoomEditorModel {
        let (model, _) = try await makeModel()
        model.seek(to: 1)
        model.freezeAtPlayhead(duration: 0.5)
        let document = model.clipsDocument
        model.seek(to: 0.8)
        model.togglePlay()
        var started = false
        for _ in 0..<200 {
            if model.player.timeControlStatus != .paused || model.player.rate > 0 {
                started = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(started, "播放器真正开播（起播瞬态 `.paused` 不算）")
        // 穿越进入定格窗：窗首钉住 1.0、播放器被模型暂停、虚拟时钟接管（I4 同款轮询）
        var entered = false
        for _ in 0..<250 {
            model.playbackTick()
            if SynthPlaybackClock.window(containing: model.playhead, document: document) != nil,
               model.playhead < 1.5 {
                entered = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(entered, "连续播放应穿越进入定格窗（窗首锚定）")
        // 睡到窗尾前 60ms（留出手动拍可覆盖的墙钟余量；不足则退化为立即紧拍）
        let lead = max(1.5 - model.playhead - 0.06, 0.02)
        try await Task.sleep(for: .milliseconds(UInt64(lead * 1000)))
        // 无让出紧拍到退出：闸设置与下一行 pause 之间零空窗
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while ProcessInfo.processInfo.systemUptime < deadline,
              model.synthExitResumePlayheadForTesting == nil {
            model.playbackTick()
        }
        XCTAssertNotNil(model.synthExitResumePlayheadForTesting, "退出定格窗 → 恢复闸设置（闸持有态）")
        XCTAssertNotNil(model.synthExitResumeSinceWallForTesting, "豁免墙钟锚点随闸设置")
        return model
    }

    /// 锁源持有：紧拍返回后**同步段内**立即 `player.pause()`（在 play() 之后微秒级，
    /// 传输未及重启）→ 源不再前进 → 双轴追不上 → 闸持有态稳定（正是 g2 卡死形态）。
    /// 再等恢复 seek 落定（pending 清、落点 = 窗尾后第一帧源 1.0）并把豁免锚点前推回
    /// 「刚设置」（消除轮询耗时对 0.5s 窗的侵蚀——期间真实拍持续豁免，不误收暂停）。
    private func holdGateAtExit(_ model: ZoomEditorModel) async throws {
        model.player.pause() // play() 之后微秒级 → 传输未及重启即锁死（源不再前进）
        // 等恢复 seek 的完成回调出队（pendingSeekSource 清零）——位置更新可能早于回调，
        // pending 不清则后续手动拍全部走 pending 豁免分支（去抖永不计数，对照失真）。
        var landed = false
        for _ in 0..<200 {
            if model.pendingSeekSourceForTesting == nil,
               abs(model.player.currentTime().seconds - 1.0) < 0.1 {
                landed = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(landed, "恢复 seek 已落定（pending 豁免不再主导）")
        // 锚点前推回「刚设置」：消除落定轮询耗时对 0.5s 窗的侵蚀（期间真实拍持续豁免，
        // 不会误收暂停；seek 完成先于 post-seek 观察器回调出队 → pending 清后豁免成立）
        if let since = model.synthExitResumeSinceWallForTesting {
            model.backdateSynthExitResumeWallForTesting(
                by: -(ProcessInfo.processInfo.systemUptime - since))
        }
    }
}

/// Task 15 播放时钟钉测：`PlayheadTick`（源时间 → 成品播放头 + 纠偏）与
/// `SynthPlaybackClock`（合成窗虚拟时钟 / 半开窗判定）。纯结构，无需模型装配。
final class PlaybackClockTests: XCTestCase {
    // MARK: PlayheadTick 四情形

    /// 单段恒等：源 3.0 → 播放头 3.0，无需 seek。
    func testPlayheadTickIdentityOnSingleClip() {
        let document = EditDocument.initial(duration: 10)
        let tick = PlayheadTick.update(
            sourceTime: 3.0, actualPlayerTime: 3.0, document: document)
        XCTAssertEqual(tick.playhead, 3.0, accuracy: 1e-9)
        XCTAssertNil(tick.seekToSource)
    }

    /// 有剪切点：clips [0,2)+[4,6)，源 5.0 在第二段 → 播放头 = 2 + (5−4) = 3.0。
    func testPlayheadTickMapsSourceInsideSecondClip() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 4, sourceEnd: 6)],
            zoomSegments: [])
        let tick = PlayheadTick.update(
            sourceTime: 5.0, actualPlayerTime: 5.0, document: document)
        XCTAssertEqual(tick.playhead, 3.0, accuracy: 1e-9)
        XCTAssertNil(tick.seekToSource, "源在保留片段内 → 不 seek")
    }

    /// 落在剪掉区间：源 3.0 ∈ [2,4)（映射 nil）→ 播放头 = 第二段成品起点 2.0，
    /// seek 到其源起点 4.0。
    func testPlayheadTickJumpsCutRegionToNextClipStart() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 4, sourceEnd: 6)],
            zoomSegments: [])
        let tick = PlayheadTick.update(
            sourceTime: 3.0, actualPlayerTime: 3.0, document: document)
        XCTAssertEqual(tick.playhead, 2.0, accuracy: 1e-9)
        XCTAssertEqual(tick.seekToSource ?? .nan, 4.0, accuracy: 1e-9)
    }

    /// 变速段（speed 2）：源 3.0 → 成品 1.5。
    func testPlayheadTickMapsSpeed() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 4, speed: 2)],
            zoomSegments: [])
        let tick = PlayheadTick.update(
            sourceTime: 3.0, actualPlayerTime: 3.0, document: document)
        XCTAssertEqual(tick.playhead, 1.5, accuracy: 1e-9)
        XCTAssertNil(tick.seekToSource)
    }

    /// 接缝纠偏（沿用既有 0.15s 阈值）：实际播放器位置偏离期望源位置 → seek 回期望。
    func testPlayheadTickSeeksWhenActualPositionDrifts() {
        let document = EditDocument.initial(duration: 10)
        let aligned = PlayheadTick.update(
            sourceTime: 2.0, actualPlayerTime: 2.1, document: document)
        XCTAssertNil(aligned.seekToSource, "0.1s < 0.15s 阈值 → 不纠偏")
        let drifted = PlayheadTick.update(
            sourceTime: 2.0, actualPlayerTime: 2.5, document: document)
        XCTAssertEqual(drifted.playhead, 2.0, accuracy: 1e-9)
        XCTAssertEqual(drifted.seekToSource ?? .nan, 2.0, accuracy: 1e-9,
                       "偏离 > 0.15s → seek 回映射源位置")
    }

    /// 末尾剪掉区（源越过最后保留片段）→ 播放头停在成片末尾、无需 seek（播放结束）。
    func testPlayheadTickStopsAtOutputEndBeyondLastClip() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2)],
            zoomSegments: [])
        let tick = PlayheadTick.update(
            sourceTime: 2.5, actualPlayerTime: 2.5, document: document)
        XCTAssertEqual(tick.playhead, 2.0, accuracy: 1e-9)
        XCTAssertNil(tick.seekToSource)
    }

    // MARK: SynthPlaybackClock

    /// 墙钟线性推进（自锚点起，不回退）。
    func testSynthClockAdvancesLinearly() {
        let clock = SynthPlaybackClock(anchorWall: 100, anchorOutput: 3)
        XCTAssertEqual(clock.advanced(nowWall: 100), 3, accuracy: 1e-9)
        XCTAssertEqual(clock.advanced(nowWall: 101.5), 4.5, accuracy: 1e-9)
        XCTAssertEqual(clock.advanced(nowWall: 99), 3, accuracy: 1e-9, "墙钟回退不回退播放头")
    }

    /// 窗判定：定格段命中（reversed == false）、倒放段命中（reversed == true）、
    /// 窗外 / 成片末尾（半开 [start, end)）→ nil。
    func testSynthClockWindowHitFrozenReversedAndOutside() {
        let frozenDoc = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 1.5),
                    EditClip(sourceStart: 2, sourceEnd: 4)],
            zoomSegments: [])
        let frozen = SynthPlaybackClock.window(containing: 2.0, document: frozenDoc)
        XCTAssertEqual(frozen?.start ?? .nan, 2.0, accuracy: 1e-9)
        XCTAssertEqual(frozen?.end ?? .nan, 3.5, accuracy: 1e-9)
        XCTAssertEqual(frozen?.reversed, false)
        XCTAssertNotNil(SynthPlaybackClock.window(containing: 3.49, document: frozenDoc),
                        "窗内尾侧仍命中")
        XCTAssertNil(SynthPlaybackClock.window(containing: 3.5, document: frozenDoc),
                     "右边界半开 → 不命中")
        XCTAssertNil(SynthPlaybackClock.window(containing: 1.0, document: frozenDoc),
                     "普通段不命中")

        let reversedDoc = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 2, sourceEnd: 4, reversed: true)],
            zoomSegments: [])
        let reversed = SynthPlaybackClock.window(containing: 3.0, document: reversedDoc)
        XCTAssertEqual(reversed?.start ?? .nan, 2.0, accuracy: 1e-9)
        XCTAssertEqual(reversed?.end ?? .nan, 4.0, accuracy: 1e-9)
        XCTAssertEqual(reversed?.reversed, true)
        XCTAssertNil(SynthPlaybackClock.window(containing: 4.0, document: reversedDoc),
                     "成片末尾（半开）→ 不命中")
    }

    // MARK: 合成窗进入判定（评审 Critical 修复）

    /// 剪掉区间跳段时，倒放段的第一帧是 **sourceEnd**（倒放从源尾部开始播），不是 sourceStart。
    func testPlayheadTickCutRegionJumpsToReversedFirstFrame() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 4, sourceEnd: 6, reversed: true)],
            zoomSegments: [])
        let tick = PlayheadTick.update(
            sourceTime: 3.0, actualPlayerTime: 3.0, document: document)
        XCTAssertEqual(tick.playhead, 2.0, accuracy: 1e-9)
        XCTAssertEqual(tick.seekToSource ?? .nan, 6.0, accuracy: 1e-9,
                       "倒放段第一帧 = sourceEnd")
    }

    private var frozenEntryDoc: EditDocument {
        EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 3),
                    EditClip(sourceStart: 2, sourceEnd: 4)],
            zoomSegments: [])
    }

    private var reversedEntryDoc: EditDocument {
        EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 2, sourceEnd: 4, reversed: true)],
            zoomSegments: [])
    }

    /// 0 → 2 穿过定格窗起点；映射已跳到窗后（真实行为：源过冻结点后被下一段认领）也要命中。
    func testNextSynthEntryCrossesFrozenWindowStart() {
        XCTAssertEqual(
            SynthPlaybackClock.nextSynthEntry(
                previousPlayhead: 0, mappedPlayhead: 2, document: frozenEntryDoc) ?? .nan,
            2.0, accuracy: 1e-9)
        XCTAssertEqual(
            SynthPlaybackClock.nextSynthEntry(
                previousPlayhead: 1.9, mappedPlayhead: 5.1, document: frozenEntryDoc) ?? .nan,
            2.0, accuracy: 1e-9, "映射跳到窗后（5.1）仍应命中窗首")
    }

    /// 1.99 → 3.99 穿过倒放窗起点；整窗穿过（→ 4.01）也回到窗首起播。
    func testNextSynthEntryCrossesReversedWindowStart() {
        XCTAssertEqual(
            SynthPlaybackClock.nextSynthEntry(
                previousPlayhead: 1.99, mappedPlayhead: 3.99, document: reversedEntryDoc) ?? .nan,
            2.0, accuracy: 1e-9)
        XCTAssertEqual(
            SynthPlaybackClock.nextSynthEntry(
                previousPlayhead: 1.99, mappedPlayhead: 4.01, document: reversedEntryDoc) ?? .nan,
            2.0, accuracy: 1e-9, "整窗被一跳穿过时仍从窗首播")
    }

    /// 窗内移动不重入（previous 已在窗内 / 恰在窗首）。
    func testNextSynthEntryInsideWindowDoesNotReenter() {
        XCTAssertNil(SynthPlaybackClock.nextSynthEntry(
            previousPlayhead: 2.5, mappedPlayhead: 3.0, document: reversedEntryDoc))
        XCTAssertNil(SynthPlaybackClock.nextSynthEntry(
            previousPlayhead: 2.0, mappedPlayhead: 2.5, document: reversedEntryDoc),
            "previous 已在窗首 → 不重复进入")
    }

    /// 倒放段排在输出序前段时成品轴穿越判不出（映射倒退），源区间穿越兜底：
    /// 源 1.9→2.1 跨入倒放段源区间 [2,4) → 进入其成品窗首 0。
    func testReversedSourceEntryCatchesMirrorJumpWhenOutputAxisFails() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 2, sourceEnd: 4, reversed: true),
                    EditClip(sourceStart: 0, sourceEnd: 2)],
            zoomSegments: [])
        XCTAssertNil(SynthPlaybackClock.nextSynthEntry(
            previousPlayhead: 3.9, mappedPlayhead: 1.9, document: document),
            "镜像映射让成品轴倒退 → 成品轴穿越判不出")
        XCTAssertEqual(
            SynthPlaybackClock.nextReversedSourceEntry(
                previousSourceTime: 1.9, sourceTime: 2.1, document: document) ?? .nan,
            0.0, accuracy: 1e-9)
    }

    // MARK: 未跟踪跳变（评审 round 2：原生播放器控件拖动）

    /// 正常 30Hz 推进不算跳变；≥0.5s 的源位移（前拖/回拖）算；模型自己的 seek 恒不算。
    func testUntrackedSourceJumpClassification() {
        XCTAssertFalse(PlayheadTick.isUntrackedJump(
            previousSource: 1.0, currentSource: 1.0 + 1.0 / 30.0, pendingSeek: nil),
            "正常 30Hz 推进")
        XCTAssertTrue(PlayheadTick.isUntrackedJump(
            previousSource: 1.0, currentSource: 2.0, pendingSeek: nil), "1s 前拖")
        XCTAssertTrue(PlayheadTick.isUntrackedJump(
            previousSource: 5.0, currentSource: 3.0, pendingSeek: nil), "回拖同样算")
        XCTAssertFalse(PlayheadTick.isUntrackedJump(
            previousSource: 1.0, currentSource: 5.0, pendingSeek: 5.0),
            "模型自己的 seek 有 pending 跟踪 → 恒不算跳变")
        XCTAssertFalse(PlayheadTick.isUntrackedJump(
            previousSource: nil, currentSource: 5.0, pendingSeek: nil), "无上一拍基准 → 不判")
    }

    /// 未跟踪跳变若被误当连续播放，`nextSynthEntry` 会把用户拖过的倒放窗判成穿越
    /// （→ 强行回窗首重播）；ticker 必须先用 `isUntrackedJump` 短路。
    func testUntrackedJumpWouldOtherwiseBeMistakenForCrossing() {
        let doc = reversedEntryDoc
        XCTAssertEqual(
            SynthPlaybackClock.nextSynthEntry(
                previousPlayhead: 1.0, mappedPlayhead: 3.0, document: doc) ?? .nan,
            2.0, accuracy: 1e-9, "没有跳变闸时会判成穿越窗首")
        XCTAssertTrue(PlayheadTick.isUntrackedJump(
            previousSource: 1.0, currentSource: 3.0, pendingSeek: nil),
            "源轴 1→3 是未跟踪跳变 → ticker 本拍不判穿越")
    }

    // MARK: 窗尾恢复闸（评审 round 2 Minor：源轴兜底也必须受闸约束）

    /// 成品已到窗尾但源仍在该窗源区间内（seek 容差落在边界前）→ 闸保持，源轴兜底
    /// 穿越判定同样暂停；成品与源都追到恢复点才解除。
    func testSynthExitResumeHoldsUntilBothAxesCatchUp() {
        XCTAssertTrue(SynthPlaybackClock.holdsSynthExitResume(
            resumePlayhead: 4, resumeSource: 4, playhead: 4, source: 2.0),
            "成品已到但源未追上 → 继续保持（否则源轴会重入倒放窗）")
        XCTAssertTrue(SynthPlaybackClock.holdsSynthExitResume(
            resumePlayhead: 4, resumeSource: 4, playhead: 3.9, source: 4.1),
            "源已到但成品未到 → 保持")
        XCTAssertFalse(SynthPlaybackClock.holdsSynthExitResume(
            resumePlayhead: 4, resumeSource: 4, playhead: 4, source: 4))
        XCTAssertFalse(SynthPlaybackClock.holdsSynthExitResume(
            resumePlayhead: 4, resumeSource: 4, playhead: 4.1, source: 4.2))
        XCTAssertFalse(SynthPlaybackClock.holdsSynthExitResume(
            resumePlayhead: nil, resumeSource: nil, playhead: 0, source: 0), "无闸不保持")
        XCTAssertFalse(SynthPlaybackClock.holdsSynthExitResume(
            resumePlayhead: 4, resumeSource: nil, playhead: 4, source: 0),
            "无源目标时只看成品轴")
    }

    // MARK: 端到端（连续 tick：PlayheadTick + nextSynthEntry 组合）

    /// 片头连续播放穿过定格点：源 1.9→2.1，映射 1.9→5.1（跳过整窗），仍判定进入窗首 2。
    func testContinuousPlaybackEntersFrozenWindowAtStart() {
        let document = frozenEntryDoc
        let before = PlayheadTick.update(
            sourceTime: 1.9, actualPlayerTime: 1.9, document: document)
        let after = PlayheadTick.update(
            sourceTime: 2.1, actualPlayerTime: 2.1, document: document)
        XCTAssertEqual(before.playhead, 1.9, accuracy: 1e-9)
        XCTAssertEqual(after.playhead, 5.1, accuracy: 1e-9, "源过冻结点后被下一段认领 → 窗后")
        XCTAssertEqual(
            SynthPlaybackClock.nextSynthEntry(
                previousPlayhead: before.playhead, mappedPlayhead: after.playhead,
                document: document) ?? .nan,
            2.0, accuracy: 1e-9, "必须穿越判定命中窗首（单点 window(containing:) 会漏）")
    }

    /// 片头连续播放进入倒放段：源 1.9→2.1，镜像映射 1.9→3.9（窗尾）——必须从窗首 2 播。
    func testContinuousPlaybackEntersReversedWindowAtStart() {
        let document = reversedEntryDoc
        let before = PlayheadTick.update(
            sourceTime: 1.9, actualPlayerTime: 1.9, document: document)
        let after = PlayheadTick.update(
            sourceTime: 2.1, actualPlayerTime: 2.1, document: document)
        XCTAssertEqual(before.playhead, 1.9, accuracy: 1e-9)
        XCTAssertEqual(after.playhead, 3.9, accuracy: 1e-9, "镜像映射跳到窗尾附近")
        XCTAssertEqual(
            SynthPlaybackClock.nextSynthEntry(
                previousPlayhead: before.playhead, mappedPlayhead: after.playhead,
                document: document) ?? .nan,
            2.0, accuracy: 1e-9, "从窗首起播，而不是拿 3.9 当锚点")
    }

    // MARK: 预览播放速率（Task 16：变速段预览速度）

    /// 原速片段：播放头经成品→源映射找到 speed 1 → 预览速率 1。
    func testPreviewPlaybackRateOriginalSpeed() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 10)], zoomSegments: [])
        XCTAssertEqual(
            PreviewPlaybackRate.desired(playhead: 3, document: document), 1, accuracy: 1e-6)
    }

    /// 2× 片段：成品播放头 3s ↔ 源 6s，所在片段 speed 2 → 预览速率 2。
    func testPreviewPlaybackRateDoubleSpeed() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 10, speed: 2)], zoomSegments: [])
        XCTAssertEqual(
            PreviewPlaybackRate.desired(playhead: 3, document: document), 2, accuracy: 1e-6)
    }

    /// 0.5× 片段：预览速率 0.5。
    func testPreviewPlaybackRateHalfSpeed() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 10, speed: 0.5)], zoomSegments: [])
        XCTAssertEqual(
            PreviewPlaybackRate.desired(playhead: 3, document: document), 0.5, accuracy: 1e-6)
    }

    /// 播放头不在任何片段（越界 / 空文档）→ 回退 1（不改变 AVPlayer 的既定速率）。
    func testPreviewPlaybackRateWithoutClipFallsBackToOne() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2)], zoomSegments: [])
        XCTAssertEqual(
            PreviewPlaybackRate.desired(playhead: 9, document: document), 1, accuracy: 1e-6,
            "播放头越过成片末尾 → 1")
        XCTAssertEqual(
            PreviewPlaybackRate.desired(playhead: 0, document: .empty), 1, accuracy: 1e-6,
            "空文档 → 1")
    }

    /// 速率写入闸（Task 16 评审 Important）：只在**播放器确实在播**且速率不符时写。
    /// 已暂停时写非 0 rate 会把原生暂停抢回成播放。
    func testPreviewPlaybackRateShouldWriteDecision() {
        XCTAssertTrue(PreviewPlaybackRate.shouldWrite(
            playerRate: 1, desired: 2, isPlayerPlaying: true), "播放中且速率不符 → 写")
        XCTAssertFalse(PreviewPlaybackRate.shouldWrite(
            playerRate: 0, desired: 1, isPlayerPlaying: false), "已暂停 → 不写（否则重新起播）")
        XCTAssertFalse(PreviewPlaybackRate.shouldWrite(
            playerRate: 1, desired: 1, isPlayerPlaying: true), "播放中且速率相符 → 不写")
        XCTAssertFalse(PreviewPlaybackRate.shouldWrite(
            playerRate: 0, desired: 0.5, isPlayerPlaying: false), "暂停 + 变速目标 → 不写")
    }
    // MARK: 恢复闸暂停豁免的 0.5s 有限上界（round 5，评审 g2；模型级钉测见
    // InspectorPanelModelTests——纯函数表钉放本类，与其余纯结构钉测同址）

    /// 豁免判定的纯函数表钉：无锚点不豁免（保守）、在飞 seek 不豁免、
    /// 恰在 0.5s 上界与超界不豁免、界内豁免。
    /// 豁免判定只看墙上界（round 5 控制者裁定：观察器不带 pending 子句——恢复 seek
    /// 在飞的瞬态窗内不回写 isPlaying；在飞 seek 的豁免归 ticker 的 pending 前置分支）。
    func testSynthExitResumePauseExemptionPredicateBoundToHalfSecond() {
        let now = 1_000.0
        XCTAssertFalse(ZoomEditorModel.exemptsSynthExitResumePause(
            sinceWall: nil, nowWall: now), "无锚点（闸未设置）→ 不豁免")
        XCTAssertTrue(ZoomEditorModel.exemptsSynthExitResumePause(
            sinceWall: now, nowWall: now), "闸刚设置 → 豁免（含在飞 seek 期间——观察器不回写）")
        XCTAssertTrue(ZoomEditorModel.exemptsSynthExitResumePause(
            sinceWall: now, nowWall: now + 0.49), "界内 → 豁免")
        XCTAssertFalse(ZoomEditorModel.exemptsSynthExitResumePause(
            sinceWall: now, nowWall: now + 0.5), "恰在上界 → 不豁免")
        XCTAssertFalse(ZoomEditorModel.exemptsSynthExitResumePause(
            sinceWall: now, nowWall: now + 0.6), "超界 → 不豁免（g2 上界）")
    }
}
