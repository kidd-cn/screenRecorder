import AVFoundation
import XCTest

@testable import Hummingbird

/// 多源拼接 · Phase A-1 模型层钉测（2026-12-05）：
/// 媒体池（`EditMediaSource`）+ 片段来源引用（`EditClip.sourceID`）+ 草稿 v6 兼容、
/// 悬空引用 drop、文档级拼接纯函数、合成时序计划 `compositionPlacements`、七处携带面。
final class MultiSourceDocumentTests: XCTestCase {
    // MARK: 1. 旧草稿 decode + 新草稿 roundtrip

    /// 旧草稿（v1–v5，无 mediaSources / sourceID 键）decode 不失败：媒体池为空、
    /// 片段来源引用 nil（隐式主源），既有字段原样；编码后再解码往返一致。
    func testLegacyDraftWithoutMultiSourceKeysDecodesWithDefaults() throws {
        let legacyJSON = """
        {"clips":[{"sourceStart":0,"sourceEnd":5,"speed":1,"frozenDuration":0.5,"reversed":true}],
        "zoomSegments":[],"sourceVolume":0.5,
        "keyframes":[{"outputTime":1.0,"volume":0.5,"scale":2.0}]}
        """
        let decoded = try JSONDecoder().decode(EditDocument.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.mediaSources.isEmpty, "缺 mediaSources 键 → 空池")
        XCTAssertNil(decoded.clips.first?.sourceID, "缺 sourceID 键 → nil（隐式主源）")
        XCTAssertEqual(decoded.sourceVolume, 0.5, accuracy: 1e-9, "既有字段不受影响")
        XCTAssertEqual(decoded.clips.first?.frozenDuration ?? 0, 0.5, accuracy: 1e-9)
        XCTAssertEqual(decoded.clips.first?.reversed, true)
        XCTAssertEqual(decoded.keyframes.first?.scale ?? 0, 2, accuracy: 1e-9)

        let roundtripped = try JSONDecoder().decode(
            EditDocument.self, from: JSONEncoder().encode(decoded))
        XCTAssertEqual(roundtripped, decoded, "旧草稿 decode → encode → decode 往返一致")
    }

    /// 新草稿 roundtrip：媒体池（含 bookmark Data）与片段 sourceID 原样保留。
    func testMediaSourcesAndSourceIDRoundtrip() throws {
        let source = EditMediaSource(
            id: "pool-b", bookmark: Data([0x00, 0x01, 0xFE, 0xFF]), name: "b.mp4")
        let document = EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [source])
        let decoded = try JSONDecoder().decode(
            EditDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(decoded.mediaSources, [source], "媒体池 roundtrip")
        XCTAssertEqual(decoded.clips.map(\.sourceID), [nil, "pool-b"] as [String?], "来源引用 roundtrip")
    }

    // MARK: 2. 悬空 sourceID 的 validate 丢弃

    /// 引用不存在的池 id → 该片段丢弃，其余保留；引用存在的 id / nil 保留。
    /// 且悬空片段**先丢**：即使它排在前面、与后面合法片段源区间相同，也不参与重叠判定。
    func testValidateDropsDanglingSourceIDClipsBeforeOverlap() {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "b.mp4")
        let document = EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 3, sourceID: "missing"), // 悬空 → 先丢
                EditClip(sourceStart: 0, sourceEnd: 3),                     // 主源，与悬空段同区间 → 保留
                EditClip(sourceStart: 0, sourceEnd: 2, sourceID: "pool-b"), // 池源存在 → 保留
            ],
            zoomSegments: [], mediaSources: [pool])
        let validated = EditDocument.validate(document)
        XCTAssertEqual(validated.clips, [
            EditClip(sourceStart: 0, sourceEnd: 3),
            EditClip(sourceStart: 0, sourceEnd: 2, sourceID: "pool-b"),
        ], "悬空引用丢弃、合法主源与池源保留（跨源源区间可重叠）")
        XCTAssertEqual(validated.mediaSources, [pool], "validate 透传媒体池")
    }

    // MARK: 3. appendingClip（只追加末尾）

    /// 主源（nil）追加：新片段落到 clips 末尾、outputDuration = 原 + 源长；既有顺序不变。
    func testAppendingMainSourceClipAppendsToTimelineEnd() {
        let base = EditDocument.initial(duration: 4) // 主源 [0, 4)
        let appended = base.appendingClip(sourceID: nil, sourceStart: 4, sourceEnd: 6)
        XCTAssertEqual(appended.clips.count, 2)
        XCTAssertEqual(appended.clips.first, base.clips.first, "既有片段原位不动")
        XCTAssertEqual(appended.clips.last,
                       EditClip(sourceStart: 4, sourceEnd: 6), "新片段追加在末尾")
        XCTAssertEqual(appended.outputDuration, base.outputDuration + 2, accuracy: 1e-9,
                       "outputDuration += 源长")
    }

    /// 池源追加：sourceID 合法即允许（与主源源区间重叠也合法——不同来源）。
    func testAppendingPoolSourceClipAcrossSources() {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "b.mp4")
        let base = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2)],
            zoomSegments: [], mediaSources: [pool])
        let appended = base.appendingClip(sourceID: "pool-b", sourceStart: 0, sourceEnd: 1.5)
        XCTAssertEqual(appended.clips.count, 2, "跨源追加不被源区间重叠误丢")
        XCTAssertEqual(appended.clips.last?.sourceID, "pool-b")
        XCTAssertEqual(appended.outputDuration, 3.5, accuracy: 1e-9)
        XCTAssertEqual(appended.mediaSources, [pool], "媒体池透传")
    }

    /// 退化输入：源长不足最短约束 / sourceID 悬空 → 原文档（值相等、无副作用）。
    func testAppendingClipRejectsInvalidInputs() {
        let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2)],
                                zoomSegments: [])
        XCTAssertEqual(base.appendingClip(sourceID: nil, sourceStart: 2, sourceEnd: 2.01), base,
                       "源长 < 最短约束 → 原文档")
        XCTAssertEqual(base.appendingClip(sourceID: "missing", sourceStart: 2, sourceEnd: 3), base,
                       "sourceID 悬空 → 原文档（防悬空）")
        XCTAssertEqual(base.appendingClip(sourceID: nil, sourceStart: 3, sourceEnd: 2), base,
                       "倒序源区间 → 原文档")
        XCTAssertEqual(base.appendingClip(sourceID: nil, sourceStart: 2, sourceEnd: 3, speed: 0),
                       base, "零速度 → 原文档（不静默钳到 0.25）")
        XCTAssertEqual(base.appendingClip(sourceID: nil, sourceStart: 2, sourceEnd: 3, speed: -1),
                       base, "负速度 → 原文档")
    }

    /// 末尾追加不移动既有帧与接缝：keyframes / transitions 原样保留。
    func testAppendingClipKeepsExistingKeyframesAndTransitions() {
        let transition = EditTransition(kind: .crossfade, duration: 0.5)
        let keyframe = EditKeyframe(outputTime: 0.5, volume: 0.3)
        let base = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 2, sourceEnd: 4)],
            zoomSegments: [],
            keyframes: [keyframe], transitions: [1: transition])
        let appended = base.appendingClip(sourceID: nil, sourceStart: 4, sourceEnd: 6)
        XCTAssertEqual(appended.keyframes, [keyframe], "末尾追加不动既有关键帧")
        XCTAssertEqual(appended.transitions, [1: transition], "末尾追加不动既有转场")
    }

    // MARK: 4. addingMediaSource / removingMediaSource / isSourceInUse / clipsReferencing

    func testAddingMediaSourceRejectsDuplicateID() {
        let a = EditMediaSource(id: "pool-a", bookmark: Data([0x01]), name: "a.mp4")
        let b = EditMediaSource(id: "pool-b", bookmark: Data([0x02]), name: "b.mp4")
        let document = EditDocument.empty.addingMediaSource(a).addingMediaSource(b)
        XCTAssertEqual(document.mediaSources, [a, b])
        XCTAssertEqual(document.addingMediaSource(a), document, "同 id 已存在 → 原文档")
        XCTAssertEqual(document.addingMediaSource(EditMediaSource(
            id: "pool-a", bookmark: Data([0x09]), name: "别的.mp4")), document,
            "同 id 不同载荷也不覆盖")
    }

    func testRemovingMediaSourceRejectedWhileReferencedThenAllowed() {
        let a = EditMediaSource(id: "pool-a", bookmark: Data([0x01]), name: "a.mp4")
        let b = EditMediaSource(id: "pool-b", bookmark: Data([0x02]), name: "b.mp4")
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-a")],
            zoomSegments: [], mediaSources: [a, b])

        XCTAssertTrue(document.isSourceInUse(id: "pool-a"), "被片段引用")
        XCTAssertFalse(document.isSourceInUse(id: "pool-b"), "未被引用")
        XCTAssertEqual(document.clipsReferencing(sourceID: "pool-a"), 1)
        XCTAssertEqual(document.clipsReferencing(sourceID: "pool-b"), 0)

        XCTAssertEqual(document.removingMediaSource(id: "pool-a"), document,
                       "仍被引用 → 拒绝移除（原文档）")
        XCTAssertEqual(document.removingMediaSource(id: "pool-b").mediaSources, [a],
                       "无引用 → 可移除")

        // 解除引用（片段改回主源）→ 原条目可移除
        var unreferenced = document
        unreferenced.clips[0].sourceID = nil
        let released = EditDocument.validate(unreferenced)
        XCTAssertFalse(released.isSourceInUse(id: "pool-a"))
        XCTAssertEqual(released.removingMediaSource(id: "pool-a").mediaSources, [b],
                       "解除引用后移除成功")
    }

    // MARK: 5. compositionPlacements（合成时序计划）

    /// 单源两段 + 跨源池源一段 + 倒放 + 定格 + 变速：落位与时长逐项断言，
    /// 末段终点 == outputDuration。
    func testCompositionPlacementsAcrossSourcesAndSynthesisModes() {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "b.mp4")
        let multiSource = EditDocument.validate(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 2),                          // 主源 2s
                EditClip(sourceStart: 2, sourceEnd: 4, speed: 2),               // 主源 2× → 1s
                EditClip(sourceStart: 0, sourceEnd: 1.5, sourceID: "pool-b"),    // 池源 1.5s
                EditClip(sourceStart: 1.5, sourceEnd: 3, reversed: true,
                         sourceID: "pool-b"),                                    // 池源倒放 1.5s
                EditClip(sourceStart: 4, sourceEnd: 4, frozenDuration: 0.5),     // 主源定格 0.5s
            ],
            zoomSegments: [], mediaSources: [pool]))
        XCTAssertEqual(multiSource.clips.count, 5, "跨源 + 定格 + 倒放全保留")

        let placements = EditDocument.compositionPlacements(multiSource)
        XCTAssertEqual(placements, [
            CompositionPlacement(clipIndex: 0, sourceID: nil, outputStart: 0,
                                 outputDuration: 2, sourceStart: 0, sourceEnd: 2,
                                 speed: 1, isFrozen: false, isReversed: false),
            CompositionPlacement(clipIndex: 1, sourceID: nil, outputStart: 2,
                                 outputDuration: 1, sourceStart: 2, sourceEnd: 4,
                                 speed: 2, isFrozen: false, isReversed: false),
            CompositionPlacement(clipIndex: 2, sourceID: "pool-b", outputStart: 3,
                                 outputDuration: 1.5, sourceStart: 0, sourceEnd: 1.5,
                                 speed: 1, isFrozen: false, isReversed: false),
            CompositionPlacement(clipIndex: 3, sourceID: "pool-b", outputStart: 4.5,
                                 outputDuration: 1.5, sourceStart: 1.5, sourceEnd: 3,
                                 speed: 1, isFrozen: false, isReversed: true),
            CompositionPlacement(clipIndex: 4, sourceID: nil, outputStart: 6,
                                 outputDuration: 0.5, sourceStart: 4, sourceEnd: 4,
                                 speed: 1, isFrozen: true, isReversed: false),
        ], "合成时间落位逐项正确")

        let last = placements.last
        XCTAssertEqual((last?.outputStart ?? 0) + (last?.outputDuration ?? 0),
                       multiSource.outputDuration, accuracy: 1e-9,
                       "末段落位终点 == outputDuration")
        XCTAssertEqual(multiSource.outputDuration, 6.5, accuracy: 1e-9)
    }

    func testCompositionPlacementsOnEmptyDocument() {
        XCTAssertEqual(EditDocument.compositionPlacements(EditDocument.empty), [])
    }

    // MARK: 6. 模型七处携带面（媒体池 + 来源引用全链路存活）

    /// 草稿（含媒体池 + 带 sourceID 的片段）→ init 装载 → applyEdit 无关编辑 →
    /// applyClipEdit 编辑 → undo（applyDocument）→ 草稿回读：媒体池与来源引用全程存活。
    @MainActor
    func testModelCarriesMediaPoolAndSourceIDsThroughEdits() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MultiSourceCarry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("多源携带夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let pool = EditMediaSource(
            id: "pool-b", bookmark: Data([0x42, 0x43]), name: "b.mp4")
        let draft = EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 0.5),
                EditClip(sourceStart: 0, sourceEnd: 0.5, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [pool])
        try vm.saveDraft(draft, for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()

        XCTAssertEqual(model.mediaSources, [pool], "init 装载媒体池")
        XCTAssertEqual(model.clips.map(\.sourceID), [nil, "pool-b"] as [String?], "init 装载来源引用")

        model.addSegment(at: 0.2) // applyEdit 闸（只动 zoomSegments）
        XCTAssertEqual(model.segments.count, 1, "无关编辑确已发生")
        XCTAssertEqual(model.mediaSources, [pool], "applyEdit 后媒体池存活")
        XCTAssertEqual(model.clips.map(\.sourceID), [nil, "pool-b"] as [String?],
                       "applyEdit 后来源引用存活")

        model.setClipSpeed(at: 1, speed: 2) // applyClipEdit 闸
        XCTAssertEqual(model.clips[1].speed, 2, accuracy: 1e-9, "变速确已发生")
        XCTAssertEqual(model.mediaSources, [pool], "applyClipEdit 后媒体池存活")
        XCTAssertEqual(model.clips.map(\.sourceID), [nil, "pool-b"] as [String?],
                       "applyClipEdit 后来源引用存活")

        model.undo() // applyDocument 闸（快照往返）
        XCTAssertEqual(model.mediaSources, [pool], "undo（applyDocument）后媒体池存活")
        XCTAssertEqual(model.clips.map(\.sourceID), [nil, "pool-b"] as [String?],
                       "undo 后来源引用存活")

        let reloaded = vm.loadDraft(for: item, sourceDuration: 1.0)
        XCTAssertEqual(reloaded.mediaSources, [pool], "草稿回读媒体池")
        XCTAssertEqual(reloaded.clips.map(\.sourceID), [nil, "pool-b"] as [String?],
                       "草稿回读来源引用")
    }

    /// loadMediaInfo 的空 clips unpack 分支同样携带媒体池与来源引用；
    /// currentDocument → 草稿落盘一致。
    @MainActor
    func testLoadMediaInfoUnpackCarriesMediaPool() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MultiSourceLoadUnpack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("多源装载夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let pool = EditMediaSource(
            id: "pool-b", bookmark: Data([0x42, 0x43]), name: "b.mp4")
        // 模型先建（此时无草稿 → clips 空），再写草稿 → loadMediaInfo 走完整 unpack 分支。
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        let draft = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 0.5, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool])
        try vm.saveDraft(draft, for: item)
        await model.loadMediaInfo()

        XCTAssertEqual(model.clips.count, 1, "loadMediaInfo 装入草稿片段")
        XCTAssertEqual(model.mediaSources, [pool], "loadMediaInfo unpack 携带媒体池")
        XCTAssertEqual(model.clips.first?.sourceID, "pool-b", "loadMediaInfo unpack 携带来源引用")

        let reloaded = vm.loadDraft(for: item, sourceDuration: 1.0)
        XCTAssertEqual(reloaded.mediaSources, [pool], "currentDocument → 草稿携带媒体池")
        XCTAssertEqual(reloaded.clips.first?.sourceID, "pool-b", "currentDocument → 草稿携带来源引用")
    }

    // MARK: 7. 评审修复：池来源片段在裁剪 / 波纹删除 / 定格后保持 sourceID

    /// 裁剪（trimmedClip 重建片段）必须继承来源引用——漏带默认值 nil 会把池源片段
    /// 静默重绑到主源（并可能与主源片段同源重叠而被 validate 丢弃）。
    func testTrimmedClipKeepsSourceID() {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "b.mp4")
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 4, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool])
        let trimmed = document.trimmedClip(at: 0, sourceStart: 1, sourceEnd: 3)
        XCTAssertEqual(trimmed.clips.count, 1)
        XCTAssertEqual(trimmed.clips[0].sourceID, "pool-b", "裁剪保留池来源引用")
        XCTAssertEqual(trimmed.clips[0].sourceStart, 1, accuracy: 1e-9)
        XCTAssertEqual(trimmed.clips[0].sourceEnd, 3, accuracy: 1e-9)
    }

    /// 波纹删除的每个残段（普通前/后段 + 倒放前/后段 + 定格前/后段）都必须继承 sourceID。
    func testRippleDeleteResidualClipsKeepSourceID() {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "b.mp4")

        // 普通池源 [0,4) 删 [1,2) → 前 [0,1) + 后 [2,4)
        let normal = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 4, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool])
        let normalEdit = normal.removingOutputRange(lower: 1, upper: 2)
        XCTAssertEqual(normalEdit.clips.count, 2, "普通片段切成前后两残段")
        XCTAssertTrue(normalEdit.clips.allSatisfy { $0.sourceID == "pool-b" },
                      "普通前/后残段保留 pool-b")
        XCTAssertEqual(normalEdit.clips.map(\.sourceStart), [0, 2], "源区间正确")

        // 倒放池源 [0,4) 删 [1,2) → 镜像前后残段
        let reversed = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 4, reversed: true, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool])
        let reversedEdit = reversed.removingOutputRange(lower: 1, upper: 2)
        XCTAssertEqual(reversedEdit.clips.count, 2, "倒放片段切成两残段")
        XCTAssertTrue(reversedEdit.clips.allSatisfy { $0.sourceID == "pool-b" && $0.reversed },
                      "倒放前/后残段保留 pool-b")

        // 定格池源（源 3、时长 2）删输出 [0.5,1.0) → 前 0.5s + 后 1.0s 两残段
        let frozen = EditDocument(
            clips: [EditClip(sourceStart: 3, sourceEnd: 3, frozenDuration: 2, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool])
        let frozenEdit = frozen.removingOutputRange(lower: 0.5, upper: 1.0)
        XCTAssertEqual(frozenEdit.clips.count, 2, "定格段切成前后两残段")
        XCTAssertTrue(frozenEdit.clips.allSatisfy { $0.sourceID == "pool-b" && $0.frozenDuration != nil },
                      "定格前/后残段保留 pool-b")
        XCTAssertEqual(frozenEdit.clips.map { $0.frozenDuration ?? 0 }, [0.5, 1.0],
                       "定格残段时长正确")
    }

    /// 定格（freezing / insertingFrozen）四个插入点都必须把宿主片段的 sourceID 传给
    /// 新定格片段：片段中间（split）、片段首、片段尾、成片末尾。
    func testFreezingPreservesSourceIDOfHostingClip() throws {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "b.mp4")
        // 主源 [0,2) + 池源 [0,4) → 总 6s；冻结点全部落在池源片段上。
        let document = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 0, sourceEnd: 4, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool]))
        XCTAssertEqual(document.clips.count, 2)

        // 片段中间（split 路径）
        let middle = try XCTUnwrap(document.freezing(atOutputTime: 4, duration: 1))
        XCTAssertEqual(middle.document.clips[middle.frozenIndex].sourceID, "pool-b",
                       "中间定格继承池来源")
        XCTAssertEqual(middle.document.clips.filter { $0.sourceID == "pool-b" }.count, 3,
                       "拆分两半 + 定格共三段均属池源")

        // 片段首（t == 池源片段输出起点）
        let start = try XCTUnwrap(document.freezing(atOutputTime: 2, duration: 1))
        XCTAssertEqual(start.document.clips[start.frozenIndex].sourceID, "pool-b",
                       "片段首定格继承池来源")

        // 片段尾（t 距输出终点 < 0.05s）
        let end = try XCTUnwrap(document.freezing(atOutputTime: 5.99, duration: 1))
        XCTAssertEqual(end.document.clips[end.frozenIndex].sourceID, "pool-b",
                       "片段尾定格继承池来源")

        // 成片末尾（t == outputDuration → 追加到末片段之后）
        let tail = try XCTUnwrap(document.freezing(atOutputTime: 6, duration: 1))
        XCTAssertEqual(tail.document.clips[tail.frozenIndex].sourceID, "pool-b",
                       "成片末尾定格继承末片段池来源")
    }

    // MARK: 8. 评审修复：跨源内接缝移动拒绝

    /// 内接缝两侧来源不同 → movingSeam 返回 nil（共享源切点假设不成立，写两边会双坏）；
    /// 同源内缝仍可正常移动（对照）。
    func testMovingSeamRejectsCrossSourceSeam() {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data([0x01]), name: "b.mp4")
        let crossSource = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 0, sourceEnd: 2, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool])
        XCTAssertNil(crossSource.movingSeam(at: 1, toSourceTime: 1),
                     "主源 ↔ 池源的跨源内缝拒绝移动")

        let sameSource = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 2, sourceEnd: 4)],
            zoomSegments: [])
        XCTAssertNotNil(sameSource.movingSeam(at: 1, toSourceTime: 3),
                        "同源内缝仍可移动（不误伤既有行为）")
    }

    // MARK: 9. Phase B-2：素材库 UI 模型（导入 / 插入末尾 / 移除）

    @MainActor
    private func makeMediaPoolModel(
        directory: URL, mainURL: URL
    ) -> (model: ZoomEditorModel, vm: RecordingListViewModel, item: RecordingFileMetadata) {
        let item = RecordingFileMetadata(
            id: mainURL, url: mainURL, name: mainURL.lastPathComponent,
            sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        // 关掉预览重建噪声（本组只钉素材池状态机；合成路径另有专测）。
        model.previewRebuildDebounceForTesting = 10
        return (model, vm, item)
    }

    /// 导入：池条目（id/文件名/非空书签）+ 元信息（时长/尺寸/首帧缩略图）+ 草稿回读。
    @MainActor
    func testImportVideoSourceAddsPoolEntryWithBookmarkAndMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPoolImport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await EditorMovieFixture.makeMovie(at: mainURL, seconds: 2)
        try await EditorMovieFixture.makeMovie(at: poolURL, seconds: 3)
        let (model, vm, item) = makeMediaPoolModel(directory: directory, mainURL: mainURL)
        defer { model.prepareForClose() }

        let importedResult = await model.importVideoSource(from: poolURL)
        let importedID = try XCTUnwrap(importedResult, "导入应返回新来源 id")
        XCTAssertEqual(model.mediaSources.map(\.id), [importedID], "池中新增一条")
        let source = try XCTUnwrap(model.mediaSources.first)
        XCTAssertEqual(source.name, "池源.mp4")
        XCTAssertFalse(source.bookmark.isEmpty, "security-scoped 书签非空")

        let info = try XCTUnwrap(model.mediaSourceInfos[importedID], "元信息已解析")
        XCTAssertEqual(try XCTUnwrap(info.duration), 3, accuracy: 0.15, "时长 3s")
        XCTAssertEqual(try XCTUnwrap(info.size).width, 320, accuracy: 1, "自然宽 320")
        XCTAssertEqual(try XCTUnwrap(info.size).height, 180, accuracy: 1, "自然高 180")
        XCTAssertNotNil(info.thumbnail, "首帧缩略图")

        // 草稿即时回读（applyClipEdit 落盘）：池条目与书签原样往返。
        let reloaded = vm.loadDraft(for: item, sourceDuration: 2)
        XCTAssertEqual(reloaded.mediaSources.map(\.id), [importedID], "草稿回读媒体池")
        XCTAssertFalse(reloaded.mediaSources[0].bookmark.isEmpty, "草稿回读书签非空")
        XCTAssertNil(model.sourceImportFailure, "成功导入无失败提示")
    }

    /// 插入末尾：追加片段（sourceID/[0, duration)）、选中新片段、视窗滚到末端、
    /// 名称条显示来源文件名 + 时长；再次插入同源同区间被 validate 丢弃（模型既有语义）。
    @MainActor
    func testInsertSourceToTimelineAppendsSelectsAndScrolledToEnd() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPoolInsert-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await EditorMovieFixture.makeMovie(at: mainURL, seconds: 2)
        try await EditorMovieFixture.makeMovie(at: poolURL, seconds: 4)
        let (model, _, _) = makeMediaPoolModel(directory: directory, mainURL: mainURL)
        defer { model.prepareForClose() }
        await model.loadMediaInfo()
        XCTAssertEqual(model.clips.count, 1, "主源初始单片段")

        let importedResult = await model.importVideoSource(from: poolURL)
        let importedID = try XCTUnwrap(importedResult, "导入应返回 id")
        let duration = try XCTUnwrap(model.mediaSourceInfos[importedID]?.duration)
        XCTAssertEqual(model.outputDuration, 2, accuracy: 0.1)

        model.timelineZoom = 2 // 视窗窄于全程：插入后应滚到末端
        model.insertSourceToTimeline(id: importedID)

        XCTAssertEqual(model.clips.count, 2, "末尾追加一段")
        let appended = try XCTUnwrap(model.clips.last)
        XCTAssertEqual(appended.sourceID, importedID, "新片段引用池来源")
        XCTAssertEqual(appended.sourceStart, 0, accuracy: 1e-9, "源入点 0")
        XCTAssertEqual(appended.sourceEnd, duration, accuracy: 0.15, "源出点 = 素材时长（整段）")
        XCTAssertEqual(model.outputDuration, 2 + duration, accuracy: 0.15, "成片时长增加源时长")
        XCTAssertEqual(model.selectedClipIndex, 1, "选中新片段")
        XCTAssertEqual(model.timelineOffset, model.timelineDuration / 2, accuracy: 0.1,
                       "zoom 2 时滚到末端可见（offset = 全程 − 可视半程）")
        XCTAssertNil(model.sourceImportFailure)
        XCTAssertTrue(model.isSourceInserted(id: importedID), "已插入判定（UI 置灰依据）")
        XCTAssertEqual(model.poolSourceLabel(for: appended),
                       "池源.mp4  0:04", "名称条 = 来源文件名 + 时长")

        // 同源同区间第二次追加：重叠闸退役（2026-12-20 平权）→ 允许同素材多次出现
        //（剪映同款；拖放插入依赖此语义）。
        model.insertSourceToTimeline(id: importedID)
        XCTAssertEqual(model.clips.count, 3, "同素材可重复追加（主源+池×2）")
        XCTAssertNil(model.sourceImportFailure, "不再拒绝")
    }

    /// 移除：未被引用 → 成功且池减少；被引用 → 拒绝 + 可见提示；解除引用后移除成功。
    @MainActor
    func testRemoveMediaSourceRejectedWhileReferencedThenAllowed() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPoolRemove-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await EditorMovieFixture.makeMovie(at: mainURL, seconds: 2)
        try await EditorMovieFixture.makeMovie(at: poolURL, seconds: 2)
        let (model, _, _) = makeMediaPoolModel(directory: directory, mainURL: mainURL)
        defer { model.prepareForClose() }
        await model.loadMediaInfo()

        // 未引用：直接移除成功。
        let unusedResult = await model.importVideoSource(from: poolURL)
        let unusedID = try XCTUnwrap(unusedResult)
        model.removeMediaSource(id: unusedID)
        XCTAssertTrue(model.mediaSources.isEmpty, "未被引用 → 移除成功")
        XCTAssertNil(model.sourceImportFailure)
        XCTAssertNotNil(model.mediaSourceInfos[unusedID],
                        "元信息保留（undo 还原即用；陈旧键随条目失活）")

        // 已引用：涟漪移除（2026-12-19 平权语义——确认弹窗在 UI 层，模型层直接涟漪）。
        let usedResult = await model.importVideoSource(from: poolURL)
        let usedID = try XCTUnwrap(usedResult)
        model.insertSourceToTimeline(id: usedID)
        XCTAssertEqual(model.clips.last?.sourceID, usedID)
        model.removeMediaSource(id: usedID)
        XCTAssertFalse(model.clips.contains { $0.sourceID == usedID },
                       "被引用 → 相关片段涟漪移除")
        XCTAssertTrue(model.mediaSources.isEmpty, "条目随片段移除")

        // 未引用（已涟漪清空）→ 再导入再插入再删片段后移除，语义不变。
        let reimported = await model.importVideoSource(from: poolURL)
        let reusedID = try XCTUnwrap(reimported)
        model.insertSourceToTimeline(id: reusedID)
        XCTAssertEqual(model.clips.last?.sourceID, reusedID)
        model.deleteSelectedClip() // 插入后选中的正是该池来源片段
        XCTAssertFalse(model.clips.contains { $0.sourceID == reusedID }, "片段已删，解除引用")
        model.removeMediaSource(id: reusedID)
        XCTAssertTrue(model.mediaSources.isEmpty, "解除引用后移除成功")
        XCTAssertNil(model.sourceImportFailure, "成功后清空提示")
    }

    /// Important 1：主素材被删光后，素材页「插入末尾」能把主源重新找回（sourceID nil）。
    @MainActor
    func testInsertMainSourceToTimelineRestoresDeletedMainClip() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPoolMain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        try await EditorMovieFixture.makeMovie(at: mainURL, seconds: 2)
        let (model, _, _) = makeMediaPoolModel(directory: directory, mainURL: mainURL)
        defer { model.prepareForClose() }
        await model.loadMediaInfo()
        XCTAssertTrue(model.isMainSourceInTimeline, "初始主源片段在轨")

        model.deleteSelectedClip() // 播放头 0 → 删光主源片段
        XCTAssertTrue(model.clips.isEmpty, "主源片段已删光")
        XCTAssertFalse(model.isMainSourceInTimeline)

        model.insertMainSourceToTimeline()
        XCTAssertEqual(model.clips.count, 1, "主素材重新插入成功")
        XCTAssertNil(model.clips.first?.sourceID, "以隐式主源（nil）插回")
        XCTAssertEqual(model.outputDuration, 2, accuracy: 0.1, "成片时长恢复")
        XCTAssertNil(model.sourceImportFailure)

        // 已在轨时再次调用 → 拒绝并给可见提示（按钮同时置灰）。
        model.insertMainSourceToTimeline()
        XCTAssertEqual(model.clips.count, 1, "不重复追加")
        XCTAssertEqual(model.sourceImportFailure, "主素材已在时间线中")
    }

    /// Important 2：元信息未就绪时连点两次「插入末尾」→ 第二个任务被直接忽略，
    /// 只产生一个片段、无误导性错误；完成后 `insertingSourceIDs` 清空。
    @MainActor
    func testConcurrentInsertWhileResolvingOnlyAppendsOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPoolAsyncInsert-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await EditorMovieFixture.makeMovie(at: mainURL, seconds: 2)
        try await EditorMovieFixture.makeMovie(at: poolURL, seconds: 2)
        let item = RecordingFileMetadata(
            id: mainURL, url: mainURL, name: mainURL.lastPathComponent,
            sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let source = EditMediaSource(
            id: "pool-async", bookmark: try poolURL.bookmarkData(), name: "池源.mp4")
        // 草稿带池条目但 `mediaSourceInfos` 为空 → 插入走异步解析分支。
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2)],
            zoomSegments: [], mediaSources: [source]), for: item)
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 10
        await model.loadMediaInfo()
        XCTAssertNil(model.mediaSourceInfos[source.id], "元信息尚未解析")

        // 两次同步调用（Task 尚未开始执行）→ 第二次被 inserting 集合直接忽略。
        model.insertSourceToTimeline(id: source.id)
        model.insertSourceToTimeline(id: source.id)
        XCTAssertTrue(model.insertingSourceIDs.contains(source.id), "插入中状态可见")

        let deadline = Date().addingTimeInterval(5)
        while !model.insertingSourceIDs.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(model.insertingSourceIDs.isEmpty, "插入完成后状态清空")
        XCTAssertEqual(model.clips.filter { $0.sourceID == source.id }.count, 1,
                       "连点只产生一个片段")
        XCTAssertNil(model.sourceImportFailure, "不产生「已整段插入」误导性错误")
        model.prepareForClose()
    }

    /// Minor：池条目书签解析失败 → 显式「素材不可用」状态（不再永久转圈），
    /// 删除入口仍可用（本条只钉状态；删除入口由 UI 保留）。
    @MainActor
    func testUnresolvableBookmarkMarksSourceUnavailable() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPoolBadBookmark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        try await EditorMovieFixture.makeMovie(at: mainURL, seconds: 2)
        let item = RecordingFileMetadata(
            id: mainURL, url: mainURL, name: mainURL.lastPathComponent,
            sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let bad = EditMediaSource(
            id: "pool-bad", bookmark: Data([0x00, 0x01, 0x02]), name: "损坏.mp4")
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2)],
            zoomSegments: [], mediaSources: [bad]), for: item)
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 10
        await model.loadMediaInfo()

        let deadline = Date().addingTimeInterval(5)
        while !model.unavailableSourceIDs.contains(bad.id), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(model.unavailableSourceIDs.contains(bad.id),
                      "书签解析失败 → 显式不可用状态（卡片显示「素材不可用」）")
        XCTAssertNil(model.mediaSourceInfos[bad.id], "不保留半成品元信息")
        model.prepareForClose()
    }
}
