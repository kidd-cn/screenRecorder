import AVFoundation
import CoreGraphics
import XCTest

@testable import Hummingbird

/// 剪辑 v2 片段流钉测（剪映对齐·批次 4a）：`EditClip`/`EditDocument.validate`、
/// 源↔成品双向映射（含速度折算）、波纹删除、接缝移动、缩放段映射、v1 迁移、
/// 命名分流；编辑器模型链路（波纹删除/撤销栈/scrub-settle）。
final class EditDocumentTests: XCTestCase {
    // MARK: validate

    /// validate 保序（Task 10a）：时间线顺序 = 数组顺序 = **作者顺序**，不按 sourceStart 排序
    ///（v2 编辑器的分割/波纹删除/插入/接缝移动/裁剪本就保序；排序会把倒放片段分割后的两半
    /// 对调——画面在接缝处跳变）。非法丢弃/钳制规则不变；重叠对**任一**已保留片段判定
    ///（保留先者）；零长区间（frozen 的 `[s, s]`）只与「仅相接」的区间不重叠，落在已保留
    /// 片段**内部**的零长区间仍判重叠丢弃（定格段须排在相邻片段之外——Task 10b 依赖）。
    func testValidatePreservesAuthoredOrderAndDropsIllegalClips() {
        let document = EditDocument.validate(EditDocument(
            clips: [
                EditClip(sourceStart: 2, sourceEnd: 4),
                EditClip(sourceStart: -1, sourceEnd: 1), // 乱序输入 + 钳 start ≥ 0：保持输入序
                EditClip(sourceStart: 3, sourceEnd: 6, speed: 50), // 同源重叠不再丢弃（2026-12-20 平权：同素材可多次出现）→ 保留
                EditClip(sourceStart: 5, sourceEnd: 5), // 零长丢弃
                EditClip(sourceStart: 6, sourceEnd: 2), // 倒序丢弃
                EditClip(sourceStart: 8, sourceEnd: 9, speed: 0.01), // 速度钳 0.25
            ],
            zoomSegments: []))
        XCTAssertEqual(document.clips, [
            EditClip(sourceStart: 2, sourceEnd: 4),
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 3, sourceEnd: 6, speed: 4), // speed 50 → 钳上限 4
            EditClip(sourceStart: 8, sourceEnd: 9, speed: 0.25),
        ])
        // 首尾相接不算重叠
        let touching = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1), EditClip(sourceStart: 1, sourceEnd: 2)],
            zoomSegments: []))
        XCTAssertEqual(touching.clips.count, 2)
        // frozen 零长区间与前后相邻片段仅相接 → 不判重叠：三段全保留、保持输入序
        let withFrozen = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5),
                    EditClip(sourceStart: 1, sourceEnd: 2)],
            zoomSegments: []))
        XCTAssertEqual(withFrozen.clips.count, 3, "零长 frozen 区间与仅相接的相邻片段不判重叠")
        XCTAssertNotNil(withFrozen.clips[1].frozenDuration, "frozen 段仍在输入位置")
        // 零长区间落在片段内部 → 保留（重叠判定退役；定格段锚其源时间合法存在）
        let frozenInside = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5)],
            zoomSegments: []))
        XCTAssertEqual(frozenInside.clips.count, 2, "frozen 内部保留（重叠判定退役）")
        XCTAssertNotNil(frozenInside.clips[1].frozenDuration)
    }

    func testInitialDocument() {
        XCTAssertEqual(EditDocument.initial(duration: 10).clips,
                       [EditClip(sourceStart: 0, sourceEnd: 10)])
        XCTAssertEqual(EditDocument.initial(duration: 0), EditDocument.empty)
    }

    // MARK: 源↔成品映射

    func testMappingIdentityOnSingleFullClip() throws {
        let document = EditDocument.initial(duration: 10)
        XCTAssertEqual(document.outputDuration, 10)
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 3.7)), 3.7, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(document.outputTime(forSourceTime: 3.7)), 3.7, accuracy: 1e-9)
        XCTAssertNil(document.sourceTime(forOutputTime: 11), "越界 nil")
        XCTAssertNil(document.outputTime(forSourceTime: 11), "越界 nil")
    }

    func testMappingWithDeletedMiddleAndSpeed() throws {
        // clips：[0,1) 原速 + [2,3) 2× 速 → 成片 = 1 + 0.5 = 1.5s
        let document = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 2, sourceEnd: 3, speed: 2),
        ], zoomSegments: [])
        XCTAssertEqual(document.outputDuration, 1.5, accuracy: 1e-9)
        // 源 1.5 在裁掉区间 → nil；源 2.5 在第二 clip → 输出 1 + 0.5/2 = 1.25
        XCTAssertNil(document.outputTime(forSourceTime: 1.5))
        XCTAssertEqual(try XCTUnwrap(document.outputTime(forSourceTime: 2.5)), 1.25, accuracy: 1e-9)
        // 成品 1.25 → 源 2.5
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 1.25)), 2.5, accuracy: 1e-9)
        // 边界：成品 1.0（接缝）→ 前 clip 源终点 1.0（实现语义：边界归属前段）
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 1.0)), 1.0, accuracy: 1e-9)
        XCTAssertEqual(document.speed(atSourceTime: 2.5), 2)
        XCTAssertNil(document.speed(atSourceTime: 1.5))
    }

    // MARK: 波纹删除

    func testRippleDeleteSplitsSingleClip() {
        let document = EditDocument.initial(duration: 10)
        let edited = document.removingOutputRange(lower: 2, upper: 4)
        XCTAssertEqual(edited.clips, [
            EditClip(sourceStart: 0, sourceEnd: 2),
            EditClip(sourceStart: 4, sourceEnd: 10),
        ])
        XCTAssertEqual(edited.outputDuration, 8, accuracy: 1e-9)
    }

    func testRippleDeleteAcrossClipsAndBounds() {
        let document = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 2, sourceEnd: 3, speed: 2),
        ], zoomSegments: [])
        // 删除成品 [0.5, 1.25)：跨接缝——前 clip 剩 [0,0.5)；后 clip 成品 [1.0,1.25) 被删
        //（源 2.0→2.5），余下源 [2.5,3)（成品 0.25s @2x）
        let edited = document.removingOutputRange(lower: 0.5, upper: 1.25)
        XCTAssertEqual(edited.clips, [
            EditClip(sourceStart: 0, sourceEnd: 0.5),
            EditClip(sourceStart: 2.5, sourceEnd: 3, speed: 2),
        ])
        // 全删 → 空
        XCTAssertEqual(document.removingOutputRange(lower: 0, upper: 99).clips, [])
        // 退化区间 → 原文档
        XCTAssertEqual(document.removingOutputRange(lower: 5, upper: 5), document)
    }

    // MARK: 波纹删除 × 定格段（评审 C1：部分覆盖不得整段丢弃）

    /// 夹具：A 源 [0,2)｜定格@2 3s｜B 源 [2,4)；成品 7s。关键帧 @6（落在 B 上）。
    private func frozenRippleFixture() -> EditDocument {
        EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 2),
            EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 3),
            EditClip(sourceStart: 2, sourceEnd: 4),
        ], zoomSegments: [], keyframes: [EditKeyframe(outputTime: 6, volume: 0.9)])
    }

    /// 定格段内删除：[2.5,3) → 定格切成 0.5s + 2s 两段，成品 7→6.5；右侧帧按实际缩短量 −0.5。
    func testRippleDeleteInsideFrozenSegmentSplitsIt() throws {
        let edited = frozenRippleFixture().removingOutputRange(lower: 2.5, upper: 3.0)
        XCTAssertEqual(edited.clips, [
            EditClip(sourceStart: 0, sourceEnd: 2),
            EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 0.5),
            EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 2.0),
            EditClip(sourceStart: 2, sourceEnd: 4),
        ], "定格部分覆盖 → 前/后两段，不得整段丢弃")
        XCTAssertEqual(edited.outputDuration, 6.5, accuracy: 1e-9)
        let frame = try XCTUnwrap(edited.keyframes.first)
        XCTAssertEqual(frame.outputTime, 5.5, accuracy: 1e-9, "右侧按实际缩短量 −0.5")
        XCTAssertEqual(frame.volume ?? 0, 0.9, accuracy: 1e-9, "整帧保留")
        // 内容锚定自检：新旧帧位置都映射到源 3，关键帧不跳内容
        XCTAssertEqual(try XCTUnwrap(edited.sourceTime(forOutputTime: frame.outputTime)), 3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(edited.outputTime(forSourceTime: 3)), 5.5, accuracy: 1e-9)
    }

    /// 跨 A|定格 边界删除：[1.5,2.5) → A 缩成 [0,1.5)、定格从源 2 起只剩 2.5s、B 不动；
    /// 成品 7→6；右侧帧 −1（实际缩短量）。
    func testRippleDeleteAcrossNormalFrozenBoundary() throws {
        let edited = frozenRippleFixture().removingOutputRange(lower: 1.5, upper: 2.5)
        XCTAssertEqual(edited.clips, [
            EditClip(sourceStart: 0, sourceEnd: 1.5),
            EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 2.5),
            EditClip(sourceStart: 2, sourceEnd: 4),
        ])
        XCTAssertEqual(edited.outputDuration, 6.0, accuracy: 1e-9)
        let frame = try XCTUnwrap(edited.keyframes.first)
        XCTAssertEqual(frame.outputTime, 5.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(edited.sourceTime(forOutputTime: frame.outputTime)), 3, accuracy: 1e-9)
    }

    /// 跨定格双侧裁切：[1.5,5.5) → 定格整段被覆盖消亡，A 剩 [0,1.5)、B 从源 2.5 起；成品 7→3；
    /// 右侧帧按实际缩短量 −4（而非选区长度也在该例相等，重点是内容映射）。
    func testRippleDeleteFullyCoversFrozenSegment() throws {
        let edited = frozenRippleFixture().removingOutputRange(lower: 1.5, upper: 5.5)
        XCTAssertEqual(edited.clips, [
            EditClip(sourceStart: 0, sourceEnd: 1.5),
            EditClip(sourceStart: 2.5, sourceEnd: 4),
        ], "定格整段落在删除窗口内 → 消亡；B 前 0.5s 源裁掉")
        XCTAssertEqual(edited.outputDuration, 3.0, accuracy: 1e-9)
        let frame = try XCTUnwrap(edited.keyframes.first)
        XCTAssertEqual(frame.outputTime, 2.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(edited.sourceTime(forOutputTime: frame.outputTime)), 3, accuracy: 1e-9,
                       "关键帧仍锚在源 3（B 的内容未变）")
    }

    // MARK: 接缝移动

    func testMovingSeamHeadTailAndMiddle() {
        let document = EditDocument.initial(duration: 10)
        // 片头裁到 2
        XCTAssertEqual(document.movingSeam(at: 0, toSourceTime: 2)?.clips,
                       [EditClip(sourceStart: 2, sourceEnd: 10)])
        // 片尾裁到 8
        XCTAssertEqual(document.movingSeam(at: 1, toSourceTime: 8)?.clips,
                       [EditClip(sourceStart: 0, sourceEnd: 8)])
        // 非法：片头裁到出点之外
        XCTAssertNil(document.movingSeam(at: 0, toSourceTime: 11))
        // 中间接缝（两 clip 拼合后拖接缝找回/扩大删除）
        let split = document.removingOutputRange(lower: 4, upper: 6)
        XCTAssertEqual(split.movingSeam(at: 1, toSourceTime: 7)?.clips,
                       [EditClip(sourceStart: 0, sourceEnd: 7), EditClip(sourceStart: 7, sourceEnd: 10)],
                       "接缝右移 = 左 clip 找回删除区")
        XCTAssertEqual(split.movingSeam(at: 1, toSourceTime: 5)?.clips,
                       [EditClip(sourceStart: 0, sourceEnd: 5), EditClip(sourceStart: 5, sourceEnd: 10)])
        XCTAssertNil(split.movingSeam(at: 1, toSourceTime: -1))
    }

    /// 接缝移动关键帧口径（评审 C2 内容锚定）：等速相接内缝只是把同一段连续源内容在
    /// 左右半段间重新分配——画面逐帧不变、总时长不变，关键帧**不动**；来回拖动也不漂移。
    /// （旧实现按被裁窗长丢弃/平移，@4 会被丢、@7 左漂，来回拖持续左移——本测试的旧期望
    /// 本身即错误，随修复推翻。）
    func testMovingSeamShiftsKeyframes() throws {
        let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 5),
                                        EditClip(sourceStart: 5, sourceEnd: 10)],
                                zoomSegments: [],
                                keyframes: [EditKeyframe(outputTime: 4, volume: 0.1),
                                            EditKeyframe(outputTime: 7, volume: 0.9)])
        // 左移缝到源 3：内容/时长都不变（仍是连续源 0..10）→ 两帧原位
        let moved = try XCTUnwrap(base.movingSeam(at: 1, toSourceTime: 3))
        XCTAssertEqual(moved.clips[0].sourceEnd, 3, accuracy: 1e-9)
        XCTAssertEqual(moved.clips[1].sourceStart, 3, accuracy: 1e-9)
        XCTAssertEqual(moved.outputDuration, 10, accuracy: 1e-9)
        XCTAssertEqual(moved.keyframes.map(\.outputTime), [4, 7], "相接内缝移动不改画面 → 关键帧不动")
        XCTAssertEqual(moved.keyframes.map(\.volume), [0.1, 0.9], "整帧保留")
        // 来回拖：先回源 5、再右移到源 7——仍逐帧不动（旧实现每次负向平移 → 持续左漂）
        let back = try XCTUnwrap(base.movingSeam(at: 1, toSourceTime: 3)?
            .movingSeam(at: 1, toSourceTime: 5)?
            .movingSeam(at: 1, toSourceTime: 7))
        XCTAssertEqual(back.keyframes.map(\.outputTime), [4, 7], "来回拖动不漂移")
        XCTAssertEqual(back.outputDuration, 10, accuracy: 1e-9)
    }

    /// 接缝移动 × 源区间有缺口（真正裁掉过画面）：帧按内容锚定落位。旧文档由波纹删除
    /// `[4,6)` 得到 `源[0,4)+源[6,10)`（成品 8s）；接缝左移到源 5 找回 1s，右半段内容
    /// 整体右移 2s（左段 +1s、右段源点 −1s）→ 旧成品 @5（源 7）→ 新成品 @7。
    func testMovingSeamWithSourceGapReanchorsKeyframes() throws {
        let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 4),
                                        EditClip(sourceStart: 6, sourceEnd: 10)],
                                zoomSegments: [],
                                keyframes: [EditKeyframe(outputTime: 3, volume: 0.1),
                                            EditKeyframe(outputTime: 5, volume: 0.9)])
        XCTAssertEqual(try XCTUnwrap(base.sourceTime(forOutputTime: 5)), 7, accuracy: 1e-9)
        let moved = try XCTUnwrap(base.movingSeam(at: 1, toSourceTime: 5))
        XCTAssertEqual(moved.clips[0].sourceEnd, 5, accuracy: 1e-9)
        XCTAssertEqual(moved.clips[1].sourceStart, 5, accuracy: 1e-9)
        XCTAssertEqual(moved.outputDuration, 10, accuracy: 1e-9)
        XCTAssertEqual(moved.keyframes.map(\.outputTime), [3, 7], "缺口找回 → 右侧帧按内容锚定右移 2s")
        // 内容自检：新帧位置仍映射到旧帧的源画面
        XCTAssertEqual(try XCTUnwrap(moved.sourceTime(forOutputTime: 7)), 7, accuracy: 1e-9)
    }

    /// A：倒放段所属帧也走内容锚定——段前删除/插入/裁剪/接缝移动后，帧仍控制同一源画面
    ///（倒放镜像映射），不再停在原位控制别的内容。含倒放段**首帧**（源 == sourceEnd，
    /// 半开源区间外）的 nextDown 特判。
    func testReversedKeyframesReanchorThroughContentBeforeIt() throws {
        // [0,2) + reversed [2,4)；帧 @3.0 ↔ 源 3（倒放：4 − (3−2)）
        let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                                        EditClip(sourceStart: 2, sourceEnd: 4, reversed: true)],
                                zoomSegments: [],
                                keyframes: [EditKeyframe(outputTime: 3, volume: 0.7)])
        XCTAssertEqual(try XCTUnwrap(base.sourceTime(forOutputTime: 3)), 3, accuracy: 1e-9)

        // 1) 删除倒放段前 [0.5,1) → 倒放输出起点 2→1.5；帧源 3 → 1.5+(4−3)=2.5
        let deleted = base.removingOutputRange(lower: 0.5, upper: 1.0)
        XCTAssertEqual(try XCTUnwrap(deleted.keyframes.first).outputTime, 2.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(deleted.sourceTime(forOutputTime: 2.5)), 3, accuracy: 1e-9,
                       "删除后帧仍锚源 3（旧实现停 @3.0，内容已变 2.5）")

        // 2) 倒放段前插入 1s → 倒放输出起点 2→3；帧源 3 → 3+(4−3)=4
        let inserted = base.insertingClip(EditClip(sourceStart: 5, sourceEnd: 6), at: 0)
        XCTAssertEqual(try XCTUnwrap(inserted.keyframes.first).outputTime, 4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(inserted.sourceTime(forOutputTime: 4)), 3, accuracy: 1e-9)

        // 3) 裁剪倒放段前片段 [0,2)→[0.5,2) → 倒放输出起点 1.5；帧源 3 → 2.5
        let trimmed = base.trimmedClip(at: 0, sourceStart: 0.5, sourceEnd: 2)
        XCTAssertEqual(try XCTUnwrap(trimmed.keyframes.first).outputTime, 2.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(trimmed.sourceTime(forOutputTime: 2.5)), 3, accuracy: 1e-9)

        // 4) 片头接缝右移到源 0.5（前段缩 0.5s）→ 倒放输出起点 1.5；帧源 3 → 2.5
        let moved = try XCTUnwrap(base.movingSeam(at: 0, toSourceTime: 0.5))
        XCTAssertEqual(try XCTUnwrap(moved.keyframes.first).outputTime, 2.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(moved.sourceTime(forOutputTime: 2.5)), 3, accuracy: 1e-9)

        // 倒放段首帧：源恰为 sourceEnd（半开源区间不认领）——插入前移 1s 后落在新段起点。
        let head = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2, reversed: true)],
                                zoomSegments: [],
                                keyframes: [EditKeyframe(outputTime: 0, volume: 0.4)])
        XCTAssertEqual(try XCTUnwrap(head.sourceTime(forOutputTime: 0)), 2, accuracy: 1e-9)
        let headMoved = head.insertingClip(EditClip(sourceStart: 2, sourceEnd: 3), at: 0)
        XCTAssertEqual(try XCTUnwrap(headMoved.keyframes.first).outputTime, 1, accuracy: 1e-6,
                       "倒放段首帧（源=sourceEnd）映射到新段起点，不被丢")
    }

    /// round 4（Important）：正向段**终点**源边界在新文档中被**倒放段**认领时，不得采用
    /// 精确源映射——倒放段的 sourceStart 是它的成品**末端**（镜像寻址），半开区间恰好
    /// 认领该边界值，会把接缝帧「传送」到倒放段末端（跳过整段且顺序颠倒，fee1af1 引入）。
    /// 认领者是倒放段 → 退 nextDown 落回本段末端（帧跟随本段内容左移）。
    /// 变异验证：去掉 reversed 认领者守卫 → 本测试红（帧落 5.5 > 成片时长）。
    func testSeamKeyframeAtForwardEndDoesNotTeleportIntoReversedClaimant() throws {
        // [0,2) + [2,6) reversed；@1.5 控片段 0 内容、@2.0 恰在接缝上（源边界 2.0）
        let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                                        EditClip(sourceStart: 2, sourceEnd: 6, reversed: true)],
                                zoomSegments: [],
                                keyframes: [EditKeyframe(outputTime: 1.5, volume: 0.5),
                                            EditKeyframe(outputTime: 2.0, volume: 0.1)])
        XCTAssertEqual(try XCTUnwrap(base.sourceTime(forOutputTime: 2.0)), 2, accuracy: 1e-9)
        // 删除片段 0 头部 [0,0.5)：片段 0 变 [0.5,2)（输出 [0,1.5)）、接缝移到输出 1.5
        let deleted = base.removingOutputRange(lower: 0, upper: 0.5)
        XCTAssertEqual(deleted.clips.map(\.sourceStart), [0.5, 2])
        XCTAssertTrue(deleted.clips[1].reversed)
        XCTAssertEqual(deleted.outputDuration, 5.5, accuracy: 1e-9)
        for (actual, expected) in zip(deleted.keyframes.map(\.outputTime), [1.0, 1.5]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-6,
                           "接缝帧 @2.0 → ≈1.5（跟随片段 0 内容左移）；不得传送到倒放段末端 5.5")
        }
        XCTAssertEqual(deleted.keyframes.map(\.volume), [0.5, 0.1], "整帧保留")
        // 内容自检：接缝帧仍锚接缝源 2.0（nextDown 误差 1 ulp）
        XCTAssertEqual(try XCTUnwrap(deleted.sourceTime(forOutputTime: 1.5)), 2, accuracy: 1e-6)
    }

    /// B：帧恰在旧 `outputDuration`（时间线双击/拖动可把帧钳在这里）——四种操作都映射到
    /// 新 `outputDuration`，不再因半开区间反查失败被静默丢掉。
    func testEndOfTimelineKeyframeIsKeptByAllRippleOperations() throws {
        let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                                        EditClip(sourceStart: 2, sourceEnd: 4)],
                                zoomSegments: [],
                                keyframes: [EditKeyframe(outputTime: 4, volume: 0.6)])
        XCTAssertEqual(base.outputDuration, 4, accuracy: 1e-9)

        let deleted = base.removingOutputRange(lower: 1, upper: 2)
        XCTAssertEqual(deleted.outputDuration, 3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(deleted.keyframes.first).outputTime, 3, accuracy: 1e-9,
                       "删除后帧落新末尾")

        let inserted = base.insertingClip(EditClip(sourceStart: 5, sourceEnd: 6), at: 0)
        XCTAssertEqual(inserted.outputDuration, 5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(inserted.keyframes.first).outputTime, 5, accuracy: 1e-9)

        let trimmed = base.trimmedClip(at: 0, sourceStart: 0, sourceEnd: 1)
        XCTAssertEqual(trimmed.outputDuration, 3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(trimmed.keyframes.first).outputTime, 3, accuracy: 1e-9)

        let moved = try XCTUnwrap(base.movingSeam(at: 0, toSourceTime: 0.5))
        XCTAssertEqual(moved.outputDuration, 3.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(moved.keyframes.first).outputTime, 3.5, accuracy: 1e-9)
    }

    /// round 4（Minor）：旧末尾捷径**条件化**——尾端追加片段时旧末尾帧不再被无条件「传送」
    /// 到新 `outputDuration`，而是按内容锚定留在原内容处；删尾/末尾定格（旧末尾源不可见）
    /// 的捷径行为不变（上文四种操作由 testEndOfTimelineKeyframeIsKeptByAllRippleOperations 锁定）。
    func testEndOfTimelineKeyframeContentAnchorsWhenTailContentAppended() throws {
        // 倒放末段（评审例）：[0,2)+[2,4)rev 末帧 @4.0（源 2.0 = 倒放段成品末端）；追加 [4,6)
        let reversed = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                                            EditClip(sourceStart: 2, sourceEnd: 4, reversed: true)],
                                    zoomSegments: [],
                                    keyframes: [EditKeyframe(outputTime: 4, volume: 0.6)])
        let appended = reversed.insertingClip(EditClip(sourceStart: 4, sourceEnd: 6), at: 2)
        XCTAssertEqual(appended.outputDuration, 6, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(appended.keyframes.first).outputTime, 4, accuracy: 1e-9,
                       "追加后帧留在 4.0（倒放段末端内容仍在输出 4.0），不传送到 6.0")
        XCTAssertEqual(try XCTUnwrap(appended.sourceTime(forOutputTime: 4)), 2, accuracy: 1e-9, "内容自检")
        // 正向末段：[0,2) 末帧 @2.0（源边界 2.0）；末尾追加 [2,4) → 帧留在接缝 2.0
        let forward = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2)],
                                   zoomSegments: [],
                                   keyframes: [EditKeyframe(outputTime: 2, volume: 0.5)])
        let appendedForward = forward.insertingClip(EditClip(sourceStart: 2, sourceEnd: 4), at: 1)
        XCTAssertEqual(appendedForward.outputDuration, 4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(appendedForward.keyframes.first).outputTime, 2, accuracy: 1e-9,
                       "追加后帧留在接缝 2.0（源 2.0 的新位置），不传送到 4.0")
        // 捷径保留：末尾定格（旧末尾源 = 冻结点，冻结段退化区间不被 sourceOwner 认领）→ 新末尾
        let tailFrozen = try XCTUnwrap(forward.freezing(atOutputTime: 2, duration: 1))
        XCTAssertEqual(tailFrozen.document.outputDuration, 3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(tailFrozen.document.keyframes.first).outputTime, 3, accuracy: 1e-9,
                       "末尾定格：帧骑到新末尾（旧末尾源不可见 → 捷径）")
    }

    /// C：同一冻结点被**两次**部分删除后，按真实成品波纹逐窗映射（不再用首/尾区间从
    /// 前后时长反推）：存活帧不被错锚到别的同名定格段，删除窗内帧丢弃。
    func testFrozenKeyframesSurviveTwoPartialDeletions() throws {
        // A[0,1) + frozen@1 3s（输出 1..4）+ B[1,2)（输出 4..5）
        let base = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 3),
            EditClip(sourceStart: 1, sourceEnd: 2),
        ], zoomSegments: [], keyframes: [
            EditKeyframe(outputTime: 0.5, volume: 0.1),
            EditKeyframe(outputTime: 1.2, volume: 0.2),
            EditKeyframe(outputTime: 2.2, volume: 0.3),
            EditKeyframe(outputTime: 3.1, volume: 0.4),
            EditKeyframe(outputTime: 3.6, volume: 0.5),
        ])
        XCTAssertEqual(base.outputDuration, 5, accuracy: 1e-9)

        // 第一次：定格内删 [1.5,2) → 0.5s + 2s；窗右按实际缩短量 −0.5
        let once = base.removingOutputRange(lower: 1.5, upper: 2.0)
        XCTAssertEqual(once.outputDuration, 4.5, accuracy: 1e-9)
        XCTAssertEqual(once.keyframes.count, 5)
        for (actual, expected) in zip(once.keyframes.map(\.outputTime),
                                      [0.5, 1.2, 1.7, 2.6, 3.1]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9, "第一次部分删除映射")
        }

        // 第二次：后段定格内再删 [2.5,3) → 三段留存；@1.7 在窗左不得被错锚回前面定格段。
        let twice = once.removingOutputRange(lower: 2.5, upper: 3.0)
        XCTAssertEqual(twice.outputDuration, 4.0, accuracy: 1e-9)
        XCTAssertEqual(twice.keyframes.count, 4)
        for (actual, expected) in zip(twice.keyframes.map(\.outputTime),
                                      [0.5, 1.2, 1.7, 2.6]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9,
                           "@2.6 在第二次删除窗内 → 丢；@1.7 留原位（旧首/尾推断会错锚到 1.2）")
        }
    }

    /// round 4：删除窗半开 [lo, hi)——恰在 hi 的定格帧**保留并平移**（曾 `t > hi` 把它
    /// 当窗内帧误丢；hi 是删除后仍可见的第一帧）。
    func testFrozenKeyframeAtDeleteWindowEndIsKeptAndShifted() throws {
        // A[0,1) + frozen@1 3s（输出 [1,4)）+ B[1,2)（输出 [4,5)）；删 [1,2)（定格前半）
        let base = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 3),
            EditClip(sourceStart: 1, sourceEnd: 2),
        ], zoomSegments: [], keyframes: [
            EditKeyframe(outputTime: 0.5, volume: 0.1),
            EditKeyframe(outputTime: 2.0, volume: 0.2), // 恰在删除窗终点 hi = 2.0
            EditKeyframe(outputTime: 3.6, volume: 0.3),
        ])
        let edited = base.removingOutputRange(lower: 1.0, upper: 2.0)
        XCTAssertEqual(edited.outputDuration, 4.0, accuracy: 1e-9)
        XCTAssertEqual(edited.keyframes.count, 3, "@2.0（= hi）不得被误丢")
        for (actual, expected) in zip(edited.keyframes.map(\.outputTime), [0.5, 1.0, 2.6]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9, "@2.0 保留并按实际缩短量 −1")
        }
    }

    /// round 4：定格残段 < 最短约束（0.05s）被丢弃时，残段输出窗内的关键帧随内容一起
    /// **丢弃**——曾按「窗左保留 / 窗右平移」落到相邻片段上。
    func testFrozenKeyframesInDroppedSliversAreDropped() throws {
        // A[0,1) + frozen@1 3s（输出 [1,4)）+ B[1,2)（输出 [4,5)）
        let base = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 3),
            EditClip(sourceStart: 1, sourceEnd: 2),
        ], zoomSegments: [], keyframes: [
            EditKeyframe(outputTime: 0.5, volume: 0.1),
            EditKeyframe(outputTime: 1.01, volume: 0.2), // 前残段 [1, 1.03)（0.03s < 0.05）内
            EditKeyframe(outputTime: 3.98, volume: 0.3), // 后残段 [3.97, 4)（0.03s < 0.05）内
        ])
        // 前后残段都被丢弃：删 [1.03, 3.97) → 定格整段消亡；@1.01 / @3.98 随残段丢弃
        //（旧实现：@1.01 按「窗左保留」落到 B 上、@3.98 按「≥hi 平移」落到 B 上）
        let both = base.removingOutputRange(lower: 1.03, upper: 3.97)
        XCTAssertEqual(both.clips.map { $0.frozenDuration ?? -1 }, [-1, -1], "定格两残段都被丢弃")
        XCTAssertEqual(both.outputDuration, 2.0, accuracy: 1e-9)
        XCTAssertEqual(both.keyframes.map(\.volume), [0.1], "残段窗内帧丢弃，只留窗左 @0.5")
        // 仅前残段被丢弃：删 [1.03, 2) → 后段定格 2s 保留；@3.98 照常平移
        let headOnly = base.removingOutputRange(lower: 1.03, upper: 2.0)
        XCTAssertEqual(headOnly.clips.map { $0.frozenDuration ?? -1 }, [-1, 2.0, -1],
                       "前残段丢弃、后段 2s 保留")
        XCTAssertEqual(headOnly.outputDuration, 4.0, accuracy: 1e-9)
        XCTAssertEqual(headOnly.keyframes.map(\.volume), [0.1, 0.3])
        for (actual, expected) in zip(headOnly.keyframes.map(\.outputTime), [0.5, 2.98]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9, "@3.98 不在残段窗内 → 按实际缩短量 −1")
        }
    }

    /// round 4：trimmedClip 右侧（含右侧定格帧）按**实际**时长变化平移——加长片段
    ///（负裁剪被钳 0 → 无窗）与整段被 validate 丢弃（残段 < 最短约束）两种边界同口径
    ///（曾出现「加长片段右侧定格帧不平移」「丢残段后右侧少平移」）。
    func testTrimmedClipRightSideFrozenFramesFollowActualDurationChange() throws {
        // A[1,2)（输出 [0,1)）+ frozen@2 1s（输出 [1,2)）+ B[2,4)（输出 [2,4)）
        let base = EditDocument(clips: [
            EditClip(sourceStart: 1, sourceEnd: 2),
            EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 1),
            EditClip(sourceStart: 2, sourceEnd: 4),
        ], zoomSegments: [], keyframes: [
            EditKeyframe(outputTime: 0.5, volume: 0.1),
            EditKeyframe(outputTime: 1.5, volume: 0.2), // 定格帧
            EditKeyframe(outputTime: 3.5, volume: 0.3), // B 上
        ])
        // 加长片段：A [1,2) → [0,2)（恰接 frozen/B，不重叠）→ +1s：A 的内容整体右移
        //（@0.5 ↔ 源 1.5 → 1.5，内容锚定）；右侧定格帧/B 帧随实际增量 +1（曾不平移）
        let grown = base.trimmedClip(at: 0, sourceStart: 0, sourceEnd: 2)
        XCTAssertEqual(grown.clips.count, 3, "三段都存活（A 不含冻结点 → validate 不判重叠）")
        XCTAssertEqual(grown.outputDuration, 5.0, accuracy: 1e-9)
        XCTAssertEqual(grown.keyframes.map(\.volume), [0.1, 0.2, 0.3])
        for (actual, expected) in zip(grown.keyframes.map(\.outputTime), [1.5, 2.5, 4.5]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9,
                           "加长 +1：@1.5/@3.5 右侧定格与 B 帧右移 1（曾停原位）")
        }
        // 整段被 validate 丢弃：A 裁到 [1.99,2)（0.01s < 0.05）→ 消亡，右侧按实际 −1
        let dropped = base.trimmedClip(at: 0, sourceStart: 1.99, sourceEnd: 2)
        XCTAssertEqual(dropped.clips.count, 2, "残段 < 最短约束被 validate 丢弃")
        XCTAssertEqual(dropped.outputDuration, 3.0, accuracy: 1e-9)
        XCTAssertEqual(dropped.keyframes.map(\.volume), [0.2, 0.3], "@0.5 的源内容随 A 消亡 → 丢")
        for (actual, expected) in zip(dropped.keyframes.map(\.outputTime), [0.5, 2.5]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9, "A 消亡 → 右侧帧按实际 −1（曾少平移 0.99）")
        }
    }

    /// movingSeam 定格段守卫（Task 5 派单）：seam 两侧任一 clip 是 frozen 段 → nil
    ///（定格时长不经接缝拖拽改，归时长面板）。
    func testMovingSeamAdjacentFrozenRejected() {
        // 内接缝：左/右两侧 frozen → nil
        let inner = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                                         EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5),
                                         EditClip(sourceStart: 1, sourceEnd: 3)],
                                 zoomSegments: [])
        XCTAssertNil(inner.movingSeam(at: 1, toSourceTime: 0.8), "缝右侧 frozen → nil")
        XCTAssertNil(inner.movingSeam(at: 2, toSourceTime: 2), "缝左侧 frozen → nil")
        // 片头缝 / 片尾缝命中 frozen clip → nil
        let headFrozen = EditDocument(clips: [EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 1),
                                              EditClip(sourceStart: 1, sourceEnd: 3)], zoomSegments: [])
        XCTAssertNil(headFrozen.movingSeam(at: 0, toSourceTime: 0.5), "片头缝命中 frozen clip → nil")
        let tailFrozen = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                                              EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 1)],
                                      zoomSegments: [])
        XCTAssertNil(tailFrozen.movingSeam(at: 2, toSourceTime: 2.5), "片尾缝命中 frozen clip → nil")
    }

    /// movingSeam 倒放段守卫（Task 10a 修复 round 1）：seam 与倒放片段相邻 → nil，与 frozen
    /// 闸同构。保序后倒放分割/波纹删除的两半源区间不再首尾相接（`[3,4)rev | [0,3)rev`），
    /// 接缝移动的「共享源切点」假设不成立：内缝上下界塌缩成只允许一个 s，随后左尾收缩窗
    /// 把右半段改成负长遭 validate 丢弃——一次拖拽删掉右半段并波纹掉输出与窗内关键帧；头/尾
    /// 缝直接改 sourceStart/sourceEnd 不镜像，裁掉的是画面上相反的一头。本批不做倒放接缝
    /// 镜像拖拽（延后）；倒放片段首尾改用工具栏向左/向右裁剪。
    func testMovingSeamAdjacentReversedRejected() {
        // 内接缝：两侧皆倒放 / 仅左倒放 / 仅右倒放 → nil
        let bothReversed = EditDocument(clips: [EditClip(sourceStart: 3, sourceEnd: 4, reversed: true),
                                                EditClip(sourceStart: 0, sourceEnd: 3, reversed: true)],
                                        zoomSegments: [])
        XCTAssertNil(bothReversed.movingSeam(at: 1, toSourceTime: 3.05), "缝两侧皆 reversed → nil")
        let leftReversed = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2, reversed: true),
                                                EditClip(sourceStart: 2, sourceEnd: 4)],
                                        zoomSegments: [])
        XCTAssertNil(leftReversed.movingSeam(at: 1, toSourceTime: 1.5), "缝左侧 reversed → nil")
        let rightReversed = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                                                 EditClip(sourceStart: 2, sourceEnd: 4, reversed: true)],
                                         zoomSegments: [])
        XCTAssertNil(rightReversed.movingSeam(at: 1, toSourceTime: 2.5), "缝右侧 reversed → nil")
        // 片头缝 / 片尾缝命中 reversed clip → nil
        let headReversed = EditDocument(clips: [EditClip(sourceStart: 1, sourceEnd: 3, reversed: true),
                                                EditClip(sourceStart: 3, sourceEnd: 5)],
                                        zoomSegments: [])
        XCTAssertNil(headReversed.movingSeam(at: 0, toSourceTime: 2), "片头缝命中 reversed clip → nil")
        let tailReversed = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                                                EditClip(sourceStart: 2, sourceEnd: 4, reversed: true)],
                                        zoomSegments: [])
        XCTAssertNil(tailReversed.movingSeam(at: 2, toSourceTime: 3), "片尾缝命中 reversed clip → nil")

        // 评审场景直接钉住：`[3,4)rev | [0,3)rev`（测试 #3 分割产物）的内缝——修复前
        // lowerBound = 3.05、upperBound = 2.95，guard 塌缩成只允许 s == 3.05，leftTail = 0.95
        // 生成收缩窗，右半段被改成 [3.05, 3) 负长遭丢弃。任意 s → nil；带关键帧的文档经调用方
        // `?? $0` 原样（右半段仍在、窗内关键帧未被波纹）。
        let split = EditDocument(clips: [EditClip(sourceStart: 3, sourceEnd: 4, reversed: true),
                                         EditClip(sourceStart: 0, sourceEnd: 3, reversed: true)],
                                 zoomSegments: [],
                                 keyframes: [EditKeyframe(outputTime: 0.5, volume: 0.3),
                                             EditKeyframe(outputTime: 2, volume: 0.9)])
        let samples: [TimeInterval] = [0, 1, 2, 2.95, 3, 3.05, 3.5, 4]
        for s in samples {
            XCTAssertNil(split.movingSeam(at: 1, toSourceTime: s), "s = \(s)：倒放内缝 → nil")
        }
        let untouched = split.movingSeam(at: 1, toSourceTime: 3.05) ?? split // 调用方 moveSeam 的 `?? $0`
        XCTAssertEqual(untouched, split, "调用方经 ?? $0 文档原样")
        XCTAssertEqual(untouched.clips.count, 2, "右半段未被删")
        XCTAssertEqual(untouched.keyframes, split.keyframes, "窗内关键帧未被波纹")
    }

    // MARK: 波纹统一（Task 5：插入/裁剪关键帧平移助手）

    /// 插入片段（后续定格/复制片段铺路）：插入点右侧关键帧平移、接缝转场重排。
    func testInsertingClipShiftsKeyframesAndReindexesTransitions() throws {
        // clips [0,1)+[2,3)；关键帧 @0.5、@1.5；缝 1 挂黑场转场
        let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                                        EditClip(sourceStart: 2, sourceEnd: 3)],
                                zoomSegments: [],
                                keyframes: [EditKeyframe(outputTime: 0.5, volume: 0.2),
                                            EditKeyframe(outputTime: 1.5, volume: 0.8)],
                                transitions: [1: EditTransition(kind: .black)])
        // 在缝 1（输出 1.0）后插入源 [1,2)：右侧帧 @1.5 → 2.5；@0.5 不动；转场缝 1 → 2
        let withClip = base.insertingClip(EditClip(sourceStart: 1, sourceEnd: 2), at: 1)
        XCTAssertEqual(withClip.clips.count, 3)
        XCTAssertEqual(withClip.clips[1].sourceStart, 1, accuracy: 1e-9, "新 clip 挂下标 1")
        XCTAssertEqual(try XCTUnwrap(withClip.keyframes.first).outputTime, 0.5, accuracy: 1e-9, "插入点左侧不动")
        XCTAssertEqual(try XCTUnwrap(withClip.keyframes.last).outputTime, 2.5, accuracy: 1e-9, "右侧 +1s 平移")
        XCTAssertEqual(try XCTUnwrap(withClip.keyframes.last).volume ?? 0, 0.8, accuracy: 1e-9, "整帧保留")
        XCTAssertEqual(withClip.transitions[2]?.kind, .black, "转场随接缝重排 +1")
        XCTAssertNil(withClip.transitions[1], "旧缝下标不再持有转场")
    }

    /// 裁剪统一面（模型 trimLeft/trimRight 共用）：被裁输出窗内帧丢、右侧波纹平移。
    func testTrimmedClipDropsAndShiftsKeyframes() throws {
        // 单 clip [0,10)；裁到 [2,10)：被裁输出窗 [0,2) 内帧丢、右侧 −2
        let base = EditDocument.initial(duration: 10, keyframes: [
            EditKeyframe(outputTime: 1, volume: 0.1), EditKeyframe(outputTime: 5, volume: 0.9)])
        let trimmed = base.trimmedClip(at: 0, sourceStart: 2, sourceEnd: 10)
        XCTAssertEqual(trimmed.clips[0].sourceStart, 2, accuracy: 1e-9)
        XCTAssertEqual(trimmed.clips[0].sourceEnd, 10, accuracy: 1e-9)
        XCTAssertEqual(trimmed.outputDuration, 8, accuracy: 1e-9)
        XCTAssertEqual(trimmed.keyframes.count, 1, "窗内帧 @1 丢弃")
        XCTAssertEqual(try XCTUnwrap(trimmed.keyframes.first).outputTime, 3, accuracy: 1e-9, "右侧 −2 平移")
        XCTAssertEqual(try XCTUnwrap(trimmed.keyframes.first).volume ?? 0, 0.9, accuracy: 1e-9, "整帧保留")
    }

    /// keyframesShifted 公共面（波纹统一助手）：anchor 右侧整帧平移（多属性保留）。
    func testKeyframesShiftedWholeFramePreservation() {
        let base = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 10)], zoomSegments: [],
                                keyframes: [EditKeyframe(outputTime: 1, volume: 0.2),
                                            EditKeyframe(outputTime: 5, scale: 2, offsetY: 0.3,
                                                         rotationDegrees: 45)])
        let shifted = base.keyframesShifted(after: 2, by: -1)
        XCTAssertEqual(shifted.map(\.outputTime), [1, 4], "anchor 左不动、右 −1")
        XCTAssertEqual(shifted.last?.scale ?? 0, 2, accuracy: 1e-9, "整帧保留 scale")
        XCTAssertEqual(shifted.last?.offsetY ?? 0, 0.3, accuracy: 1e-9, "整帧保留 offsetY")
        XCTAssertEqual(shifted.last?.rotationDegrees ?? 0, 45, accuracy: 1e-9, "整帧保留 rotation")
    }

    /// 定格段不参与裁剪统一面（时长归 frozenDuration，源窗裁剪无意义）→ 原样返回。
    func testTrimmedClipFrozenClipReturnsSelf() {
        let base = EditDocument(clips: [EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 1)],
                                zoomSegments: [],
                                keyframes: [EditKeyframe(outputTime: 0.5, volume: 0.5)])
        XCTAssertEqual(base.trimmedClip(at: 0, sourceStart: 2, sourceEnd: 3), base,
                       "定格段裁剪 → 原样返回")
    }

    // MARK: 缩放段映射（截断/平移/÷速度）

    func testMappedZoomSegments() {
        let document = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 2, sourceEnd: 4, speed: 2),
        ], zoomSegments: [
            ZoomSegment(start: 0.5, end: 3.0, level: 1.6, center: CGPoint(x: 0.5, y: 0.5)),
        ])
        let mapped = document.mappedZoomSegments()
        // zoom 段 [0.5,3.0)：clip1 交集 [0.5,1) → 成品 [0.5,1)；clip2 交集 [2,3) → 成品 [1,1.5)（÷2）
        XCTAssertEqual(mapped.map(\.start), [0.5, 1.0])
        XCTAssertEqual(mapped.map(\.end), [1.0, 1.5])
    }

    /// Q4（快赢批）：倒放段的 zoom 段映射**镜像**——源 a 落输出末端、源 b 落输出起点
    ///（与 `sourceTime(forOutputTime:)` / `outputTime(forSourceTime:)` 的镜像口径一致；
    /// 此前倒放段仍用正向公式，块画错位）。
    func testMappedZoomSegmentsMirrorsReversedClip() {
        // 纯倒放 [0,4)：zoom [0.5,1.5) → 输出 [2.5,3.5)（正向公式会得 [0.5,1.5)）
        let reversed = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 4, reversed: true)],
            zoomSegments: [ZoomSegment(start: 0.5, end: 1.5, level: 1.6,
                                       center: CGPoint(x: 0.5, y: 0.5))])
        let mapped = reversed.mappedZoomSegments()
        XCTAssertEqual(mapped.count, 1)
        XCTAssertEqual(mapped[0].start, 2.5, accuracy: 1e-9, "段尾 b=1.5 → 输出 4−1.5 = 2.5（镜像起点）")
        XCTAssertEqual(mapped[0].end, 3.5, accuracy: 1e-9, "段头 a=0.5 → 输出 4−0.5 = 3.5（镜像终点）")
        // 与映射真源逐点一致：源区间端点的输出位置 == 映射区间端点
        XCTAssertEqual(reversed.outputTime(forSourceTime: 0.5) ?? -1, 3.5, accuracy: 1e-9)
        XCTAssertEqual(reversed.outputTime(forSourceTime: 1.5) ?? -1, 2.5, accuracy: 1e-9)
        // ÷速度：倒放 [0,4) speed 2，zoom [1,2) → 输出 [(4−2)/2, (4−1)/2) = [1, 1.5)
        let fast = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 4, speed: 2, reversed: true)],
            zoomSegments: [ZoomSegment(start: 1, end: 2, level: 1.6,
                                       center: CGPoint(x: 0.5, y: 0.5))])
        let fastMapped = fast.mappedZoomSegments()
        XCTAssertEqual(fastMapped[0].start, 1.0, accuracy: 1e-9, "(4−2)/2 = 1")
        XCTAssertEqual(fastMapped[0].end, 1.5, accuracy: 1e-9, "(4−1)/2 = 1.5")
    }

    /// Q4：跨段拆分 + 镜像——zoom 段横跨正向段与倒放段 → 正向部分正向映射、倒放部分
    /// 镜像映射，一块拆两、按输出位置升序。
    func testMappedZoomSegmentsSplitsAcrossCutWithMirror() {
        let document = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 1, sourceEnd: 3, reversed: true),
        ], zoomSegments: [ZoomSegment(start: 0.5, end: 2.0, level: 1.6,
                                      center: CGPoint(x: 0.5, y: 0.5))])
        let mapped = document.mappedZoomSegments()
        XCTAssertEqual(mapped.count, 2, "跨接缝拆两块")
        XCTAssertEqual(mapped[0].start, 0.5, accuracy: 1e-9, "正向段交集 [0.5,1) 正向映射")
        XCTAssertEqual(mapped[0].end, 1.0, accuracy: 1e-9)
        XCTAssertEqual(mapped[1].start, 2.0, accuracy: 1e-9, "倒放段交集 [1,2)：源 2 → 输出 1+(3−2) = 2")
        XCTAssertEqual(mapped[1].end, 3.0, accuracy: 1e-9, "源 1 → 输出 1+(3−1) = 3")
    }

    // MARK: v1 迁移 + 命名分流

    func testMigratingFromCutsAndHasEdits() {
        let migrated = EditDocument.migrating(cuts: [(2, 4)], duration: 10)
        XCTAssertEqual(migrated.clips, [
            EditClip(sourceStart: 0, sourceEnd: 2),
            EditClip(sourceStart: 4, sourceEnd: 10),
        ])
        XCTAssertFalse(EditDocument.initial(duration: 10).hasEdits(sourceDuration: 10), "原速全覆盖 = 未剪")
        XCTAssertTrue(migrated.hasEdits(sourceDuration: 10), "中段删除 = 已剪")
        XCTAssertTrue(EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 10, speed: 2)],
                                   zoomSegments: []).hasEdits(sourceDuration: 10), "变速 = 已剪")
        XCTAssertTrue(EditDocument(clips: [EditClip(sourceStart: 1, sourceEnd: 10)],
                                   zoomSegments: []).hasEdits(sourceDuration: 10), "掐头 = 已剪")
    }

    /// 命名分流识别倒放/定格（Task 10a）：任一片段倒放或定格 → 剪辑痕迹。此前只看段数/
    /// 速度/首尾裁切，单段全程倒放被误判为「纯缩放」→ 导出命名分流错误。
    func testHasEditsRecognizesReversedAndFrozen() {
        XCTAssertTrue(EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 4, reversed: true)],
                                   zoomSegments: []).hasEdits(sourceDuration: 4), "单段全程倒放 = 已剪")
        XCTAssertTrue(EditDocument(clips: [EditClip(sourceStart: 4, sourceEnd: 4, frozenDuration: 1)],
                                   zoomSegments: []).hasEdits(sourceDuration: 4), "定格段 = 已剪")
        XCTAssertFalse(EditDocument.initial(duration: 4).hasEdits(sourceDuration: 4),
                       "单段全程原速、无定格/倒放 = 未剪")
    }

    // MARK: Codable

    func testEditDocumentCodableRoundtrip() throws {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 1, sourceEnd: 2, speed: 1.5)],
            zoomSegments: [ZoomSegment(start: 3, end: 4, level: 1.6, center: CGPoint(x: 0.5, y: 0.5))])
        let decoded = try JSONDecoder().decode(
            EditDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(decoded, document, "Codable 往返保值")
    }

    // MARK: 画面变换 scaleY/flipH（02.png 批次 A）

    func testTransformScaleYFlipValidateAndCodable() throws {
        var t = EditTransform(); t.scale = 2; t.scaleY = 0.5; t.flipH = true
        let v = t.validated
        XCTAssertEqual(v.scaleY ?? 0, 0.5, accuracy: 1e-9)
        XCTAssertTrue(v.flipH)
        XCTAssertFalse(v.isIdentity)
        // 旧草稿（无 scaleY/flipH 键）decode 不失败
        let legacy = #"{"scale":1.5,"offsetX":0.1,"offsetY":0,"rotationDegrees":0,"cornerRadius":0}"#
        let decoded = try JSONDecoder().decode(EditTransform.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.scaleY); XCTAssertFalse(decoded.flipH)
        // roundtrip 保留
        let data = try JSONEncoder().encode(v)
        let back = try JSONDecoder().decode(EditTransform.self, from: data)
        XCTAssertEqual(back, v)
        // scaleY 钳 0.1…4
        var wild = EditTransform(); wild.scaleY = 99
        XCTAssertEqual(wild.validated.scaleY ?? 0, 4, accuracy: 1e-9)
    }

    // MARK: 导出渲染——变换关键帧逐属性覆盖（02.png Task 6）

    func testEffectiveTransformOverridesPerProperty() throws {
        // 静态 scale=1.5 / offsetX=0.25 / offsetY=−0.5；关键帧 scale 0→2、scaleY
        // 0.5→1.5（帧挂 [0s, 2s]）。scale=0 经 validate 钳到 0.1 → 中点插值
        // (0.1+2)/2 = 1.05（≠ 静态 1.5，覆盖证明）。
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 10)],
            zoomSegments: [],
            keyframes: [
                EditKeyframe(outputTime: 0, scale: 0, scaleY: 0.5),
                EditKeyframe(outputTime: 2, scale: 2, scaleY: 1.5),
            ],
            transform: EditTransform(scale: 1.5, scaleY: nil, offsetX: 0.25, offsetY: -0.5))
        let mid = document.effectiveTransform(atOutputTime: 1)
        XCTAssertEqual(mid.scale, 1.05, accuracy: 1e-9, "scale 中点被关键帧插值覆盖（非静态 1.5）")
        // scaleY 独立插值：中点 (0.5+1.5)/2 = 1.0，与 scale（1.05）互不相扰
        XCTAssertEqual(try XCTUnwrap(mid.scaleY), 1.0, accuracy: 1e-9, "scaleY 独立插值")
        // 无帧属性保持静态值
        XCTAssertEqual(mid.offsetX, 0.25, accuracy: 1e-9, "offsetX 无帧 → 静态值")
        XCTAssertEqual(mid.offsetY, -0.5, accuracy: 1e-9)
        XCTAssertEqual(mid.rotationDegrees, 0, accuracy: 1e-9)
        XCTAssertEqual(mid.cornerRadius, 0, accuracy: 1e-9)
        XCTAssertFalse(mid.flipH)
        // 插值三态同口径：首帧前取首帧、末帧后取末帧
        XCTAssertEqual(document.effectiveTransform(atOutputTime: 0).scale, 0.1, accuracy: 1e-9)
        XCTAssertEqual(document.effectiveTransform(atOutputTime: 5).scale, 2, accuracy: 1e-9)
        // 无关键帧 → 恰为静态变换（渲染直通路径行为不变的面）
        let plain = EditDocument.initial(duration: 10)
        XCTAssertEqual(plain.effectiveTransform(atOutputTime: 1), plain.transform)
    }

    // MARK: 定格 / 倒放（02.png 复刻）

    func testFrozenAndReversedClipsMappingAndValidate() throws {
        // clips: [0,1) 原速 + frozen@1 (0.5s) + [1,2) reversed 原速 → 成片 2.5s
        let document = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5),
                    EditClip(sourceStart: 1, sourceEnd: 2, reversed: true)],
            zoomSegments: []))
        XCTAssertEqual(document.outputDuration, 2.5, accuracy: 1e-9)
        // frozen 段：输出 [1, 1.5) → 源恒 1
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 1.2)), 1, accuracy: 1e-9)
        // reversed 段：输出 1.5 → 源 2；输出 2.0 → 源 1.5（镜像）
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 1.5)), 2, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 2.0)), 1.5, accuracy: 1e-9)
        // 反演：源 1.75（reversed 段中点）→ 输出 1.75
        XCTAssertEqual(try XCTUnwrap(document.outputTime(forSourceTime: 1.75)), 1.75, accuracy: 1e-9)
        // 静音窗口 = [1, 1.5)（仅定格；倒放段音频反转出声——E 批 Task 6 有意变更）
        XCTAssertEqual(document.mutedOutputWindows().count, 1)
        XCTAssertEqual(document.mutedOutputWindows().first?.start ?? 0, 1, accuracy: 1e-9)
        XCTAssertEqual(document.mutedOutputWindows().last?.end ?? 0, 1.5, accuracy: 1e-9)
        // validate：定格时长过小丢弃；frozen 段速度强制 1
        let dropped = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 3, sourceEnd: 3, frozenDuration: 0.01)], zoomSegments: []))
        XCTAssertTrue(dropped.clips.isEmpty)
    }

    /// validate 同起点 frozen + 普通段并存（Task 5 既有；Task 10a 改为保序语义）：frozen 的
    /// 零长区间与任何区间恒不重叠——两者皆保留，顺序 = **作者顺序**（输入序），不再靠排序把
    /// frozen 提前。测试名沿用 Task 5（「frozen 不被重叠丢弃」）。
    func testValidateSameSourceStartKeepsFrozenFirst() {
        let document = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 1, sourceEnd: 5),
                    EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 1)],
            zoomSegments: []))
        XCTAssertEqual(document.clips, [
            EditClip(sourceStart: 1, sourceEnd: 5),
            EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 1),
        ], "同起点并存：frozen 不被重叠规则丢弃，作者顺序保留（普通段在前）")
        // 反过来写也按输入序保留
        let frozenFirst = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 1),
                    EditClip(sourceStart: 1, sourceEnd: 5)],
            zoomSegments: []))
        XCTAssertEqual(frozenFirst.clips, [
            EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 1),
            EditClip(sourceStart: 1, sourceEnd: 5),
        ])
    }

    /// validate 剔除与定格/倒放相邻的转场（Task 7 评审裁定）：合成帧不参与黑场/溶解
    /// 窗口合成，窗口若与合成段重叠会产出错误帧——相邻接缝的转场在 validate 丢弃，
    /// 不相邻的保留。
    func testValidateDropsTransitionsAdjacentToFrozenOrReversed() {
        // clips: [0,1) 普通 | frozen@1 | [1,2) 普通 | [2,3) 倒放 | [3,4) 普通
        // seam 1（frozen 左）、seam 2（frozen 右）、seam 3（reversed 左）、seam 4（reversed 右）
        // → 四条全与合成段相邻，全部剔除。
        let allAdjacent = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.5),
                    EditClip(sourceStart: 1, sourceEnd: 2),
                    EditClip(sourceStart: 2, sourceEnd: 3, reversed: true),
                    EditClip(sourceStart: 3, sourceEnd: 4)],
            zoomSegments: [],
            transitions: [1: EditTransition(kind: .black), 2: EditTransition(kind: .crossfade),
                           3: EditTransition(kind: .black), 4: EditTransition(kind: .crossfade)]))
        XCTAssertTrue(allAdjacent.transitions.isEmpty, "与 frozen/reversed 相邻的 seam 转场全部剔除")

        // 不相邻的 seam 保留：[0,1) | [1,2) | frozen@2 | [2,3)
        // seam 1（两侧皆普通）保留；seam 2（frozen 左）、seam 3（frozen 右）剔除。
        let mixed = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 1, sourceEnd: 2),
                    EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 0.5),
                    EditClip(sourceStart: 2, sourceEnd: 3)],
            zoomSegments: [],
            transitions: [1: EditTransition(kind: .black), 2: EditTransition(kind: .black),
                           3: EditTransition(kind: .crossfade)]))
        XCTAssertEqual(mixed.transitions.count, 1, "仅不相邻的 seam 1 保留")
        XCTAssertEqual(mixed.transitions[1]?.kind, .black, "seam 1 转场原样保留")
        XCTAssertNil(mixed.transitions[2], "seam 2（frozen 左）剔除")
        XCTAssertNil(mixed.transitions[3], "seam 3（frozen 右）剔除")

        // 纯普通文档：转场不受影响（零行为变化基座）
        let plain = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1), EditClip(sourceStart: 1, sourceEnd: 2)],
            zoomSegments: [],
            transitions: [1: EditTransition(kind: .crossfade)]))
        XCTAssertEqual(plain.transitions.count, 1, "纯普通文档转场不受影响")

        // 纯函数直测：seam 与 reversed 相邻 → true；两侧皆越界/皆普通 → false（seam 界
        // 检查归 validate 调用方，本函数只判相邻）
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1, reversed: true)]
        XCTAssertTrue(EditDocument.isSeamAdjacentToSynthesized(1, clips: clips), "seam 1 左侧 reversed")
        XCTAssertTrue(EditDocument.isSeamAdjacentToSynthesized(0, clips: clips), "seam 0 右侧 clips[0] reversed（界检查归调用方）")
        let plainClips = [EditClip(sourceStart: 0, sourceEnd: 1), EditClip(sourceStart: 1, sourceEnd: 2)]
        XCTAssertFalse(EditDocument.isSeamAdjacentToSynthesized(1, clips: plainClips), "两侧皆普通 → false")
        XCTAssertFalse(EditDocument.isSeamAdjacentToSynthesized(5, clips: plainClips), "越界 → false")
    }

    /// frozen 段 validate 归一（Task 5 派单）：frozen + 非退化区间与 sourceOwner
    /// 口径矛盾（outputTime(forSourceTime:) 会认领源时间）→ validate 归一 sourceEnd。
    func testValidateNormalizesFrozenSourceEnd() {
        let document = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 2, sourceEnd: 6, frozenDuration: 1)], zoomSegments: []))
        XCTAssertEqual(document.clips.count, 1)
        XCTAssertEqual(document.clips[0].sourceStart, 2, accuracy: 1e-9)
        XCTAssertEqual(document.clips[0].sourceEnd, 2, accuracy: 1e-9, "frozen 段 sourceEnd 归一 = sourceStart")
        XCTAssertEqual(document.clips[0].displayDuration, 1, accuracy: 1e-9, "时长仍归 frozenDuration")
        XCTAssertNil(document.outputTime(forSourceTime: 3), "归一后 frozen 段不认领源时间（同 sourceOwner 口径）")
    }

    func testEditClipLegacyJSONDecodes() throws {
        let legacy = #"[{"sourceStart":0,"sourceEnd":5,"speed":1}]"#
        let clips = try JSONDecoder().decode([EditClip].self, from: Data(legacy.utf8))
        XCTAssertNil(clips[0].frozenDuration); XCTAssertFalse(clips[0].reversed)
    }

    // MARK: 混合模式 / 配音槽（02.png 复刻 Task 4）+ 字段携带大清点

    /// 模型级大清点（review focus #1：漏一处携带点 = 下一次无关编辑静默抹空）：
    /// 草稿 → loadMediaInfo 装载 → 无关编辑（addSegment 只动 zoomSegments）→ 落盘草稿，
    /// blendMode/voiceover 与既有 scaleY/flipH/frozen/reversed/多属性关键帧全链路存活。
    @MainActor
    func testModelRoundtripCarriesAllNewFieldsThroughUnrelatedEdit() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlendVoiceoverCarry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("携带清点夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        // 预写草稿（模型 init 时草稿尚未存在 → clips 空 → loadMediaInfo 走完整 unpack 路径）
        var transform = EditTransform()
        transform.scale = 1.5; transform.scaleY = 0.7; transform.flipH = true
        let voiceover = EditVoiceover(fileName: "配音.m4a", volume: 0.8)
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 0.5, reversed: true),
                    EditClip(sourceStart: 0.5, sourceEnd: 1, frozenDuration: 0.3)],
            zoomSegments: [],
            keyframes: [EditKeyframe(outputTime: 0.2, volume: 0.4, scale: 2, offsetX: 0.1)],
            transform: transform, blendMode: .screen, voiceover: voiceover), for: item)

        await model.loadMediaInfo()
        XCTAssertEqual(model.blendMode, .screen, "装载面（loadMediaInfo unpack）携带 blendMode")
        XCTAssertEqual(model.voiceover, voiceover, "装载面携带 voiceover")
        XCTAssertEqual(model.transform.scaleY ?? 0, 0.7, accuracy: 1e-9)
        XCTAssertTrue(model.transform.flipH)
        XCTAssertEqual(model.clips.count, 2)
        XCTAssertEqual(model.keyframes.count, 1)

        // 无关编辑：只动 zoomSegments（applyEdit 统一闸 → 全字段落库）
        model.addSegment(at: 0.5)
        XCTAssertEqual(model.segments.count, 1, "无关编辑确已发生")

        XCTAssertEqual(model.blendMode, .screen, "无关编辑后 blendMode 存活")
        XCTAssertEqual(model.voiceover, voiceover, "无关编辑后 voiceover 存活")
        XCTAssertEqual(model.keyframes.first?.scale ?? 0, 2, accuracy: 1e-9, "多属性关键帧 scale 存活")
        XCTAssertEqual(model.keyframes.first?.offsetX ?? 0, 0.1, accuracy: 1e-9, "多属性关键帧 offsetX 存活")
        XCTAssertEqual(model.keyframes.first?.volume ?? 0, 0.4, accuracy: 1e-9, "关键帧 volume 存活")

        // 草稿面（saveDocument → currentDocument 携带面 → saveDraft validate 透传）
        let draft = vm.loadDraft(for: item, sourceDuration: 1.0)
        XCTAssertEqual(draft.blendMode, .screen, "草稿携带 blendMode")
        XCTAssertEqual(draft.voiceover, voiceover, "草稿携带 voiceover")
        XCTAssertEqual(draft.transform.scaleY ?? 0, 0.7, accuracy: 1e-9, "草稿携带 scaleY")
        XCTAssertTrue(draft.transform.flipH, "草稿携带 flipH")
        XCTAssertEqual(draft.clips.first?.reversed, true, "草稿携带 reversed")
        XCTAssertEqual(draft.clips.last?.frozenDuration ?? 0, 0.3, accuracy: 1e-9, "草稿携带 frozen")
        XCTAssertEqual(draft.keyframes.count, 1, "草稿携带关键帧")
        XCTAssertEqual(draft.keyframes.first?.scale ?? 0, 2, accuracy: 1e-9, "草稿携带多属性关键帧")
    }

    /// applyClipEdit 路径字段携带钉测（Task 4 评审盲区补充）：setClipSpeed 经
    /// applyClipEdit 统一闸（与 addSegment 的 applyEdit 闸不同路），blendMode 非
    /// normal 值必须在模型面与草稿面存活。
    @MainActor
    func testClipEditPathKeepsBlendMode() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipEditBlend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("混改速夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        model.blendMode = .screen
        model.setClipSpeed(at: 0, speed: 2)
        XCTAssertEqual(model.clips[0].speed, 2, accuracy: 1e-9, "变速确已发生")
        XCTAssertEqual(model.blendMode, .screen, "applyClipEdit 路径后 blendMode 存活")
        XCTAssertEqual(vm.loadDraft(for: item, sourceDuration: 1.0).blendMode, .screen, "草稿携带 blendMode")
    }

    /// 波纹删除关键帧**整帧保留**（既有 bug 修复钉测）：平移处曾用
    /// `EditKeyframe(outputTime:volume:)` 重建丢帧上其它属性——改为整帧保留只改 outputTime。
    func testRippleDeletePreservesKeyframePropertiesAndNewFields() {
        var transform = EditTransform()
        transform.scaleY = 0.7; transform.flipH = true
        let voiceover = EditVoiceover(fileName: "配音.m4a", volume: 0.8)
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 6)],
            zoomSegments: [],
            keyframes: [
                EditKeyframe(outputTime: 1, volume: 0.2),
                EditKeyframe(outputTime: 3, scale: 2, offsetX: 0.1), // 删除区间 [2,4) 内 → 丢
                EditKeyframe(outputTime: 5, volume: 0.9, scale: 1.25, scaleY: 1.5,
                             offsetX: -0.2, rotationDegrees: 45), // 右侧 → −2 平移，全属性保留
            ],
            transform: transform, blendMode: .multiply, voiceover: voiceover)
        let edited = document.removingOutputRange(lower: 2, upper: 4)
        XCTAssertEqual(edited.keyframes, [
            EditKeyframe(outputTime: 1, volume: 0.2),
            EditKeyframe(outputTime: 3, volume: 0.9, scale: 1.25, scaleY: 1.5,
                         offsetX: -0.2, rotationDegrees: 45),
        ], "波纹删除平移整帧保留——scale/scaleY/offsetX/rotation 不丢")
        XCTAssertEqual(edited.blendMode, .multiply, "波纹删除后 blendMode 仍在")
        XCTAssertEqual(edited.voiceover, voiceover, "波纹删除后 voiceover 仍在")
        XCTAssertEqual(edited.transform.scaleY ?? 0, 0.7, accuracy: 1e-9, "波纹删除后 scaleY 仍在")
        XCTAssertTrue(edited.transform.flipH, "波纹删除后 flipH 仍在")
    }

    /// 草稿重开全字段装载钉测（2026-11-22 修复）：init 曾只装 clips/segments——重开
    /// clips 非空的草稿时其余字段滞留默认值，下一次编辑落盘即以默认值抹盘。现 init
    /// 装载全部文档字段；loadMediaInfo 的 unpack 只护 clips.isEmpty 分支救不了本场景。
    @MainActor
    func testDraftReopenLoadsAllFieldsIntoModel() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DraftReopen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("重开夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        // 先落草稿（重开场景：草稿先于模型存在；clips 非空 → loadMediaInfo 分支跳过）
        var transform = EditTransform()
        transform.scale = 1.5; transform.scaleY = 0.7; transform.flipH = true
        let music = EditMusicTrack(bookmark: Data("书签".utf8), name: "配乐.mp3", volume: 0.5)
        let voiceover = EditVoiceover(fileName: "配音.m4a", volume: 0.8)
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 0.5, reversed: true),
                    EditClip(sourceStart: 0.5, sourceEnd: 1, frozenDuration: 0.3)],
            zoomSegments: [],
            sourceVolume: 0.8,
            backgroundMusic: music,
            keyframes: [EditKeyframe(outputTime: 0.2, volume: 0.4, scale: 2, offsetX: 0.1)],
            transform: transform, blendMode: .screen, voiceover: voiceover), for: item)
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo() // 镜像真实重开链路；clips 非空 → unpack 分支不执行

        XCTAssertEqual(model.clips.count, 2)
        XCTAssertEqual(model.sourceVolume, 0.8, accuracy: 1e-9, "init 装载 sourceVolume")
        XCTAssertEqual(model.backgroundMusic, music, "init 装载 backgroundMusic")
        XCTAssertEqual(model.keyframes.count, 1, "init 装载 keyframes")
        XCTAssertEqual(model.transform.scaleY ?? 0, 0.7, accuracy: 1e-9, "init 装载 transform.scaleY")
        XCTAssertTrue(model.transform.flipH, "init 装载 transform.flipH")
        XCTAssertEqual(model.blendMode, .screen, "init 装载 blendMode")
        XCTAssertEqual(model.voiceover, voiceover, "init 装载 voiceover")

        // 无关编辑后全字段存活 + 草稿回读仍含全字段（修复前：init 丢字段 → 落盘即抹）
        model.addSegment(at: 0.5)
        XCTAssertEqual(model.segments.count, 1, "无关编辑确已发生")
        XCTAssertEqual(model.blendMode, .screen, "无关编辑后 blendMode 存活")
        XCTAssertEqual(model.voiceover, voiceover, "无关编辑后 voiceover 存活")
        XCTAssertEqual(model.sourceVolume, 0.8, accuracy: 1e-9)
        XCTAssertEqual(model.backgroundMusic, music)
        XCTAssertEqual(model.keyframes.first?.scale ?? 0, 2, accuracy: 1e-9)
        let draft = vm.loadDraft(for: item, sourceDuration: 1.0)
        XCTAssertEqual(draft.blendMode, .screen, "草稿回读 blendMode")
        XCTAssertEqual(draft.voiceover, voiceover, "草稿回读 voiceover")
        XCTAssertEqual(draft.sourceVolume, 0.8, accuracy: 1e-9, "草稿回读 sourceVolume")
        XCTAssertEqual(draft.backgroundMusic, music, "草稿回读 backgroundMusic")
        XCTAssertEqual(draft.transform.scaleY ?? 0, 0.7, accuracy: 1e-9, "草稿回读 scaleY")
        XCTAssertTrue(draft.transform.flipH, "草稿回读 flipH")
        XCTAssertEqual(draft.clips.count, 2, "草稿回读 clips")
        XCTAssertEqual(draft.keyframes.count, 1, "草稿回读 keyframes")
        XCTAssertEqual(draft.zoomSegments.count, 1, "草稿回读无关编辑产物")
    }

    /// v5 草稿（frozen/reversed 时代，无 blendMode/voiceover 键）decode 不失败、默认值正确、
    /// 既有字段不受影响。
    func testDraftV5DecodesWithoutNewFields() throws {
        let v5JSON = """
        {"clips":[{"sourceStart":0,"sourceEnd":5,"speed":1,"frozenDuration":0.5,"reversed":false}],
        "zoomSegments":[],"sourceVolume":0.5,
        "keyframes":[{"outputTime":1.0,"volume":0.5,"scale":2.0}],
        "transitions":{"1":{"kind":"crossfade","duration":0.4}},
        "transform":{"scale":1.2,"scaleY":0.8,"flipH":true},
        "adjust":{"brightness":0.1,"contrast":1.1,"saturation":0.9}}
        """
        let decoded = try JSONDecoder().decode(EditDocument.self, from: Data(v5JSON.utf8))
        XCTAssertEqual(decoded.blendMode, .normal, "缺键 → 默认 normal")
        XCTAssertNil(decoded.voiceover, "缺键 → nil")
        XCTAssertEqual(decoded.clips.first?.frozenDuration ?? 0, 0.5, accuracy: 1e-9, "v5 既有字段不受影响")
        XCTAssertEqual(decoded.keyframes.first?.scale ?? 0, 2, accuracy: 1e-9)
        XCTAssertEqual(decoded.transform.scaleY ?? 0, 0.8, accuracy: 1e-9)
        XCTAssertTrue(decoded.transform.flipH)
        XCTAssertEqual(decoded.transitions[1]?.kind, .crossfade)
    }

    /// 主源升格纯函数（2026-12-19 媒体池平权设计）：nil 引用片段全部改写为升格 id、
    /// 主源条目插池首位、过 validate 收口；无 nil 引用 → 原样返回（幂等）。
    func testPromotingImplicitMainSourceRewritesClipsAndInsertsPoolEntryFirst() {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        let doc = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool])
        let promoted = doc.promotingImplicitMainSource(
            id: "main-x", name: "主源.mp4", bookmark: Data([1]))
        XCTAssertEqual(promoted.clips.map(\.sourceID), ["main-x", "pool-b"])
        XCTAssertEqual(promoted.mediaSources.first?.id, "main-x")
        XCTAssertEqual(promoted.mediaSources.count, 2)
        XCTAssertEqual(promoted.mediaSources.first?.name, "主源.mp4")
        let again = promoted.promotingImplicitMainSource(id: "main-y", name: "x", bookmark: Data())
        XCTAssertEqual(again.clips.map(\.sourceID), ["main-x", "pool-b"], "幂等：不重复升格")
        XCTAssertEqual(again.mediaSources.count, 2)
        XCTAssertEqual(again.mediaSources.first?.id, "main-x", "幂等：条目不再插入")
    }

    /// 池删除涟漪纯函数（2026-12-19 媒体池平权 Task 3）：引用片段按成品落位倒序
    /// 逐段 `removingOutputRange`（转场重定位/关键帧平移复用既有波纹删除钉测语义），
    /// 条目随后移除。id 不在池 → 原样返回（幂等）。
    func testRemovingSourceWithClipsRipplesReferencedClipsAndDropsEntry() {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        let doc = EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),                     // 主源 [0,1)
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"), // [1,2)
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"), // [2,3)
                EditClip(sourceStart: 1, sourceEnd: 2),                     // 主源 [3,4)
                EditClip(sourceStart: 2, sourceEnd: 3),                     // 主源 [4,5)
            ],
            zoomSegments: [],
            keyframes: [EditKeyframe(outputTime: 3.5, volume: 0.5)],          // 波纹平移 → 1.5
            transitions: [2: EditTransition(kind: .crossfade, duration: 0.5), // pool|pool → 丢弃
                          4: EditTransition(kind: .black, duration: 0.5)],    // main|main → 幸存
            mediaSources: [pool])

        let removed = doc.removingSourceWithClips(id: "pool-b")
        XCTAssertEqual(removed.clips.map(\.sourceID), [nil, nil, nil], "池源片段涟漪移除")
        XCTAssertEqual(removed.outputDuration, 3, accuracy: 1e-9)
        XCTAssertTrue(removed.mediaSources.isEmpty, "条目随片段移除")
        XCTAssertNil(removed.transitions[1], "与删除窗相交的旧缝 1 转场丢弃")
        XCTAssertNil(removed.transitions[3], "重映射外无残留")
        XCTAssertEqual(removed.transitions[2], doc.transitions[4],
                       "幸存转场（旧缝 4）重映射到新缝 2")
        XCTAssertEqual(removed.keyframes.first?.outputTime ?? -1, 1.5, accuracy: 1e-9,
                       "关键帧波纹平移（3.5 → 1.5）")
        // 幂等：id 不在池 → 原样返回
        XCTAssertTrue(removed.removingSourceWithClips(id: "pool-b").clips
            .elementsEqual(removed.clips))
    }

    /// 片段换位纯函数（2026-12-19 媒体池平权 Part 2 Task 6）：移除 from、按 to 插入；
    /// 接缝转场按两端片段原下标身份重映射——换位后仍相邻 → 新缝 max(newX,newY)，
    /// 断裂 → 丢弃（规格权威口径）。缩放段锚源时间自动跟随，不在此处理。
    func testMovingClipReordersAndRemapsAdjacentTransitions() {
        func doc(_ transitions: [Int: EditTransition]) -> EditDocument {
            EditDocument(
                clips: [EditClip(sourceStart: 0, sourceEnd: 1),      // A
                        EditClip(sourceStart: 1, sourceEnd: 2),      // B
                        EditClip(sourceStart: 2, sourceEnd: 3),      // C
                        EditClip(sourceStart: 3, sourceEnd: 4)],     // D
                zoomSegments: [],
                transitions: transitions, mediaSources: [])
        }
        let transitions = [1: EditTransition(kind: .crossfade, duration: 0.5),
                           2: EditTransition(kind: .black, duration: 0.5),
                           3: EditTransition(kind: .crossfade, duration: 0.3)]

        // ① C→首位 [C A B D]：A|B 仍相邻（新缝 2）幸存；B|C、C|D 断裂丢弃。
        let moved = doc(transitions).movingClip(from: 2, to: 0)
        XCTAssertEqual(moved.clips.map(\.sourceEnd), [3, 1, 2, 4], "顺序 C A B D")
        XCTAssertEqual(moved.transitions, [2: transitions[1]], "仅 A|B 幸存并重映射到新缝 2")

        // ② A、B 互换 [B A C D]：A|B 相邻（新缝 1）与 C|D 相邻（新缝 3）幸存；B|C 断裂。
        let swapped = doc(transitions).movingClip(from: 0, to: 1)
        XCTAssertEqual(swapped.clips.map(\.sourceEnd), [2, 1, 3, 4], "顺序 B A C D")
        XCTAssertEqual(swapped.transitions, [1: transitions[1], 3: transitions[3]],
                       "相邻接缝幸存、中间缝断裂")

        // ③ 越界 / from == to → 原文档（幂等）。
        let base = doc(transitions)
        XCTAssertEqual(base.movingClip(from: -1, to: 0), base)
        XCTAssertEqual(base.movingClip(from: 0, to: 4), base)
        XCTAssertEqual(base.movingClip(from: 1, to: 1), base)

        // ④ 换位往返：clips 还原、转场按幸存规则收敛（断裂缝不复活）。
        let roundtrip = base.movingClip(from: 2, to: 0).movingClip(from: 0, to: 2)
        XCTAssertEqual(roundtrip.clips, base.clips, "往返 clips 还原")
        XCTAssertEqual(roundtrip.transitions, [1: transitions[1]], "往返后转场按幸存规则收敛")
    }

    /// 来源片段插入成品轴任意位置（2026-12-20 媒体池拖放 Task 1）：镜像 freezing 三路
    /// 落位——缝插 / 段内经 splittingClip 断开插两半之间（倒放刀口镜像）/ 末尾追加；
    /// 边界 0.05s 免分割；定格段内 → 插定格块前；转场下标与关键帧右移复用
    /// insertingClip 内建。
    func testInsertingSourceWithSplitPlacementRules() {
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        func doc(_ transitions: [Int: EditTransition]) -> EditDocument {
            EditDocument(
                clips: [EditClip(sourceStart: 0, sourceEnd: 1),                     // A [0,1)
                        EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"), // B [1,2)
                        EditClip(sourceStart: 1, sourceEnd: 2)],                    // C [2,3)
                zoomSegments: [],
                transitions: transitions, mediaSources: [pool])
        }
        let newClip = EditClip(sourceStart: 0, sourceEnd: 0.5, sourceID: "pool-b")

        // ① 缝插（t 恰在 A|B 缝 = 1.0）：插到 B 前。
        let atSeam = doc([:]).insertingSourceWithSplit(newClip, atOutputTime: 1.0)
        XCTAssertEqual(atSeam.clips, [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 0, sourceEnd: 0.5, sourceID: "pool-b"),
            EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
            EditClip(sourceStart: 1, sourceEnd: 2),
        ])

        // ② 段内分割插（t = 1.5 在 B 内部 → B 断成 [0,0.5)+[0.5,1)，新片段插两半之间）。
        let inside = doc([:]).insertingSourceWithSplit(newClip, atOutputTime: 1.5)
        XCTAssertEqual(inside.clips.count, 5, "A + B 前半 + 新片段 + B 后半 + C")
        XCTAssertEqual(inside.clips[1].sourceStart, 0, "B 前半源起点")
        XCTAssertEqual(inside.clips[1].sourceEnd, 0.5, "B 前半源终点（刀口）")
        XCTAssertEqual(inside.clips[2], newClip, "新片段插两半之间")
        XCTAssertEqual(inside.clips[3].sourceStart, 0.5, "B 后半源起点（刀口）")

        // ③ 倒放段内部：刀口镜像（源 [0,1] 倒放，输出 0.5 → 源切点 0.5，前半 [0.5,1]）。
        let reversedDoc = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1, reversed: true),
                    EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool])
        let revInside = reversedDoc.insertingSourceWithSplit(newClip, atOutputTime: 0.5)
        XCTAssertEqual(revInside.clips[0].sourceStart, 0.5, "倒放前半播源尾部 [切点, sourceEnd)")
        XCTAssertEqual(revInside.clips[1].sourceID, "pool-b", "新片段插两半之间")
        XCTAssertEqual(revInside.clips[2].sourceEnd, 0.5, "倒放后半播 [sourceStart, 切点)")

        // ④ 末尾追加（t ≥ outputDuration）。
        let atEnd = doc([:]).insertingSourceWithSplit(newClip, atOutputTime: 5.0)
        XCTAssertEqual(atEnd.clips.count, 4)
        XCTAssertEqual(atEnd.clips.last?.sourceID, "pool-b")
        XCTAssertEqual(atEnd.clips.last?.sourceEnd, 0.5)

        // ⑤ 转场重排：缝 1 转场被分割点拆走（保留在新缝 2？——缝 1 在刀口左侧不动），
        //    缝 2（B|C）右移一位到缝 3。
        let withTransitions = doc([1: EditTransition(kind: .black, duration: 0.5),
                                   2: EditTransition(kind: .crossfade, duration: 0.5)])
            .insertingSourceWithSplit(newClip, atOutputTime: 1.5)
        XCTAssertEqual(withTransitions.transitions[1], EditTransition(kind: .black, duration: 0.5),
                       "刀口左侧缝不动")
        XCTAssertEqual(withTransitions.transitions[4], EditTransition(kind: .crossfade, duration: 0.5),
                       "B|C 缝经分割(+1)再插入(+1)右移到 4")

        // ⑥ 关键帧右移：插入点右侧的帧平移新增时长（0.5s）。
        let withKeyframe = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1)],
            zoomSegments: [], keyframes: [EditKeyframe(outputTime: 0.8, volume: 0.5)],
            mediaSources: [pool])
        let shifted = withKeyframe.insertingSourceWithSplit(newClip, atOutputTime: 0.2)
        XCTAssertEqual(shifted.keyframes.first?.outputTime ?? -1, 1.3, accuracy: 1e-9,
                       "插入点右侧关键帧右移新增时长")
    }
}

/// 模型链路钉测（剪辑 v2）：ZoomEditorModel 波纹删除/撤销栈/scrub-settle——真实 mp4
/// 夹具补齐 sourceDuration 后全链断言。
@MainActor
final class ClipEditModelTests: XCTestCase {
    func testRippleDeleteUndoRedoOnRealMovie() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipEditModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("波纹夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)

        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()
        XCTAssertEqual(model.sourceDuration, 1.0, accuracy: 0.05)
        XCTAssertEqual(model.clips.count, 1, "时长就绪后空文档置单 clip 全程")

        // 波纹删除成品 [0.1, 0.6) → 两 clip
        model.cutOutputRange(lower: 0.1, upper: 0.6)
        XCTAssertEqual(model.clips.count, 2)
        XCTAssertEqual(model.clips[0].sourceEnd, 0.1, accuracy: 1e-9)
        XCTAssertEqual(model.clips[1].sourceStart, 0.6, accuracy: 1e-9)
        XCTAssertEqual(model.outputDuration, 0.5, accuracy: 1e-9)
        XCTAssertTrue(model.canUndo)

        // 撤销/重做
        model.undo()
        XCTAssertEqual(model.clips.count, 1, "撤销回单 clip")
        model.redo()
        XCTAssertEqual(model.clips.count, 2)

        // 接缝移动：中间接缝（seamIndex 1）源 0.3 → 找回删除区
        model.moveSeam(at: 1, toSourceTime: 0.3)
        XCTAssertEqual(model.clips, [
            EditClip(sourceStart: 0, sourceEnd: 0.3),
            EditClip(sourceStart: 0.3, sourceEnd: 1.0),
        ])
        XCTAssertEqual(model.outputDuration, 1.0, accuracy: 1e-9, "找回删除区 → 成片复原")

        // scrub/seek 在成品轴（接缝找回后成片 = 1.0s）
        model.seek(to: 0.5)
        XCTAssertEqual(model.playhead, 0.5, accuracy: 1e-9)
        model.scrub(to: 0.9)
        XCTAssertEqual(model.playhead, 0.9, accuracy: 1e-9)

        // 调速：clip 0 → 2x → 成片 = 0.15 + 0.7 = 0.85
        model.setClipSpeed(at: 0, speed: 2)
        XCTAssertEqual(model.clips[0].speed, 2)
        XCTAssertEqual(model.outputDuration, 0.85, accuracy: 1e-9)
        model.seek(to: 0.99)
        XCTAssertEqual(model.playhead, 0.85, accuracy: 1e-9, "越界钳成片时长")

        // 草稿同步
        XCTAssertEqual(vm.loadDraft(for: item, sourceDuration: 1.0).clips, model.clips)
    }

    /// 时间线平移钳制按**成品轴**（2026-11-22 用户反馈：放大可滚出内容尽头）：
    /// 成片 0.5s、zoom 2 → 可视 0.25s，offset 上限 0.25（不得按源时长 1.0 放到 0.5）。
    func testTimelineOffsetClampsToOutputDuration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TimelineClamp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("钳制夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        model.cutOutputRange(lower: 0.1, upper: 0.6) // 成片 0.5s
        XCTAssertEqual(model.outputDuration, 0.5, accuracy: 1e-9)
        XCTAssertEqual(model.timelineDuration, 0.5, accuracy: 1e-9, "比例尺基准 = 成品时长")
        model.timelineOffset = 100
        model.timelineZoom = 2 // didSet 钳制
        XCTAssertEqual(model.timelineOffset, 0.25, accuracy: 1e-6,
                       "offset 上限 = 成片 − 可视（0.5 − 0.25）")
        model.timelineZoom = 1
        XCTAssertEqual(model.timelineOffset, 0, accuracy: 1e-9, "zoom=1 平移归零")
    }

    /// 写入口无变化去重（Task 10a）：编辑后文档 == 编辑前文档（validate 形态）→ 直接返回——
    /// 不压撤销栈、不清 redo、不落库、不存草稿。此前每次调用无条件 pushUndo + 落库 + 存草稿
    ///（frozen 邻接缝拖拽每个鼠标事件一次）。两条写入口（applyClipEdit / applyEdit）各验一次；
    /// 草稿面比较 mtime（内容相同不能区分——文档本就没变，重写后内容照样相同）。
    func testNoOpEditDoesNotPushUndoOrClearRedo() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoOpDedup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("无变化去重夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        let draftURL = RecordingListViewModel.draftURL(for: url)
        func draftMtime() -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: draftURL.path))?[.modificationDate] as? Date
        }

        // 真实编辑（applyClipEdit 路径）：波纹删除 [0.1, 0.6) → 两 clip；撤销 → 单 clip、redo 可用
        model.cutOutputRange(lower: 0.1, upper: 0.6)
        let edited = model.clips
        XCTAssertEqual(edited.count, 2)
        model.undo()
        XCTAssertEqual(model.clips.count, 1)
        XCTAssertTrue(model.canRedo)

        // 无效编辑：片尾接缝移到它已在的位置 → 文档不变 → 不入栈、不清 redo、不重写草稿
        let tail = model.clips[0].sourceEnd
        let mtimeBefore = draftMtime()
        XCTAssertNotNil(mtimeBefore, "草稿应已落盘（loadMediaInfo/undo 皆存过）——缺失要让 mtime 比较响亮失败而非 nil == nil 空过")
        model.moveSeam(at: 1, toSourceTime: tail)
        XCTAssertEqual(model.clips.count, 1)
        XCTAssertTrue(model.canRedo, "无变化编辑不清 redo")
        XCTAssertEqual(draftMtime(), mtimeBefore, "无变化编辑不重写草稿")
        model.redo()
        XCTAssertEqual(model.clips, edited, "redo 仍恢复那次真实编辑的结果")

        // 无效编辑（applyEdit 路径）：同位置同参数 addSegment 重叠被 validate 丢弃 → 文档不变
        model.addSegment(at: 0.5)
        XCTAssertEqual(model.segments.count, 1)
        let mtimeBeforeDropped = draftMtime()
        XCTAssertNotNil(mtimeBeforeDropped, "草稿应已落盘（首次 addSegment 存过）")
        model.addSegment(at: 0.5)
        XCTAssertEqual(model.segments.count, 1)
        XCTAssertEqual(draftMtime(), mtimeBeforeDropped, "被丢弃的 addSegment 不重写草稿")
        model.undo()
        XCTAssertEqual(model.segments.count, 0,
                       "一次 undo 直接回到首次 addSegment 之前——被丢弃的那次未入栈")
    }
}

/// 真实 mp4 夹具工厂（编辑器模型级钉测共用）：30fps 320×180 纯色视频，缺省 1s；
/// `seconds` 可延长（变换关键帧钉测的 1/2/3s 播放头落点需在成片时长内——seek 越界会
/// 被钳到片尾，1s 夹具下 @1 与 @3 撞成同一落点）。
@MainActor
enum EditorMovieFixture {
    static func makeMovie(at url: URL, seconds: TimeInterval = 1) async throws {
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
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            var pixelBuffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(
                kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, nil, &pixelBuffer),
                kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixelBuffer)
            XCTAssertTrue(adaptor.append(
                buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)),
                "夹具帧 \(frame) 写入失败：\(String(describing: writer.error))")
        }
        input.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        XCTAssertEqual(writer.status, .completed)
    }
}

/// 音量关键帧钉测（剪映对齐·批次 4c-2 Task A）：validate 规整、插值三态、波纹删除
/// 平移、v3 草稿兼容解码、模型级添加-拖动-删除-撤销全链。
final class KeyframeTests: XCTestCase {
    func testValidateSortsClampsDedupes() {
        let validated = EditKeyframe.validate([
            EditKeyframe(outputTime: 2, volume: 2), // 钳 1
            EditKeyframe(outputTime: -1, volume: 0.5), // 负时间丢弃
            EditKeyframe(outputTime: 1, volume: 0.3),
            EditKeyframe(outputTime: 1 + 5e-7, volume: 0.9), // 去重保留先者
            EditKeyframe(outputTime: .nan, volume: 0.5), // 丢弃
        ])
        XCTAssertEqual(validated, [
            EditKeyframe(outputTime: 1, volume: 0.3),
            EditKeyframe(outputTime: 2, volume: 1),
        ])
    }

    /// Q3（快赢批）：offset 关键帧钳制与 `EditTransform.validated` 同步扩到 ±2。
    func testKeyframeClampOffsetRangeExtendsToTwo() {
        XCTAssertEqual(EditKeyframe.clamp(1.5, for: .offsetX), 1.5, accuracy: 1e-9, "±1.5 保留")
        XCTAssertEqual(EditKeyframe.clamp(-1.5, for: .offsetY), -1.5, accuracy: 1e-9)
        XCTAssertEqual(EditKeyframe.clamp(2.5, for: .offsetX), 2, accuracy: 1e-9, "超出 ±2 钳 ±2")
        XCTAssertEqual(EditKeyframe.clamp(-3, for: .offsetY), -2, accuracy: 1e-9)
    }

    func testVolumeInterpolationThreeStates() throws {
        let keyframes = [
            EditKeyframe(outputTime: 1, volume: 0.2),
            EditKeyframe(outputTime: 3, volume: 0.8),
        ]
        XCTAssertEqual(try XCTUnwrap(EditKeyframe.volume(atOutputTime: 0, keyframes: keyframes)),
                       0.2, accuracy: 1e-9, "首帧前 = 首帧值")
        XCTAssertEqual(try XCTUnwrap(EditKeyframe.volume(atOutputTime: 2, keyframes: keyframes)),
                       0.5, accuracy: 1e-9, "帧间线性")
        XCTAssertEqual(try XCTUnwrap(EditKeyframe.volume(atOutputTime: 9, keyframes: keyframes)),
                       0.8, accuracy: 1e-9, "末帧后 = 末帧值")
        XCTAssertNil(EditKeyframe.volume(atOutputTime: 2, keyframes: []), "空集 nil → 回退自动淡")
    }

    func testRippleDeleteShiftsKeyframes() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 10)],
            zoomSegments: [],
            keyframes: [
                EditKeyframe(outputTime: 1, volume: 0.1),
                EditKeyframe(outputTime: 3, volume: 0.5), // 删除区间 [2,4) 内 → 丢
                EditKeyframe(outputTime: 6, volume: 0.9), // 右侧 → −2 平移
            ])
        let edited = document.removingOutputRange(lower: 2, upper: 4)
        XCTAssertEqual(edited.keyframes, [
            EditKeyframe(outputTime: 1, volume: 0.1),
            EditKeyframe(outputTime: 4, volume: 0.9),
        ])
    }

    func testV3DraftDecodesWithEmptyKeyframes() throws {
        let v3JSON = #"{"clips":[{"sourceStart":0,"sourceEnd":5,"speed":1}],"zoomSegments":[],"sourceVolume":0.5}"#
        let decoded = try JSONDecoder().decode(EditDocument.self, from: Data(v3JSON.utf8))
        XCTAssertEqual(decoded.keyframes, [], "v3 缺字段 → 空关键帧")
        XCTAssertEqual(decoded.sourceVolume, 0.5)
    }

    func testKeyframeMultiPropertyValidateAndInterpolation() {
        let frames = EditKeyframe.validate([
            EditKeyframe(outputTime: 2),                          // 全 nil → 丢
            EditKeyframe(outputTime: 1, scale: 9),                // 钳 4
            EditKeyframe(outputTime: 0, volume: 0.2),
            EditKeyframe(outputTime: 0.5, rotationDegrees: 200),  // 钳 180
        ])
        XCTAssertEqual(frames.count, 3)
        // brief 原文为 frames[0]；validate 按 outputTime 升序排序（规格不变）→ 旋转帧落
        // 下标 1（下标 0 = t0 音量帧），逐字断言不可能通过，故修正下标
        XCTAssertEqual(frames[1].rotationDegrees ?? 0, 180, accuracy: 1e-9)
        // volume 仅 0 处一帧 → 首帧前/后取首帧值
        XCTAssertEqual(EditKeyframe.value(of: .volume, atOutputTime: 0.5, keyframes: frames) ?? 0,
                       0.2, accuracy: 1e-9)
        // scale 仅 1s 处一帧 → t=2 取末帧
        XCTAssertEqual(EditKeyframe.value(of: .scale, atOutputTime: 2, keyframes: frames) ?? 0,
                       4, accuracy: 1e-9)
        // 无 scaleY 帧 → nil
        XCTAssertNil(EditKeyframe.value(of: .scaleY, atOutputTime: 0.5, keyframes: frames))
    }
    func testKeyframeLegacyVolumeJSONDecodes() throws {
        let legacy = #"[{"outputTime":1.0,"volume":0.5}]"#
        let frames = try JSONDecoder().decode([EditKeyframe].self, from: Data(legacy.utf8))
        XCTAssertEqual(frames.first?.volume ?? 0, 0.5, accuracy: 1e-9)
        XCTAssertNil(frames.first?.scale)
    }
}

/// 关键帧模型链钉测（真实 mp4 夹具）：添加-拖动-删除-撤销全链。
@MainActor
final class KeyframeModelTests: XCTestCase {
    func testAddMoveRemoveUndoOnRealMovie() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyframeModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("关键帧夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)

        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        model.addKeyframe(at: 0.4, volume: 0.3)
        XCTAssertEqual(model.keyframes, [EditKeyframe(outputTime: 0.4, volume: 0.3)])

        // 拖动（按原时间寻址；重排后下标漂移不影响）
        model.moveKeyframe(fromOriginalTime: 0.4, to: 0.7, volume: 0.9)
        XCTAssertEqual(model.keyframes, [EditKeyframe(outputTime: 0.7, volume: 0.9)])

        // 删除 + 撤销
        model.removeKeyframe(at: 0)
        XCTAssertEqual(model.keyframes, [])
        XCTAssertTrue(model.canUndo)
        model.undo()
        XCTAssertEqual(model.keyframes, [EditKeyframe(outputTime: 0.7, volume: 0.9)], "撤销恢复删除前")

        // 草稿同步
        XCTAssertEqual(vm.loadDraft(for: item, sourceDuration: 1.0).keyframes,
                       model.keyframes, "关键帧随草稿落盘")
    }

    /// 评审 I2：音频车道操作只作用于 `volume != nil` 的帧；同刻补音量帧并入既有变换帧
    ///（不再 append 被 validate 同刻去重静默吞掉）。
    func testAudioLaneOnlyTouchesVolumeFramesAndMergesAtSameTime() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioLaneKeyframes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("音频车道关键帧夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        // 0.4s 打一个纯变换帧（scale）
        model.seek(to: 0.4)
        model.toggleTransformKeyframe(.scale)
        XCTAssertEqual(model.keyframes, [EditKeyframe(outputTime: 0.4, scale: 1)])

        // 同刻加音量帧 → 并入同一帧（scale 与 volume 共存；不产生第二帧被去重吞掉）
        model.addKeyframe(at: 0.4, volume: 0.6)
        XCTAssertEqual(model.keyframes, [EditKeyframe(outputTime: 0.4, volume: 0.6, scale: 1)],
                       "同刻 add volume 并入既有变换帧")

        // 0.7s 再打一个纯变换帧（rotation；volume nil）
        model.seek(to: 0.7)
        model.toggleTransformKeyframe(.rotationDegrees)
        let rotationIndex = try XCTUnwrap(
            model.keyframes.firstIndex { abs($0.outputTime - 0.7) < 1e-6 })
        XCTAssertNil(model.keyframes[rotationIndex].volume)

        // 拖动/删除纯变换帧 → 音频车道操作不得命中（模型层防御；UI 也已过滤）
        model.moveKeyframe(fromOriginalTime: 0.7, to: 0.9, volume: 0.2)
        XCTAssertEqual(model.keyframes.map(\.outputTime), [0.4, 0.7], "纯变换帧不可被拖动")
        XCTAssertNil(model.keyframes[rotationIndex].volume, "拖动不改写为音量帧")
        model.removeKeyframe(at: rotationIndex)
        XCTAssertEqual(model.keyframes.count, 2, "纯变换帧不可被音频车道删除")

        // 几何层过滤：只有音量帧进入音频车道（带回原数组下标）
        let entries = ZoomTimelineCanvas.volumeKeyframeEntries(model.keyframes)
        XCTAssertEqual(entries.map(\.index), [0], "纯变换帧不画/不可命中")
        XCTAssertEqual(entries.first?.keyframe.volume ?? 0, 0.6, accuracy: 1e-9)
        XCTAssertEqual(entries.first?.keyframe.scale ?? 0, 1, accuracy: 1e-9,
                       "同帧上的变换属性原样保留")
    }
}

/// 转场钉测（剪映对齐·批次 4c-2 Task B/C）：validate、窗口映射、黑场增益、波纹删除
/// 重定位、接缝移动保持。
final class TransitionTests: XCTestCase {
    func testValidateDropsInvalidSeamsAndClampsDuration() {
        let document = EditDocument.validate(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1), EditClip(sourceStart: 1, sourceEnd: 2)],
            zoomSegments: [],
            transitions: [
                0: EditTransition(kind: .black), // 片头缝无效 → 丢
                1: EditTransition(kind: .black, duration: 9), // 钳 2s
                2: EditTransition(kind: .crossfade), // 片尾缝（=clips.count）无效 → 丢
            ]))
        XCTAssertEqual(document.transitions.count, 1)
        XCTAssertEqual(document.transitions[1], EditTransition(kind: .black, duration: 2))
    }

    func testTransitionStateWindowAndProgress() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1), EditClip(sourceStart: 1, sourceEnd: 2)],
            zoomSegments: [],
            transitions: [1: EditTransition(kind: .crossfade, duration: 0.4)])
        // 边界 = 1.0；窗口 [0.8, 1.2)
        XCTAssertNil(document.transitionState(atOutputTime: 0.7), "窗口外")
        XCTAssertEqual(try XCTUnwrap(document.transitionState(atOutputTime: 0.8)).progress, 0,
                       accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(document.transitionState(atOutputTime: 1.0)).progress, 0.5,
                       accuracy: 1e-9, "边界中点 progress=0.5")
        XCTAssertNil(document.transitionState(atOutputTime: 1.2), "窗口右界开区间")
        XCTAssertEqual(try XCTUnwrap(document.transitionState(atOutputTime: 1.0)).kind, .crossfade)
    }

    func testBlackGainCurve() {
        // 窗口 [0.8, 1.2)，d=0.4
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1), EditClip(sourceStart: 1, sourceEnd: 2)],
            zoomSegments: [],
            transitions: [1: EditTransition(kind: .black, duration: 0.4)])
        XCTAssertEqual(document.blackTransitionGain(atOutputTime: 0.8), 1, accuracy: 1e-9)
        // 平台段：中点 ±20% 窗口持续全黑（线性 0.5 → 平台后 smoothstep ≈0.316）
        XCTAssertEqual(document.blackTransitionGain(atOutputTime: 1.0), 0, accuracy: 1e-9)
        let gainAtP25 = document.blackTransitionGain(atOutputTime: 0.9)
        XCTAssertGreaterThan(gainAtP25, 0.2, "平台外开始回升")
        XCTAssertLessThan(gainAtP25, 0.5, "smoothstep 比线性低（黑保持更久）")
        XCTAssertEqual(document.blackTransitionGain(atOutputTime: 0.5), 1, "窗口外恒 1")
        // 平台内（p=0.45 → linear 0.1 ≤ 0.2 → 全黑）
        XCTAssertEqual(document.blackTransitionGain(atOutputTime: 0.98), 0, accuracy: 1e-9)
    }

    func testRippleDeleteDropsCrossedTransitionAndKeepsShiftedSeam() {
        // 三 clip：缝在 1.0 与 2.0；转场挂缝 2（边界 2.0，d=0.4 → 窗口 [1.8, 2.2)）
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 1, sourceEnd: 2),
                    EditClip(sourceStart: 2, sourceEnd: 3)],
            zoomSegments: [],
            transitions: [2: EditTransition(kind: .black, duration: 0.4)])
        // 删除 [1.4, 1.6)：不触及转场窗口 [1.8, 2.2)（1.6 < 1.8）；新边界 1.8 → 缝保持
        let kept = document.removingOutputRange(lower: 1.4, upper: 1.6)
        XCTAssertEqual(kept.transitions.count, 1, "未相交 → 保留")
        XCTAssertEqual(kept.transitions.values.first?.kind, .black)
        // 删除 [2.1, 2.3)：与窗口 [1.75, 2.25) 相交 → 丢弃
        let dropped = document.removingOutputRange(lower: 2.1, upper: 2.3)
        XCTAssertTrue(dropped.transitions.isEmpty, "跨越转场窗口 → 删除")
    }

    func testMovingSeamKeepsTransitionAtSameIndex() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1), EditClip(sourceStart: 1, sourceEnd: 2)],
            zoomSegments: [],
            transitions: [1: EditTransition(kind: .crossfade)])
        let moved = document.movingSeam(at: 1, toSourceTime: 1.5)
        XCTAssertEqual(moved?.transitions[1], EditTransition(kind: .crossfade))
    }

    /// 转场时长档位钳制（init 内 0.2…2s）。
    func testTransitionDurationClamp() throws {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1), EditClip(sourceStart: 1, sourceEnd: 2)],
            zoomSegments: [],
            transitions: [1: EditTransition(kind: .black, duration: 9)])
        let clamped = try XCTUnwrap(document.transitions[1]).duration
        XCTAssertEqual(clamped, 2, accuracy: 1e-9, "超上限钳 2s")
        let small = EditTransition(kind: .crossfade, duration: 0.05)
        XCTAssertEqual(small.duration, 0.2, accuracy: 1e-9, "低于下限钳 0.2s")
    }

    func testV3DraftDecodesWithoutTransitions() throws {
        let v3JSON = #"{"clips":[{"sourceStart":0,"sourceEnd":5,"speed":1}],"zoomSegments":[]}"#
        let decoded = try JSONDecoder().decode(EditDocument.self, from: Data(v3JSON.utf8))
        XCTAssertTrue(decoded.transitions.isEmpty)
    }

    func testCodableRoundtripWithTransitions() throws {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1), EditClip(sourceStart: 1, sourceEnd: 2)],
            zoomSegments: [],
            transitions: [1: EditTransition(kind: .crossfade, duration: 0.7)])
        let decoded = try JSONDecoder().decode(EditDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(decoded.transitions, document.transitions, "Int 键字典往返保值")
    }

    /// 溶解对侧源时间映射（纯函数）：前半取右 clip 头部、后半取左 clip 尾部。
    func testCrossfadeOtherSourceTime() throws {
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1), EditClip(sourceStart: 1, sourceEnd: 2)]
        let windows = OfflineZoomRenderer.transitionWindows(
            clips: clips, transitions: [1: EditTransition(kind: .crossfade, duration: 0.4)])
        let window = windows[0]
        // 窗口 [0.8, 1.2) 边界 1.0：t=0.8 → 右 clip 源 1.0；t=0.9 → 1.05
        XCTAssertEqual(
            try XCTUnwrap(OfflineZoomRenderer.crossfadeOtherSourceTime(t: 0.8, window: window, clips: clips)),
            1.0, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(OfflineZoomRenderer.crossfadeOtherSourceTime(t: 0.9, window: window, clips: clips)),
            1.1, accuracy: 1e-9)
        // 后半：t=1.1 → 左 clip 源 0.9（取尾部）
        XCTAssertEqual(
            try XCTUnwrap(OfflineZoomRenderer.crossfadeOtherSourceTime(t: 1.1, window: window, clips: clips)),
            0.9, accuracy: 1e-9)
    }
}

/// 选中下标钳制钉测（2026-11-22 右键崩溃回归）：波纹删除缩短 clips 后，过期
/// selectedClipIndex 必须被置 nil——否则 SwiftUI Binding 差分评估越界崩溃。
@MainActor
final class SelectionClampTests: XCTestCase {
    func testRippleDeleteClampsSelectedClipIndex() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SelectionClamp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("选中钳制夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        // 两 clip，选中第二个（下标 1）
        model.cutOutputRange(lower: 0.1, upper: 0.6)
        XCTAssertEqual(model.clips.count, 2)
        model.selectedClipIndex = 1
        XCTAssertEqual(model.clips.indices.contains(1), true)

        // 再删除第二个 clip 的整个成品区间 → clips 变 1 → 选中失效置 nil
        model.cutOutputRange(lower: 0.1, upper: 0.5)
        XCTAssertEqual(model.clips.count, 1, "第二个 clip 整段被删")
        XCTAssertNil(model.selectedClipIndex, "过期下标必须置 nil（防 Binding 越界）")
        XCTAssertFalse(model.clips.indices.contains(1))
    }
}

/// 转场循环钉测（批次 4c-2 无鼠标通道）：播放头最近接缝寻址 + 无→黑场→溶解→无 循环。
@MainActor
final class TransitionCycleTests: XCTestCase {
    func testCycleAndNearestSeamOnRealMovie() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TransitionCycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("转场循环夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        // 建 3 clip（缝 1 = 0.1、缝 2 = 0.3、缝 3 = 0.4）
        model.cutOutputRange(lower: 0.1, upper: 0.6)
        model.cutOutputRange(lower: 0.3, upper: 0.4) // 尾段 0.1s > 最短源长 → 保留
        XCTAssertEqual(model.clips.count, 3)

        // 播放头在缝 2 附近（0.32）→ 最近缝 2（缝边界 0.1 / 0.3 / 0.4）
        model.seek(to: 0.32)
        XCTAssertEqual(model.nearestSeam(toOutputTime: 0.32), 2)
        XCTAssertEqual(model.transitionLabelAtPlayhead, "无")

        // 循环：无 → 黑场 → 溶解 → 无
        XCTAssertEqual(model.cycleTransitionNearPlayhead(), .black)
        XCTAssertEqual(model.transitions[2]?.kind, .black)
        XCTAssertEqual(model.cycleTransitionNearPlayhead(), .crossfade)
        XCTAssertEqual(model.transitions[2]?.kind, .crossfade)
        XCTAssertNil(model.cycleTransitionNearPlayhead(), "第三次循环 = 移除")
        XCTAssertNil(model.transitions[2])
        // 缝 1 未被误伤
        XCTAssertNil(model.transitions[1])
    }

    /// 评审 M3：⇧⌘T 的近缝寻址须跳过与定格/倒放相邻的接缝（validate 会静默剔除其
    /// 转场，UI 接缝把手已过滤——键盘路径对齐）。
    func testNearestSeamSkipsSeamsAdjacentToSynthesized() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NearestSeamSynth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("近缝合成夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        model.cutOutputRange(lower: 0.1, upper: 0.5) // [0,0.1)+[0.5,1.0)，内部缝 1 @0.1
        model.seek(to: 0.05)
        model.freezeAtPlayhead(duration: 1) // 在 clip0 中间定格 → 缝 1、2 与定格相邻
        XCTAssertEqual(model.clips.count, 4)
        XCTAssertEqual(model.clips[1].frozenDuration, 1, "夹具：定格段在下标 1")
        // 最近边界是缝 1 @0.05，但其右侧是定格 → 跳过；缝 2 @1.05 左侧定格 → 跳过；
        // 唯一符合的缝 3 @1.10。
        XCTAssertEqual(model.nearestSeam(toOutputTime: 0.05), 3,
                       "与定格相邻的缝不得被 ⇧⌘T 命中")
        XCTAssertEqual(model.cycleTransitionNearPlayhead(), .black,
                       "循环作用在合格缝 3")
        XCTAssertEqual(model.transitions[3]?.kind, .black)
        XCTAssertNil(model.transitions[1], "合成邻接缝不落转场")
        XCTAssertNil(model.transitions[2])
    }

    /// E 批 Task 2：setTransitionKind——种类设置/替换（不叠加）与 nil 移除；
    /// 左栏转场面板与后续 C 批共用入口。
    func testSetTransitionKindReplacesAndRemoves() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SetTransitionKind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("设转场夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        // 两片段文档（唯一内部缝 1 @0.1）
        model.cutOutputRange(lower: 0.1, upper: 0.6)
        XCTAssertEqual(model.clips.count, 2)

        model.setTransitionKind(at: 1, .black)
        XCTAssertEqual(model.transitions[1]?.kind, .black)
        // 替换不叠加：同缝再设 → 种类变更，仍只有一个转场
        model.setTransitionKind(at: 1, .crossfade)
        XCTAssertEqual(model.transitions[1]?.kind, .crossfade)
        // nil = 移除
        model.setTransitionKind(at: 1, nil)
        XCTAssertNil(model.transitions[1])
    }

    /// E 批 Task 2：单片段文档无内部接缝——nearestSeam 返回 nil（面板据此置灰），
    /// 直接调用 setTransitionKind 也不崩溃、transitions 保持空（validate 丢弃越界缝）。
    func testTransitionPanelSingleClipHasNoSeam() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SingleClipSeam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("单片段转场夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        XCTAssertEqual(model.clips.count, 1, "夹具：未剪切的初始文档为单片段")
        XCTAssertNil(model.nearestSeam(toOutputTime: model.playhead))
        model.setTransitionKind(at: 1, .black)
        XCTAssertTrue(model.transitions.isEmpty, "越界缝转场被 validate 丢弃")
    }
}

/// 多转场共存钉测（2026-11-22「无法同时在多个删除点上做转场」回归）：
/// clipsDocument 曾漏带 transitions——applyClipEdit 从空转场文档读改写回，加 B 抹 A。
@MainActor
final class MultiTransitionTests: XCTestCase {
    func testMultipleTransitionsCoexistThroughModel() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MultiTransition-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("多转场夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        // 三个 clip（缝 1、缝 2）
        model.cutOutputRange(lower: 0.1, upper: 0.5)
        model.cutOutputRange(lower: 0.3, upper: 0.4)
        XCTAssertEqual(model.clips.count, 3)

        // 两个删除点分别加转场 → 必须共存
        model.addTransition(at: 1, kind: .black)
        XCTAssertEqual(model.transitions[1]?.kind, .black)
        model.addTransition(at: 2, kind: .crossfade)
        XCTAssertEqual(model.transitions[2]?.kind, .crossfade)
        XCTAssertEqual(model.transitions[1]?.kind, .black, "加 B 后 A 必须仍在")

        // 草稿同步（两转场都在）
        let draft = vm.loadDraft(for: item, sourceDuration: 1.0)
        XCTAssertEqual(draft.transitions[1]?.kind, .black)
        XCTAssertEqual(draft.transitions[2]?.kind, .crossfade)

        // 改 A 时长不影响 B
        model.setTransitionDuration(at: 1, duration: 1.5)
        let transitionA = try XCTUnwrap(model.transitions[1])
        XCTAssertEqual(transitionA.duration, 1.5, accuracy: 1e-9)
        XCTAssertEqual(model.transitions[2]?.kind, .crossfade)
    }

    func testNearestSeamExcludesTailBoundary() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NearestSeam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("近缝夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        model.cutOutputRange(lower: 0.1, upper: 0.5) // 两 clip，内部缝边界 0.1

        model.seek(to: 0.9) // 播放头在片尾附近
        XCTAssertEqual(model.nearestSeam(toOutputTime: 0.9), 1,
                       "片尾缝不参与——最近内部缝兜底")
        model.seek(to: 0.3)
        XCTAssertEqual(model.nearestSeam(toOutputTime: 0.3), 1)
    }
}


/// 画面变换 + 分割/删除钉测（剪映 02.png 编辑器复刻）。
final class TransformSplitTests: XCTestCase {
    func testTransformValidateAndCodable() throws {
        let wild = EditTransform(scale: 99, offsetX: -9, offsetY: 9,
                                 rotationDegrees: 999, cornerRadius: 5).validated
        XCTAssertEqual(wild.scale, 4, accuracy: 1e-9)
        // 快赢批 Q3：offset 量程 ±1 → ±2（野值钳到新界；钳到界的语义不变）
        XCTAssertEqual(wild.offsetX, -2, accuracy: 1e-9)
        XCTAssertEqual(wild.offsetY, 2, accuracy: 1e-9)
        XCTAssertEqual(wild.rotationDegrees, 180, accuracy: 1e-9)
        XCTAssertEqual(wild.cornerRadius, 0.5, accuracy: 1e-9)
        XCTAssertTrue(EditTransform().isIdentity)
        XCTAssertFalse(EditTransform(scale: 1.5).isIdentity)

        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 5)], zoomSegments: [],
            transform: EditTransform(scale: 1.4, rotationDegrees: 12, cornerRadius: 0.1))
        let decoded = try JSONDecoder().decode(EditDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(decoded.transform, document.transform, "Codable 往返保值")
        // 旧草稿（无 transform 键）→ identity
        let legacy = try JSONDecoder().decode(EditDocument.self,
                                              from: Data(#"{"clips":[],"zoomSegments":[]}"#.utf8))
        XCTAssertTrue(legacy.transform.isIdentity)
    }

    /// Q3（快赢批）：offset 量程 ±1 → ±2——alignTransform 的带符号 margin = (1−scale)/2
    /// 在 scale 4 时为 ±1.5，±1 量程下被钳饱和（贴边失败，400% 档可达）。
    /// ±1.5 保留、±2.5 钳 ±2；scale/scaleY/rotation/cornerRadius 不变。
    func testTransformOffsetRangeExtendsToTwo() throws {
        var wide = EditTransform()
        wide.offsetX = 1.5
        wide.offsetY = -1.5
        let kept = wide.validated
        XCTAssertEqual(kept.offsetX, 1.5, accuracy: 1e-9, "±1.5 保留（scale 4 对齐可达）")
        XCTAssertEqual(kept.offsetY, -1.5, accuracy: 1e-9)
        var wild = EditTransform()
        wild.offsetX = 2.5
        wild.offsetY = -2.5
        let clamped = wild.validated
        XCTAssertEqual(clamped.offsetX, 2, accuracy: 1e-9, "超出 ±2 钳 ±2")
        XCTAssertEqual(clamped.offsetY, -2, accuracy: 1e-9)
        XCTAssertEqual(clamped.scale, 1, accuracy: 1e-9, "其余属性不受影响")
        XCTAssertNil(clamped.scaleY)
    }
}

@MainActor
final class SplitDeleteModelTests: XCTestCase {
    func testSplitAtPlayheadAndDeleteClip() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SplitDelete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("分割夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        model.seek(to: 0.5)
        model.splitAtPlayhead()
        XCTAssertEqual(model.clips.count, 2, "播放头处一分为二")
        XCTAssertEqual(model.clips[0].sourceEnd, 0.5, accuracy: 1e-9)
        XCTAssertEqual(model.clips[1].sourceStart, 0.5, accuracy: 1e-9)
        XCTAssertTrue(model.canUndo)

        // 删除播放头所在（第二个）片段 → 成片剩 0.5s
        model.deleteSelectedClip()
        XCTAssertEqual(model.clips.count, 1)
        XCTAssertEqual(model.outputDuration, 0.5, accuracy: 1e-9)

        // 变换：设置/撤销/草稿
        model.setTransform(EditTransform(scale: 1.5))
        XCTAssertEqual(model.transform.scale, 1.5, accuracy: 1e-9)
        model.resetTransform()
        XCTAssertTrue(model.transform.isIdentity)
        XCTAssertEqual(vm.loadDraft(for: item, sourceDuration: 1.0).transform, .identity)
    }
}

/// 分割后转场下标重排钉测（Task 10b 评审修复）：`splitAtPlayhead` 此前直接 insert 后半段而不动
/// transitions——被分割片段**右侧**接缝上的转场键原为 index+1，插入后该键指向两半之间的新接缝
///（分割点），转场跳位；左侧接缝（键 index）不受影响。
@MainActor
final class SplitTransitionModelTests: XCTestCase {
    /// 4s 夹具模型；目录清理挂 teardown。
    private func makeModel() async throws -> ZoomEditorModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SplitTransition-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("分割转场夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()
        XCTAssertEqual(model.sourceDuration, 4.0, accuracy: 0.05)
        return model
    }

    /// 两片段 `[0,2)`、`[2,4)`，缝 1 挂黑场转场；在输出 1.0 分割 → 3 段，转场键 **2**（后半段与
    /// 下一片段之间），键 1 不存在；转场窗口仍在原接缝（输出 2.0）附近而非分割点（输出 1.0）。
    func testSplitReindexesFollowingSeamTransition() async throws {
        let model = try await makeModel()
        model.seek(to: 2)
        model.splitAtPlayhead()
        XCTAssertEqual(model.clips, [EditClip(sourceStart: 0, sourceEnd: 2), EditClip(sourceStart: 2, sourceEnd: 4)])
        model.addTransition(at: 1, kind: .black)
        XCTAssertEqual(model.transitions, [1: EditTransition(kind: .black)], "夹具：缝 1 黑场转场")

        model.seek(to: 1.0)
        model.splitAtPlayhead()
        XCTAssertEqual(model.clips, [EditClip(sourceStart: 0, sourceEnd: 1),
                                     EditClip(sourceStart: 1, sourceEnd: 2),
                                     EditClip(sourceStart: 2, sourceEnd: 4)], "一分为二 → 3 段")
        XCTAssertEqual(model.transitions, [2: EditTransition(kind: .black)], "转场随右半段右移：键 1 → 2")
        XCTAssertNil(model.transitions[1], "键 1（两半之间的分割点）不挂转场")
        // 用户可见行为：转场窗口以接缝 2.0 为中心 [1.5, 2.5)，分割点 1.0 处无转场
        XCTAssertNil(model.clipsDocument.transitionState(atOutputTime: 1.0), "分割点处无转场")
        XCTAssertEqual(model.clipsDocument.transitionState(atOutputTime: 1.7)?.kind, .black, "转场仍在后半段 | 下一片段的接缝上")
    }

    /// 被分割片段**左侧**缝上的转场键不变：`[0,1) [1,3) [3,4)`，缝 1 黑场、缝 2 溶解；在输出 2.0
    /// 分割中段 → 4 段，缝 1 仍为键 1、缝 2 → 键 3；分割点 2.0 处无转场。
    func testSplitKeepsLeadingSeamTransitionKey() async throws {
        let model = try await makeModel()
        model.seek(to: 1)
        model.splitAtPlayhead()
        model.seek(to: 3)
        model.splitAtPlayhead()
        XCTAssertEqual(model.clips, [EditClip(sourceStart: 0, sourceEnd: 1),
                                     EditClip(sourceStart: 1, sourceEnd: 3),
                                     EditClip(sourceStart: 3, sourceEnd: 4)])
        model.addTransition(at: 1, kind: .black)
        model.addTransition(at: 2, kind: .crossfade)
        XCTAssertEqual(model.transitions, [1: EditTransition(kind: .black), 2: EditTransition(kind: .crossfade)])

        model.seek(to: 2.0)
        model.splitAtPlayhead()
        XCTAssertEqual(model.clips.count, 4)
        XCTAssertEqual(model.clips, [EditClip(sourceStart: 0, sourceEnd: 1),
                                     EditClip(sourceStart: 1, sourceEnd: 2),
                                     EditClip(sourceStart: 2, sourceEnd: 3),
                                     EditClip(sourceStart: 3, sourceEnd: 4)])
        XCTAssertEqual(model.transitions, [1: EditTransition(kind: .black), 3: EditTransition(kind: .crossfade)],
                       "左缝键不变、右缝键 +1")
        XCTAssertNil(model.transitions[2], "分割点不挂转场")
        let document = model.clipsDocument
        XCTAssertNil(document.transitionState(atOutputTime: 2.0), "分割点处无转场")
        XCTAssertEqual(document.transitionState(atOutputTime: 1.0)?.kind, .black, "左缝转场窗口不动 [0.5, 1.5)")
        XCTAssertEqual(document.transitionState(atOutputTime: 2.8)?.kind, .crossfade, "右缝转场窗口不动 [2.5, 3.5)")
    }
}

/// 向左/向右裁剪钉测（剪映 01.png 工具栏）：以播放头为刀口裁片段左/右半。
@MainActor
final class TrimSidesTests: XCTestCase {
    func testTrimLeftAndRightAtPlayhead() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrimSides-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("左右裁剪夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()

        // 向左裁剪：播放头 0.3 → 入点 0.3，成片 0.7s
        model.seek(to: 0.3)
        model.trimLeftAtPlayhead()
        XCTAssertEqual(model.clips.count, 1)
        XCTAssertEqual(model.clips[0].sourceStart, 0.3, accuracy: 1e-9)
        XCTAssertEqual(model.outputDuration, 0.7, accuracy: 1e-9)

        // 向右裁剪：成片 0.7s 内播放头 0.5 → 源 0.8 → 出点 0.8，成片 0.5s
        model.seek(to: 0.5)
        model.trimRightAtPlayhead()
        XCTAssertEqual(model.clips[0].sourceEnd, 0.8, accuracy: 1e-9)
        XCTAssertEqual(model.outputDuration, 0.5, accuracy: 1e-9)

        // 撤销两步回到全程
        model.undo()
        model.undo()
        XCTAssertEqual(model.clips[0].sourceStart, 0, accuracy: 1e-9)
        XCTAssertEqual(model.clips[0].sourceEnd, 1.0, accuracy: 1e-12)
    }

    /// 裁剪统一面接线钉测（Task 5 波纹统一）：trimLeftAtPlayhead 改调 trimmedClip——
    /// 被裁输出窗内关键帧丢弃、右侧波纹平移（此前 trim 不平移 = 既有不一致）。
    func testTrimShiftsKeyframesThroughModel() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrimKeyframes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("裁剪关键帧夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()

        model.addKeyframe(at: 0.5, volume: 0.9)
        model.seek(to: 0.3)
        model.trimLeftAtPlayhead()
        // 被裁输出窗 [0, 0.3)：@0.5 在窗右 → −0.3 平移（内容锚定：源 0.5 → 新输出 0.2）
        XCTAssertEqual(model.clips[0].sourceStart, 0.3, accuracy: 1e-9)
        XCTAssertEqual(model.keyframes.count, 1)
        XCTAssertEqual(model.keyframes.first?.outputTime ?? 0, 0.2, accuracy: 1e-9, "裁剪后关键帧波纹平移")

        model.undo()
        XCTAssertEqual(model.keyframes.first?.outputTime ?? 0, 0.5, accuracy: 1e-9, "撤销恢复裁剪前")
    }

    func testTrimAtBoundaryNoOp() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrimBoundary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("边界裁剪夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        model.seek(to: 0)
        model.trimLeftAtPlayhead() // 刀口在入点 → 不动作
        XCTAssertEqual(model.clips[0].sourceStart, 0, accuracy: 1e-12)
    }
}

/// 倒放片段寻址钉测（Task 10a 地基）：倒放段上的分割/波纹删除/裁剪按**时间线顺序**落位——
/// 分割的两半不再被 validate 对调、刀口按镜像源时间寻址、裁剪落在已播/未播的那一头。
@MainActor
final class ReversedClipAddressingTests: XCTestCase {
    /// 单倒放片段 `[0,4)` 的 4s 夹具模型：草稿预写倒放 clip（模型 init 装载；clips 非空 →
    /// loadMediaInfo 不重置为全程原速）。目录清理挂 teardown。
    private func makeReversedModel() async throws -> ZoomEditorModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReversedAddressing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("倒放寻址夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 4, reversed: true)], zoomSegments: []), for: item)
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()
        XCTAssertEqual(model.sourceDuration, 4.0, accuracy: 0.05)
        XCTAssertEqual(model.clips, [EditClip(sourceStart: 0, sourceEnd: 4, reversed: true)], "夹具起点：单倒放片段")
        return model
    }

    /// 倒放片段分割（Task 10a #3）：刀口按镜像源时间寻址（输出 1.0 ↔ 源 3.0），两半按时间线
    /// 顺序落位——前半 `[3,4)`、后半 `[0,3)`（都继承 reversed），接缝处源连续无跳变。
    func testSplitReversedClipKeepsTimelineHalvesInPlaybackOrder() async throws {
        let model = try await makeReversedModel()
        model.seek(to: 1.0)
        model.splitAtPlayhead()
        XCTAssertEqual(model.clips, [
            EditClip(sourceStart: 3, sourceEnd: 4, reversed: true),
            EditClip(sourceStart: 0, sourceEnd: 3, reversed: true),
        ], "前半播源尾部 [切点,4)、后半播 [0,切点)——数组顺序 = 时间线顺序")
        let document = model.clipsDocument
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 0)), 4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 0.99)), 3.01, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 1.0)), 3, accuracy: 1e-9, "接缝处源连续")
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 3.99)), 0.01, accuracy: 1e-9)
    }

    /// 倒放片段内波纹删除（Task 10a #4）：删输出 [1,2) → 前段 `[3,4)`、后段 `[0,2)`，保序后
    /// 不再被 validate 对调；映射 0→4、0.99→3.01、1.99→1.01、2.99→≈0.01（内容连续）。
    /// 接缝 1.0 按既有钉测口径归**前段**（`testMappingWithDeletedMiddleAndSpeed`：边界归属
    /// 前段）→ 前段末端源 3；后段起点源 2 由 1.0+ε 侧逼近验证。
    func testRippleDeleteInsideReversedClipKeepsPlaybackOrder() async throws {
        let model = try await makeReversedModel()
        model.cutOutputRange(lower: 1, upper: 2)
        XCTAssertEqual(model.clips, [
            EditClip(sourceStart: 3, sourceEnd: 4, reversed: true),
            EditClip(sourceStart: 0, sourceEnd: 2, reversed: true),
        ])
        let document = model.clipsDocument
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 0)), 4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 0.99)), 3.01, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 1.0)), 3, accuracy: 1e-9, "接缝归前段（既有钉测口径）")
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 1.01)), 1.99, accuracy: 1e-9, "后段起点源 2 的右侧")
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 1.99)), 1.01, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(document.sourceTime(forOutputTime: 2.99)), 0.01, accuracy: 1e-9)
        // 后段起点源 = 2：经 outputTime 反演（倒放段起点 ↔ sourceEnd）
        XCTAssertEqual(model.clips[1].sourceEnd, 2, accuracy: 1e-9)
    }

    /// 倒放片段上裁剪落在已播/未播的那一头（Task 10a #5）：刀口按镜像源时间寻址。
    func testTrimOnReversedClipCutsThePlayedOrUnplayedEnd() async throws {
        // 向左裁剪（裁掉已播放部分）@ 输出 1.0（源 3.0）：已播放的是源尾部 [3,4) → 出点移到 3
        // → 片段变 [0,3)、时长 3s、起点源 3
        let trimmedLeft = try await makeReversedModel()
        trimmedLeft.seek(to: 1.0)
        trimmedLeft.trimLeftAtPlayhead()
        XCTAssertEqual(trimmedLeft.clips, [EditClip(sourceStart: 0, sourceEnd: 3, reversed: true)])
        XCTAssertEqual(trimmedLeft.outputDuration, 3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(trimmedLeft.clipsDocument.sourceTime(forOutputTime: 0)), 3, accuracy: 1e-9)

        // 向右裁剪（裁掉未播放部分）@ 输出 1.0（源 3.0）：未播放的是源头部 [0,3) → 入点移到 3
        // → 片段变 [3,4)、时长 1s；起点源 4、末尾 ≈3.01
        let trimmedRight = try await makeReversedModel()
        trimmedRight.seek(to: 1.0)
        trimmedRight.trimRightAtPlayhead()
        XCTAssertEqual(trimmedRight.clips, [EditClip(sourceStart: 3, sourceEnd: 4, reversed: true)])
        XCTAssertEqual(trimmedRight.outputDuration, 1, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(trimmedRight.clipsDocument.sourceTime(forOutputTime: 0)), 4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(trimmedRight.clipsDocument.sourceTime(forOutputTime: 0.99)), 3.01, accuracy: 1e-9)

        // 同一向右裁剪落在输出 3.0（源 1.0）→ 片段变 [1,4)、时长 3s；起点源 4、输出 2.99 → ≈1.01
        let trimmedRightLate = try await makeReversedModel()
        trimmedRightLate.seek(to: 3.0)
        trimmedRightLate.trimRightAtPlayhead()
        XCTAssertEqual(trimmedRightLate.clips, [EditClip(sourceStart: 1, sourceEnd: 4, reversed: true)])
        XCTAssertEqual(trimmedRightLate.outputDuration, 3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(trimmedRightLate.clipsDocument.sourceTime(forOutputTime: 0)), 4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(trimmedRightLate.clipsDocument.sourceTime(forOutputTime: 2.99)), 1.01, accuracy: 1e-9)

        // 接缝处寻址归所在 clip：倒放片段内删输出 [1,2) → `[3,4)` + `[0,2)`，播放头停在接缝 1.0
        //（循环按半开区间定位到后段、其起点源 2）→ 向左裁剪「已播放」= 0 → 不动作。
        // clipAddress 以所在 clip 单独成文求映射，是为保证下标与源时间同属一个片段、与逐片段
        // 公式的既有语义一致（全文档映射按钉测口径把接缝归前段、返回前段末端源 3；此处因
        // 被裁源长守卫同样空操作，但下标/源时间不同属一片段在别的接缝上会错位）。
        let atSeam = try await makeReversedModel()
        atSeam.cutOutputRange(lower: 1, upper: 2)
        XCTAssertEqual(atSeam.clips.count, 2)
        atSeam.seek(to: 1.0)
        atSeam.trimLeftAtPlayhead()
        XCTAssertEqual(atSeam.clips, [
            EditClip(sourceStart: 3, sourceEnd: 4, reversed: true),
            EditClip(sourceStart: 0, sourceEnd: 2, reversed: true),
        ], "接缝处刀口归后段起点——已播放为 0，裁剪不动作")
    }
}


/// 画面调整钉测（剪映 02.png「调整」）：钳制/Codable/模型链。
final class AdjustTests: XCTestCase {
    func testAdjustValidateAndCodable() throws {
        let wild = EditAdjust(brightness: 9, contrast: -3, saturation: 9).validated
        XCTAssertEqual(wild.brightness, 0.5, accuracy: 1e-9)
        XCTAssertEqual(wild.contrast, 0.5, accuracy: 1e-9)
        XCTAssertEqual(wild.saturation, 2, accuracy: 1e-9)
        XCTAssertTrue(EditAdjust().isIdentity)

        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 5)], zoomSegments: [],
            adjust: EditAdjust(brightness: 0.1, contrast: 1.2, saturation: 0.8))
        let decoded = try JSONDecoder().decode(EditDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(decoded.adjust, document.adjust)
        let legacy = try JSONDecoder().decode(EditDocument.self,
                                              from: Data(#"{"clips":[],"zoomSegments":[]}"#.utf8))
        XCTAssertTrue(legacy.adjust.isIdentity)
    }
}

@MainActor
final class AdjustModelTests: XCTestCase {
    func testSetResetAdjustAndAlignment() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AdjustModel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("调整夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()

        model.setAdjust(EditAdjust(brightness: 0.2))
        XCTAssertEqual(model.adjust.brightness, 0.2, accuracy: 1e-9)
        XCTAssertEqual(vm.loadDraft(for: item, sourceDuration: 1.0).adjust.brightness, 0.2, accuracy: 1e-9)
        model.resetAdjust()
        XCTAssertTrue(model.adjust.isIdentity)

        // 对齐：缩放 0.5 时右对齐 → offsetX = 0.25（Task 13a：改单轴签名，期望值不变）
        model.setTransform(EditTransform(scale: 0.5))
        model.alignTransform(.right)
        XCTAssertEqual(model.transform.offsetX, 0.25, accuracy: 1e-9)
        XCTAssertEqual(model.transform.offsetY, 0, accuracy: 1e-9)
    }
}

/// 字段携带回归（反复踩坑）：波纹删除等「非变换类」编辑必须保留 transform/adjust。
@MainActor
final class TransformCarryTests: XCTestCase {
    func testRippleDeleteKeepsTransformAndAdjust() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Carry-\\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("携带夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()

        model.setTransform(EditTransform(scale: 1.5, rotationDegrees: 10))
        model.setAdjust(EditAdjust(brightness: 0.2, contrast: 1.2, saturation: 0.9))
        model.cutOutputRange(lower: 0.1, upper: 0.4)

        XCTAssertEqual(model.transform.scale, 1.5, accuracy: 1e-9, "波纹删除后变换仍在")
        XCTAssertEqual(model.transform.rotationDegrees, 10, accuracy: 1e-9)
        XCTAssertEqual(model.adjust.brightness, 0.2, accuracy: 1e-9, "波纹删除后调整仍在")

        let draft = vm.loadDraft(for: item, sourceDuration: 1.0)
        XCTAssertEqual(draft.transform.scale, 1.5, accuracy: 1e-9, "草稿携带变换")
        XCTAssertEqual(draft.adjust.brightness, 0.2, accuracy: 1e-9, "草稿携带调整")
    }
}

/// 变换关键帧模型链路钉测（02.png 复刻 Task 9）：自动落帧手感（同播放头连改不动帧数）、
/// toggle/前后导航、旋转 90° 归一 + 翻转、混合模式携带；裁定钉测——落帧并入同刻既有帧
///（volume-only 帧）、等比状态 toggle scaleY 回落 transform.scale。装配沿用
/// `testRippleDeleteKeepsTransformAndAdjust` 的 model 模式（4s 夹具）。
@MainActor
final class TransformKeyframeModelTests: XCTestCase {
    /// 4s 夹具模型：brief 的 1/2/3s 播放头落点需在成片时长内（seek 越界会被钳到片尾）。
    /// 目录清理挂 teardown（模型存续期间 mp4 须在）。
    private func makeModel() async throws -> ZoomEditorModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TransformKeyframe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("变换关键帧夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 4)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()
        return model
    }

    func testAutoKeyframeUpsertsSameFrameAtSamePlayhead() async throws {
        let model = try await makeModel()
        // 无帧时改值 → 静态字段变、keyframes 仍空
        model.setTransformValue(.scale, 1.5)
        XCTAssertTrue(model.keyframes.isEmpty)
        XCTAssertEqual(model.transform.scale, 1.5, accuracy: 1e-9)
        // 打一帧后同一播放头连改三次 → 帧数仍 1、值取最后
        model.toggleTransformKeyframe(.scale)
        model.setTransformValue(.scale, 2.0)
        model.setTransformValue(.scale, 2.5)
        model.setTransformValue(.scale, 3.0)
        XCTAssertEqual(model.keyframes.count, 1)
        XCTAssertEqual(model.keyframes[0].scale ?? 0, 3.0, accuracy: 1e-9)
        XCTAssertEqual(model.transform.scale, 1.5, accuracy: 1e-9, "有关键帧后改值不再碰静态字段")
        XCTAssertEqual(model.keyframes[0].outputTime, 0, accuracy: 1e-9, "帧落在播放头")
    }

    func testToggleAndNavigateTransformKeyframes() async throws {
        let model = try await makeModel()
        model.seek(to: 1); model.toggleTransformKeyframe(.offsetX)
        model.seek(to: 3); model.toggleTransformKeyframe(.offsetX)
        XCTAssertEqual(model.transformKeyframeTimes(.offsetX), [1, 3])
        model.seek(to: 2)
        XCTAssertFalse(model.hasTransformKeyframe(atPlayhead: .offsetX), "帧间无该属性帧")
        model.jumpTransformKeyframe(.offsetX, direction: 1)
        XCTAssertEqual(model.playhead, 3, accuracy: 1e-6)
        XCTAssertTrue(model.hasTransformKeyframe(atPlayhead: .offsetX), "播放头落在帧上")
        model.toggleTransformKeyframe(.offsetX) // 播放头 @3 有帧 → 摘除
        XCTAssertEqual(model.transformKeyframeTimes(.offsetX), [1])
        XCTAssertEqual(model.keyframes.count, 1, "摘除后整帧全 nil → 整帧删除")
        // 后向导航严格小于播放头；该方向无帧 → 不操作
        model.jumpTransformKeyframe(.offsetX, direction: -1)
        XCTAssertEqual(model.playhead, 1, accuracy: 1e-6)
        model.jumpTransformKeyframe(.offsetX, direction: -1)
        XCTAssertEqual(model.playhead, 1, accuracy: 1e-6, "已是最前帧 → 不动")
        model.jumpTransformKeyframe(.offsetX, direction: 1)
        XCTAssertEqual(model.playhead, 1, accuracy: 1e-6, "后方无帧（@3 已摘）→ 不动")
    }

    func testRotate90WrapsAndFlipToggles() async throws {
        let model = try await makeModel()
        model.rotate90Clockwise()
        XCTAssertEqual(model.transform.rotationDegrees, 90, accuracy: 1e-9)
        XCTAssertTrue(model.keyframes.isEmpty, "无旋转关键帧 → 90° 走静态字段")
        model.rotate90Clockwise(); model.rotate90Clockwise()
        XCTAssertEqual(model.transform.rotationDegrees, -90, accuracy: 1e-9) // 270 归一
        model.toggleFlipH(); XCTAssertTrue(model.transform.flipH)
        model.toggleFlipH(); XCTAssertFalse(model.transform.flipH)
        // 已有旋转关键帧 → 90° 经同一条自动落帧路径（帧间 → 落新帧，静态字段不动）
        model.seek(to: 2); model.toggleTransformKeyframe(.rotationDegrees) // 帧 @2 = −90
        model.seek(to: 1); model.rotate90Clockwise() // 帧间：effective @1 = −90 → 落帧 @1 = 0
        XCTAssertEqual(model.transformKeyframeTimes(.rotationDegrees), [1, 2])
        XCTAssertEqual(model.keyframes[0].rotationDegrees ?? 999, 0, accuracy: 1e-9)
        XCTAssertEqual(model.transform.rotationDegrees, -90, accuracy: 1e-9, "静态字段不被 90° 改写")
        model.rotate90Clockwise() // 播放头 @1 恰在帧上 → 改该帧
        XCTAssertEqual(model.transformKeyframeTimes(.rotationDegrees), [1, 2], "同播放头 90° 不增帧")
        XCTAssertEqual(model.keyframes[0].rotationDegrees ?? 999, 90, accuracy: 1e-9)
    }

    func testBlendModeSetResetCarriesThroughEdits() async throws {
        let model = try await makeModel()
        model.setBlendMode(.screen)
        model.addSegment(at: 1) // 无关编辑
        XCTAssertEqual(model.blendMode, .screen)
        model.resetBlendMode()
        XCTAssertEqual(model.blendMode, .normal)
    }

    /// 裁定 2 钉测：落帧必须**并入同刻既有帧**——validate 对 1e-6 内的帧去重保留先者，
    /// 另起一帧会被静默丢弃（值看似没生效）或反噬既有 volume 帧。
    func testTransformKeyframeMergesIntoExistingVolumeFrame() async throws {
        let model = try await makeModel()
        model.addKeyframe(at: 2, volume: 0.5)
        // 裁定 1：只有 volume 的帧不算 scale 关键帧 → 改值走静态字段，不往帧上写
        model.setTransformValue(.scale, 1.5)
        XCTAssertEqual(model.transform.scale, 1.5, accuracy: 1e-9, "volume-only 帧 → 仍走静态")
        XCTAssertEqual(model.keyframes.count, 1)
        XCTAssertNil(model.keyframes[0].scale, "volume 帧未被改写")
        model.seek(to: 2)
        model.toggleTransformKeyframe(.scale)
        XCTAssertEqual(model.keyframes.count, 1, "并入同刻 volume 帧，不另起一帧")
        XCTAssertEqual(model.keyframes[0].outputTime, 2, accuracy: 1e-9)
        XCTAssertEqual(model.keyframes[0].volume ?? 0, 0.5, accuracy: 1e-9, "原 volume 保留")
        XCTAssertEqual(model.keyframes[0].scale ?? 0, 1.5, accuracy: 1e-9, "scale 落进同一帧")
        XCTAssertTrue(model.hasTransformKeyframe(atPlayhead: .scale))
        // setTransformValue 的落帧分支同样并入（帧间改值的手感）
        model.addKeyframe(at: 1, volume: 0.3)
        model.seek(to: 1)
        model.setTransformValue(.scale, 1.25)
        XCTAssertEqual(model.keyframes.count, 2, "@1 并入 volume 帧")
        XCTAssertEqual(model.keyframes[0].volume ?? 0, 0.3, accuracy: 1e-9)
        XCTAssertEqual(model.keyframes[0].scale ?? 0, 1.25, accuracy: 1e-9)
    }

    /// 裁定 3 钉测：等比状态（scaleY 静态 nil、无 scaleY 帧）toggle scaleY → 落帧值取**生效**
    /// scale（此时无 scale 帧 → 等于静态 `transform.scale`；属性不能落 nil）；静态字段仍等比。
    func testToggleScaleYKeyframeInProportionalStateFallsBackToScale() async throws {
        let model = try await makeModel()
        model.setTransformValue(.scale, 1.5)
        model.seek(to: 2)
        model.toggleTransformKeyframe(.scaleY)
        XCTAssertEqual(model.transformKeyframeTimes(.scaleY), [2])
        XCTAssertEqual(model.keyframes[0].scaleY ?? 0, model.transform.scale, accuracy: 1e-9,
                       "等比回落生效 scale（无 scale 帧 → 等于静态）")
        XCTAssertEqual(model.keyframes[0].scaleY ?? 0, 1.5, accuracy: 1e-9)
        XCTAssertNil(model.transform.scaleY, "静态字段仍等比（只落帧）")
        // 显式非等比后 toggle 摘除 → 回落等比
        model.toggleTransformKeyframe(.scaleY)
        XCTAssertTrue(model.transformKeyframeTimes(.scaleY).isEmpty)
        XCTAssertTrue(model.keyframes.isEmpty, "全 nil 帧删除")
    }

    /// 裁定 3 修正钉测：等比状态 toggle scaleY 的回落值取**插值生效** scale（所见即所落），
    /// 不是静态 `transform.scale`——scale 已有帧、播放头在帧间时两者不同，取静态会让打帧
    /// 瞬间画面跳变。scale 帧 @1 = 1.0、@3 = 3.0 → @2 插值 = 2.0；静态 scale = 1.5。
    func testToggleScaleYInProportionalStateDropsInterpolatedScaleNotStatic() async throws {
        let model = try await makeModel()
        model.setTransformValue(.scale, 1.5) // 静态 scale（无帧）
        model.seek(to: 1); model.toggleTransformKeyframe(.scale)
        model.setTransformValue(.scale, 1.0) // 帧 @1 = 1.0
        model.seek(to: 3); model.setTransformValue(.scale, 3.0) // 帧间 → 落帧 @3 = 3.0
        XCTAssertEqual(model.transformKeyframeTimes(.scale), [1, 3])
        XCTAssertEqual(model.transform.scale, 1.5, accuracy: 1e-9, "静态 scale 保持 1.5（不被帧改写）")
        model.seek(to: 2)
        XCTAssertEqual(model.effectiveTransform(atOutputTime: 2).scale, 2.0, accuracy: 1e-9, "@2 插值生效值")

        model.toggleTransformKeyframe(.scaleY)
        XCTAssertEqual(model.transformKeyframeTimes(.scaleY), [2])
        let dropped = model.keyframes.first { $0.outputTime == 2 }?.scaleY
        XCTAssertEqual(dropped ?? 0, 2.0, accuracy: 1e-9, "落帧取插值生效 scale（所见即所落）")
        XCTAssertNotEqual(dropped ?? 0, model.transform.scale, "不取静态 scale 1.5")
        XCTAssertEqual(model.effectiveTransform(atOutputTime: 2).scaleY ?? 0, 2.0, accuracy: 1e-9,
                       "打帧前后 @2 所见不变")
    }
}

/// 定格 / 倒放开关 / 定格时长 / 导出片段子文档——文档级纯函数钉测（Task 10b）：
/// `freezing(atOutputTime:duration:)` 四种落位（中间拆分 / 片首 / 片尾 / 成片末尾边界，含倒放
/// 镜像）、`settingFrozenDuration` 关键帧窗口钳制 + 窗后平移、`togglingReversed`、
/// `subDocument(forClipAt:)` 关键帧重锚 + zoom 段留源轴。
final class FreezeReverseDocumentTests: XCTestCase {
    /// 单片段 [0,10) + 关键帧 @4/@5/@7 的文档（test 1 夹具）。
    private func singleClipDocument() -> EditDocument {
        EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 10)], zoomSegments: [],
                     keyframes: [EditKeyframe(outputTime: 4, volume: 0.4),
                                 EditKeyframe(outputTime: 5, volume: 0.5),
                                 EditKeyframe(outputTime: 7, volume: 0.7)])
    }

    /// 中间情形（Task 10b #1）：在 5 定格 3s → 片段一分为二、定格插在两半之间（下标 1）；
    /// 插入点右侧关键帧 +3（@5 → 8、@7 → 10），@4 不动；成片 13s；定格窗 [5,8) 恒源 5。
    func testFreezeInMiddleOfClipSplitsInsertsAndShiftsKeyframes() throws {
        let document = singleClipDocument()
        let result = try XCTUnwrap(document.freezing(atOutputTime: 5, duration: 3))
        XCTAssertEqual(result.document.clips, [
            EditClip(sourceStart: 0, sourceEnd: 5),
            EditClip(sourceStart: 5, sourceEnd: 5, frozenDuration: 3),
            EditClip(sourceStart: 5, sourceEnd: 10),
        ], "两半与定格点仅相接——validate 不判重叠、顺序 = 时间线顺序")
        XCTAssertEqual(result.frozenIndex, 1)
        XCTAssertEqual(result.document.outputDuration, 13, accuracy: 1e-9)
        let mapped = result.document
        XCTAssertEqual(try XCTUnwrap(mapped.sourceTime(forOutputTime: 6)), 5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(mapped.sourceTime(forOutputTime: 7.99)), 5, accuracy: 1e-9)
        // 8 恰在定格窗终点：全文档映射对前段用 `<=`、返回定格的 5；后段起点源也是 5——两种归属值相同
        XCTAssertEqual(try XCTUnwrap(mapped.sourceTime(forOutputTime: 8)), 5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(mapped.sourceTime(forOutputTime: 8.5)), 5.5, accuracy: 1e-9)
        XCTAssertEqual(mapped.keyframes.map(\.outputTime), [4, 8, 10])
        XCTAssertEqual(mapped.keyframes.map(\.volume), [0.4, 0.5, 0.7], "整帧保留——平移只改 outputTime")
        XCTAssertEqual(document.clips.count, 1, "纯函数：原文档不变")
    }

    /// 片首 / 片尾 / 成片末尾边界（Task 10b #2）：三处都不拆分，原片段完整保留；冻结点 = 片段
    /// **边界值**（输出起点 ↔ sourceStart、输出终点 ↔ sourceEnd），不是播放头处的源时间。
    func testFreezeAtClipStartEndAndTailDoesNotSplit() throws {
        let clip = EditClip(sourceStart: 0, sourceEnd: 10)
        let document = EditDocument(clips: [clip], zoomSegments: [])
        let frozen = EditClip(sourceStart: 10, sourceEnd: 10, frozenDuration: 3)

        // t = 0 → 定格在最前（下标 0），冻结点 = 0
        let front = try XCTUnwrap(document.freezing(atOutputTime: 0, duration: 3))
        XCTAssertEqual(front.frozenIndex, 0)
        XCTAssertEqual(front.document.clips, [EditClip(sourceStart: 0, sourceEnd: 0, frozenDuration: 3), clip],
                       "定格插在最前，原片段完整保留")
        XCTAssertEqual(front.document.clips[front.frozenIndex].sourceStart, 0, accuracy: 1e-9)

        // t = 9.99 → 定格在原片段之后、不拆分，冻结点 = 片段终点 10（不是 9.99）
        let back = try XCTUnwrap(document.freezing(atOutputTime: 9.99, duration: 3))
        XCTAssertEqual(back.frozenIndex, 1)
        XCTAssertEqual(back.document.clips, [clip, frozen], "原片段完整保留，定格插在之后")
        XCTAssertEqual(back.document.clips[back.frozenIndex].sourceStart, 10, accuracy: 1e-9)

        // t = 10（成片末尾边界）→ 追加到末尾，冻结点 = 10
        let tail = try XCTUnwrap(document.freezing(atOutputTime: 10, duration: 3))
        XCTAssertEqual(tail.frozenIndex, 1)
        XCTAssertEqual(tail.document.clips, [clip, frozen])
        XCTAssertEqual(tail.document.clips[tail.frozenIndex].sourceStart, 10, accuracy: 1e-9)

        for result in [front, back, tail] {
            XCTAssertEqual(result.document.clips.count, 2)
            XCTAssertEqual(result.document.outputDuration, 13, accuracy: 1e-9)
            XCTAssertEqual(result.document.clips[result.frozenIndex].frozenDuration, 3)
        }
    }

    /// 倒放片段边界（Task 10b #2b）：输出起点 ↔ sourceEnd、输出终点 ↔ sourceStart（镜像）——
    /// 冻结点仍须恰为片段边界值，否则零长区间落进 [0,4) 内部被 validate 判重叠丢弃。
    func testFreezeAtReversedClipBoundariesUsesMirroredBoundarySource() throws {
        let clip = EditClip(sourceStart: 0, sourceEnd: 4, reversed: true)
        let document = EditDocument(clips: [clip], zoomSegments: [])

        // t = 0 → 定格在最前，冻结点 = 倒放段输出起点对应的源 = sourceEnd = 4
        let front = try XCTUnwrap(document.freezing(atOutputTime: 0, duration: 3))
        XCTAssertEqual(front.document.clips, [EditClip(sourceStart: 4, sourceEnd: 4, frozenDuration: 3), clip],
                       "倒放段首定格：冻结源 4，原片段完整保留")
        XCTAssertEqual(front.frozenIndex, 0)

        // t = 3.99 → 定格在原片段之后，冻结点 = 倒放段输出终点对应的源 = sourceStart = 0
        let back = try XCTUnwrap(document.freezing(atOutputTime: 3.99, duration: 3))
        XCTAssertEqual(back.document.clips, [clip, EditClip(sourceStart: 0, sourceEnd: 0, frozenDuration: 3)],
                       "倒放段尾定格：冻结源 0，原片段完整保留")
        XCTAssertEqual(back.frozenIndex, 1)
    }

    /// 倒放片段内定格（Task 10b #3）：输出 1（源 3）处定格 2s → 前半播源尾部 [3,4)、后半播
    /// [0,3)（都继承 reversed，数组顺序 = 时间线顺序），定格插在两半之间。
    func testFreezeInsideReversedClipKeepsPlaybackOrder() throws {
        let document = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 4, reversed: true)], zoomSegments: [])
        let result = try XCTUnwrap(document.freezing(atOutputTime: 1, duration: 2))
        XCTAssertEqual(result.document.clips, [
            EditClip(sourceStart: 3, sourceEnd: 4, reversed: true),
            EditClip(sourceStart: 3, sourceEnd: 3, frozenDuration: 2),
            EditClip(sourceStart: 0, sourceEnd: 3, reversed: true),
        ])
        XCTAssertEqual(result.frozenIndex, 1)
        XCTAssertEqual(result.document.outputDuration, 6, accuracy: 1e-9)
        let mapped = result.document
        XCTAssertEqual(try XCTUnwrap(mapped.sourceTime(forOutputTime: 0)), 4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(mapped.sourceTime(forOutputTime: 0.99)), 3.01, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(mapped.sourceTime(forOutputTime: 1)), 3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(mapped.sourceTime(forOutputTime: 2.99)), 3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(mapped.sourceTime(forOutputTime: 3)), 3, accuracy: 1e-9, "后半起点源 3——接缝连续")
    }

    /// 无操作落位（Task 10b #4）：空文档 / t 越界或非有限 / 时长非有限 / 播放头落在定格段内 → nil。
    func testFreezeIsNoOpOutsideClipsOrInsideFrozen() {
        XCTAssertNil(EditDocument.empty.freezing(atOutputTime: 0, duration: 3), "空文档")
        XCTAssertNil(EditDocument.empty.freezing(atOutputTime: 1, duration: 3), "空文档 + 任意 t")
        let document = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2)], zoomSegments: [])
        XCTAssertNil(document.freezing(atOutputTime: -0.01, duration: 3), "t < 0")
        XCTAssertNil(document.freezing(atOutputTime: 2.01, duration: 3), "t > outputDuration")
        XCTAssertNil(document.freezing(atOutputTime: .nan, duration: 3), "t 非有限")
        XCTAssertNil(document.freezing(atOutputTime: .infinity, duration: 3), "t 非有限")
        XCTAssertNil(document.freezing(atOutputTime: 1, duration: .nan), "时长非有限")
        // 播放头在定格段内（含段首——先判「该处已是定格」再判片首 0.05 落位）
        let withFrozen = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                                              EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 1),
                                              EditClip(sourceStart: 1, sourceEnd: 2)], zoomSegments: [])
        for t in [1.0, 1.5, 1.99] {
            XCTAssertNil(withFrozen.freezing(atOutputTime: t, duration: 3), "播放头在定格段内 t=\(t)")
        }
        // 定格段之后的普通段仍可定格（紧邻定格段的首边界：冻结点 = 边界值，与定格段零长区间仅相接）
        let afterFrozen = withFrozen.freezing(atOutputTime: 2.0, duration: 3)
        XCTAssertEqual(afterFrozen?.frozenIndex, 2)
        XCTAssertEqual(afterFrozen?.document.clips.count, 4, "与定格段仅相接的零长区间不被判重叠")
    }

    /// 时长钳 0.5…10（Task 10b #5）：冻结与改时长同一区间。
    func testFreezeDurationClamped() throws {
        let document = EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: 2)], zoomSegments: [])
        let long = try XCTUnwrap(document.freezing(atOutputTime: 1, duration: 30))
        XCTAssertEqual(long.document.clips[long.frozenIndex].frozenDuration, 10)
        XCTAssertEqual(long.document.outputDuration, 12, accuracy: 1e-9)
        let short = try XCTUnwrap(document.freezing(atOutputTime: 1, duration: 0.01))
        XCTAssertEqual(short.document.clips[short.frozenIndex].frozenDuration, 0.5)
        XCTAssertEqual(short.document.outputDuration, 2.5, accuracy: 1e-9)
        // 改时长同一区间
        XCTAssertEqual(long.document.settingFrozenDuration(at: long.frozenIndex, duration: 100)
            .clips[long.frozenIndex].frozenDuration, 10)
        XCTAssertEqual(long.document.settingFrozenDuration(at: long.frozenIndex, duration: 0)
            .clips[long.frozenIndex].frozenDuration, 0.5)
    }

    /// 改定格时长（Task 10b #6）：`[0,5)` + frozen(5, 3s) + `[5,10)`，3s → 1s：定格窗口 [5,8) → [5,6)；
    /// 窗前 @4 不动、窗内 @6 钳到新终点 6、窗后 @8.5 → 6.5、@9 → 7（Δ = −2）；成片 11s。
    func testSetFrozenDurationShiftsFollowingKeyframes() throws {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 5),
                    EditClip(sourceStart: 5, sourceEnd: 5, frozenDuration: 3),
                    EditClip(sourceStart: 5, sourceEnd: 10)],
            zoomSegments: [],
            keyframes: [EditKeyframe(outputTime: 4, volume: 0.4),
                        EditKeyframe(outputTime: 6, volume: 0.6),
                        EditKeyframe(outputTime: 8.5, volume: 0.85),
                        EditKeyframe(outputTime: 9, volume: 0.9)])
        let shrunk = document.settingFrozenDuration(at: 1, duration: 1)
        XCTAssertEqual(shrunk.clips[1].frozenDuration, 1)
        XCTAssertEqual(shrunk.outputDuration, 11, accuracy: 1e-9)
        XCTAssertEqual(shrunk.keyframes.map(\.outputTime), [4, 6, 6.5, 7])
        XCTAssertEqual(shrunk.keyframes.map(\.volume), [0.4, 0.6, 0.85, 0.9], "整帧保留")
        XCTAssertEqual(document.clips[1].frozenDuration, 3, "纯函数：原文档不变")
        // 放大（3s → 4s）：窗内帧偏移不动（@6 仍 6），窗后帧 +1（@8.5 → 9.5、@9 → 10）；成片 14s
        let grown = document.settingFrozenDuration(at: 1, duration: 4)
        XCTAssertEqual(grown.clips[1].frozenDuration, 4)
        XCTAssertEqual(grown.keyframes.map(\.outputTime), [4, 6, 9.5, 10])
        XCTAssertEqual(grown.outputDuration, 14, accuracy: 1e-9)
    }

    /// 改时长无操作（Task 10b #7）：下标越界 / 非定格段 / 时长非有限 → 原文档。
    func testSetFrozenDurationNoOpForNonFrozenOrOutOfRange() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 5),
                    EditClip(sourceStart: 5, sourceEnd: 5, frozenDuration: 3)],
            zoomSegments: [], keyframes: [EditKeyframe(outputTime: 6, volume: 0.6)])
        XCTAssertEqual(document.settingFrozenDuration(at: -1, duration: 1), document, "下标越界")
        XCTAssertEqual(document.settingFrozenDuration(at: 2, duration: 1), document, "下标越界")
        XCTAssertEqual(document.settingFrozenDuration(at: 0, duration: 1), document, "非定格段")
        XCTAssertEqual(document.settingFrozenDuration(at: 1, duration: .nan), document, "时长非有限")
        XCTAssertNotEqual(document.settingFrozenDuration(at: 1, duration: 1), document, "定格段合法改动")
    }

    /// 倒放开关（Task 10b #8）：翻转两次回到原文档；定格段与越界下标 → 原文档；与倒放段相邻的
    /// 转场由 validate 剔除（Task 7 裁定）。
    func testTogglingReversedTwiceRestoresAndSkipsFrozen() {
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 5),
                    EditClip(sourceStart: 5, sourceEnd: 5, frozenDuration: 1),
                    EditClip(sourceStart: 5, sourceEnd: 10)],
            zoomSegments: [], keyframes: [EditKeyframe(outputTime: 2, volume: 0.5)])
        let toggled = document.togglingReversed(at: 0)
        XCTAssertTrue(toggled.clips[0].reversed)
        XCTAssertFalse(toggled.clips[2].reversed, "只翻转目标片段")
        XCTAssertEqual(toggled.outputDuration, document.outputDuration, accuracy: 1e-9)
        XCTAssertEqual(toggled.keyframes, document.keyframes, "成品轴关键帧不动")
        XCTAssertEqual(toggled.togglingReversed(at: 0), document, "翻转两次回到原文档")
        XCTAssertEqual(document.togglingReversed(at: 2).togglingReversed(at: 2), document)
        // 定格段 / 越界 → 原文档
        XCTAssertEqual(document.togglingReversed(at: 1), document, "定格段不参与倒放")
        XCTAssertEqual(document.togglingReversed(at: -1), document)
        XCTAssertEqual(document.togglingReversed(at: 3), document)
        // 与倒放段相邻的转场被剔除（保持，不另处理）
        let withTransition = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 5), EditClip(sourceStart: 5, sourceEnd: 10)],
            zoomSegments: [], transitions: [1: EditTransition(kind: .black)])
        XCTAssertEqual(withTransition.transitions.count, 1)
        XCTAssertTrue(withTransition.togglingReversed(at: 0).transitions.isEmpty, "与倒放段相邻的转场剔除")
    }

    /// 导出片段子文档（Task 10b #9）：三片段 `[0,2) [2,4) [4,6)` 取下标 1 → 源区间不变、关键帧取窗口
    /// [2,4) 内的帧重锚 −2（@2 → 0、@3 → 1、@4 在窗口终点上不取）、zoom 段**不平移**留源轴、
    /// 转场清空、其余文档级字段原样；越界 → `EditDocument.empty`。
    func testSubDocumentReanchorsKeyframesAndKeepsZoomSegmentsOnSourceAxis() {
        let zoom = ZoomSegment(start: 2.5, end: 3.5, level: ZoomSegment.levels[1],
                               center: CGPoint(x: 0.5, y: 0.5))
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2),
                    EditClip(sourceStart: 2, sourceEnd: 4),
                    EditClip(sourceStart: 4, sourceEnd: 6)],
            zoomSegments: [zoom],
            sourceVolume: 0.7,
            keyframes: [EditKeyframe(outputTime: 2, volume: 0.2),
                        EditKeyframe(outputTime: 3, scale: 1.5),
                        EditKeyframe(outputTime: 4, volume: 0.4)],
            transitions: [1: EditTransition(kind: .black), 2: EditTransition(kind: .crossfade)],
            transform: EditTransform(scale: 1.2, rotationDegrees: 10),
            adjust: EditAdjust(brightness: 0.1),
            blendMode: .screen,
            voiceover: EditVoiceover(fileName: "配音.m4a", volume: 0.8))
        XCTAssertEqual(document.transitions.count, 2, "夹具：缝转场在位")

        let sub = document.subDocument(forClipAt: 1)
        XCTAssertEqual(sub.clips, [EditClip(sourceStart: 2, sourceEnd: 4)], "源区间不变")
        XCTAssertEqual(sub.outputDuration, 2, accuracy: 1e-9)
        XCTAssertEqual(sub.keyframes.map(\.outputTime), [0, 1], "@2 → 0、@3 → 1、@4 在窗口终点上不取")
        XCTAssertEqual(sub.keyframes.map(\.volume), [0.2, nil], "整帧保留")
        XCTAssertEqual(sub.keyframes.map(\.scale), [nil, 1.5])
        XCTAssertEqual(sub.zoomSegments, [zoom], "zoom 段原样保留、不平移（恒定义在源时间轴）")
        XCTAssertEqual(sub.zoomSegments.first?.start, 2.5)
        XCTAssertTrue(sub.transitions.isEmpty)
        XCTAssertEqual(sub.blendMode, .screen)
        XCTAssertEqual(sub.transform, EditTransform(scale: 1.2, rotationDegrees: 10))
        XCTAssertEqual(sub.adjust, EditAdjust(brightness: 0.1))
        XCTAssertEqual(sub.sourceVolume, 0.7, accuracy: 1e-9)
        XCTAssertEqual(sub.voiceover, EditVoiceover(fileName: "配音.m4a", volume: 0.8))
        XCTAssertEqual(document.subDocument(forClipAt: -1), EditDocument.empty, "越界 → empty")
        XCTAssertEqual(document.subDocument(forClipAt: 3), EditDocument.empty, "越界 → empty")
        // 首片段窗口 [0,2)：@2 在终点上不取；末片段窗口 [4,6)：@4 → 0
        XCTAssertEqual(document.subDocument(forClipAt: 0).keyframes.map(\.outputTime), [])
        XCTAssertEqual(document.subDocument(forClipAt: 2).keyframes.map(\.outputTime), [0])
    }
}

/// 定格 / 倒放模型接线钉测（Task 10b）：`freezeAtPlayhead` 选中定格片段且一次 undo 回退、
/// `toggleReversedAtPlayhead` 选中优先/播放头兜底、空文档三操作均无操作。
@MainActor
final class FreezeReverseModelTests: XCTestCase {
    /// 单片段夹具模型（缺省 1s；中点定格/分割需显式传够长的 `seconds`——seek 越界会被钳到片尾）。
    /// 目录清理挂 teardown（模型存续期间 mp4 须在）。
    private func makeModel(seconds: TimeInterval = 1) async throws -> ZoomEditorModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FreezeReverseModel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("定格倒放夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: seconds)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()
        XCTAssertEqual(model.clips.count, 1, "夹具起点：单片段全程")
        return model
    }

    /// 播放头处定格（Task 10b #10）：seek 到中点定格 → 一分为二 + 定格在中间（3 段），选中指向
    /// 定格片段；一次 undo 回到 1 段。
    func testFreezeAtPlayheadSelectsFrozenClipAndIsUndoable() async throws {
        let model = try await makeModel(seconds: 2)
        let sourceDuration = model.sourceDuration
        let midpoint = model.outputDuration / 2
        model.seek(to: midpoint)
        model.freezeAtPlayhead()
        XCTAssertEqual(model.clips.count, 3, "片段一分为二 + 定格插在中间")
        XCTAssertEqual(model.selectedClipIndex, 1, "选中定格片段")
        XCTAssertEqual(model.clips[1].frozenDuration, 3, "缺省 3s")
        XCTAssertEqual(model.clips[1].sourceStart, model.clips[0].sourceEnd, accuracy: 1e-9, "冻结点 = 前半终点")
        XCTAssertEqual(model.clips[2].sourceStart, model.clips[1].sourceStart, accuracy: 1e-9, "冻结点 = 后半起点")
        XCTAssertFalse(model.clips[1].reversed)
        XCTAssertEqual(model.outputDuration, sourceDuration + 3, accuracy: 1e-6)
        XCTAssertTrue(model.canUndo, "模型层一次写入 = 一条撤销记录")
        model.undo()
        XCTAssertEqual(model.clips.count, 1, "一次 undo 回到 1 段")
        XCTAssertEqual(model.outputDuration, sourceDuration, accuracy: 1e-6)
        XCTAssertNil(model.selectedClipIndex, "undo 清选中")
        // 自定义时长经参数透传
        model.seek(to: midpoint)
        model.freezeAtPlayhead(duration: 1)
        XCTAssertEqual(model.clips.count, 3)
        XCTAssertEqual(model.clips[1].frozenDuration, 1)
    }

    /// 倒放开关目标（Task 10b #11）：未选中 → 翻转播放头所在片段；选中 → 翻转选中片段；
    /// 两次翻转还原。
    func testToggleReversedUsesSelectedClipElsePlayheadClip() async throws {
        let model = try await makeModel(seconds: 4)
        model.seek(to: 2)
        model.splitAtPlayhead()
        XCTAssertEqual(model.clips, [EditClip(sourceStart: 0, sourceEnd: 2),
                                     EditClip(sourceStart: 2, sourceEnd: 4)])
        let original = model.clips
        let rightReversed = [original[0], EditClip(sourceStart: 2, sourceEnd: 4, reversed: true)]
        let leftReversed = [EditClip(sourceStart: 0, sourceEnd: 2, reversed: true), original[1]]

        // 未选中：播放头停在接缝 2（半开区间归右段）→ 翻转右段
        model.toggleReversedAtPlayhead()
        XCTAssertEqual(model.clips, rightReversed, "未选中 → 翻转播放头所在片段")
        model.toggleReversedAtPlayhead()
        XCTAssertEqual(model.clips, original, "两次翻转还原")

        // 选中左段（播放头仍在右段）→ 翻转选中片段
        model.selectedClipIndex = 0
        model.toggleReversedAtPlayhead()
        XCTAssertEqual(model.clips, leftReversed, "选中 → 翻转选中片段")
        XCTAssertEqual(model.selectedClipIndex, 0, "翻转不清选中")
        model.toggleReversedAtPlayhead()
        XCTAssertEqual(model.clips, original, "两次翻转还原")

        // 过期选中下标 → 回落播放头所在片段
        model.selectedClipIndex = 7
        model.toggleReversedAtPlayhead()
        XCTAssertEqual(model.clips, rightReversed, "过期选中 → 播放头所在片段")
    }

    /// 空文档（Task 10b #12）：经公共闸把全部片段删空后，三操作均不崩、仍为空，且不压撤销栈。
    func testClipOpsNoOpOnEmptyDocument() async throws {
        let model = try await makeModel()
        model.cutOutputRange(lower: 0, upper: model.outputDuration)
        XCTAssertTrue(model.clips.isEmpty)
        XCTAssertEqual(model.outputDuration, 0, accuracy: 1e-9)
        XCTAssertTrue(model.canUndo, "删空是一次真实编辑")
        model.freezeAtPlayhead()
        model.toggleReversedAtPlayhead()
        model.setFrozenDuration(at: 0, duration: 1)
        XCTAssertTrue(model.clips.isEmpty, "空文档上三操作均无操作")
        XCTAssertNil(model.selectedClipIndex)
        XCTAssertEqual(model.outputDuration, 0, accuracy: 1e-9)
        model.undo()
        XCTAssertEqual(model.clips.count, 1, "无操作不入撤销栈——一次 undo 直接回到删空前")
    }
}

/// 导出片段模型链路钉测（Task 10c）：空文档上 `exportSelectedClip` 不操作、不启动渲染。
@MainActor
final class ExportClipModelTests: XCTestCase {
    /// 记录型假渲染缝：记下经缝到达的目标地址与 clips，返回目标地址（不落盘——本钉测只看
    /// 「有没有启动、传了什么」）。基础重载为协议必需（无缺省实现），目标地址记 nil。
    /// 可变状态全在 NSLock 内（ZoomEditorLogicTests 同纪律）。
    private final class RecordingClipZoomRenderer: ZoomRendering, @unchecked Sendable {
        private let lock = NSLock()
        private var callsStorage: [(destinationURL: URL?, clips: [EditClip])] = []

        var calls: [(destinationURL: URL?, clips: [EditClip])] {
            lock.lock()
            defer { lock.unlock() }
            return callsStorage
        }

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            options: ExportVideoOptions, progress: @escaping (Double) -> Void
        ) async throws -> URL {
            record((nil, clips))
            return sourceURL
        }

        func render(
            sourceURL: URL, segments: [ZoomSegment], clips: [EditClip], keyframes: [EditKeyframe],
            transitions: [Int: EditTransition], transform: EditTransform, adjust: EditAdjust,
            blendMode: EditBlendMode, destinationURL: URL?, options: ExportVideoOptions,
            progress: @escaping (Double) -> Void
        ) async throws -> URL {
            record((destinationURL, clips))
            return destinationURL ?? sourceURL
        }

        private func record(_ call: (destinationURL: URL?, clips: [EditClip])) {
            lock.lock()
            defer { lock.unlock() }
            callsStorage.append(call)
        }
    }

    /// Task 10c #7：片段删空后调用不崩、不启动渲染（渲染缝零调用、`zoomRenderProgress` 保持 nil）。
    /// 负向断言的有效性由后半段保证：同一装配下 undo 恢复片段后，同一入口确实启动渲染并
    /// 把单片段子文档与 `<原名>_片段.mp4` 目标地址经缝送达（无操作是「空文档」所致，不是入口坏掉）。
    func testExportSelectedClipNoOpWithoutClips() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExportClipModel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("导出片段夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 2)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let seam = RecordingClipZoomRenderer()
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 },
            zoomRenderer: seam)
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        XCTAssertEqual(model.clips.count, 1, "夹具起点：单片段全程")

        // 删空 + 两条寻址路径都落空：过期选中下标（0 已不存在）+ 播放头停在原片长处
        model.cutOutputRange(lower: 0, upper: model.outputDuration)
        XCTAssertTrue(model.clips.isEmpty)
        model.selectedClipIndex = 0
        model.seek(to: 1)

        model.exportSelectedClip()

        try await Task.sleep(nanoseconds: 200_000_000) // 给「误启动的 Task」一个运行窗口
        XCTAssertTrue(seam.calls.isEmpty, "空文档上不启动渲染（渲染缝零调用）")
        XCTAssertNil(vm.zoomRenderProgress, "进度面保持空闲")
        XCTAssertEqual(vm.items, [], "无产物入列")

        // 对照：undo 恢复片段后同一入口生效——缝收到单片段子文档 + `_片段` 目标地址
        model.undo()
        XCTAssertEqual(model.clips.count, 1)
        model.exportSelectedClip()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(seam.calls.count, 1, "有片段时启动渲染")
        XCTAssertEqual(seam.calls.first?.clips, model.clips, "子文档 = 该片段（源区间不变）")
        XCTAssertEqual(
            seam.calls.first?.destinationURL, OfflineZoomRenderer.clipDestinationURL(for: url),
            "目标地址 = `<原名>_片段.mp4` 经缝传入")
        XCTAssertNil(vm.zoomRenderProgress, "完成后进度复位空闲")
    }
}

// MARK: - 配音录制器（Task 11）：起点字段 / 文件名约定 / 片尾自动停 / 录制器纯函数

/// 配音钉测（剪映 02.png「音频-配音」复刻，Task 11）：`EditVoiceover.startOutputTime` 向后兼容
/// 解码与钳制（Ruling L）、`<原名>_配音.m4a` 命名约定、片尾自动停纯函数、录制器 Ruling N 的
/// 文件收尾（时长达标才替换正式文件、不足删临时文件、旧录音保全）与孤儿临时文件匹配。
/// 录制本体依赖麦克风硬件，留 Task 18 真机验收。
final class VoiceoverTests: XCTestCase {
    /// 命名约定：去扩展名的原名 + `_配音.m4a`，且必须是裸文件名（导出时直接拼进成片同目录）。
    func testVoiceoverFileNameConvention() {
        XCTAssertEqual(VoiceoverRecorder.fileName(forSourceName: "clip.mp4"), "clip_配音.m4a")
        XCTAssertEqual(VoiceoverRecorder.fileName(forSourceName: "clip"), "clip_配音.m4a", "无扩展名")
        XCTAssertEqual(VoiceoverRecorder.fileName(forSourceName: "my.clip.v2.mp4"), "my.clip.v2_配音.m4a",
                       "多个点只去最后一个扩展名")
        XCTAssertEqual(VoiceoverRecorder.fileName(forSourceName: "录屏 2026-11-22.mp4"),
                       "录屏 2026-11-22_配音.m4a", "中文名")
        // 裸文件名：带路径的输入不得把目录带进结果
        let bare = VoiceoverRecorder.fileName(forSourceName: "/tmp/录屏/clip.mp4")
        XCTAssertEqual(bare, "clip_配音.m4a")
        XCTAssertFalse(bare.contains("/"))
        XCTAssertEqual(URL(fileURLWithPath: bare).lastPathComponent, bare, "自身即末级路径分量（无目录部分）")
    }

    /// 向后兼容：旧 JSON（无 startOutputTime）→ 0；负值 / NaN / ∞ → 0；roundtrip 保留正值；
    /// encode 恒写 startOutputTime 键。
    func testVoiceoverLegacyJSONDecodesWithZeroStartAndClampsNegative() throws {
        let legacy = #"{"fileName":"配音.m4a","volume":0.8}"#
        let decoded = try JSONDecoder().decode(EditVoiceover.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.startOutputTime, 0, "旧草稿缺键 → 0")
        XCTAssertEqual(decoded, EditVoiceover(fileName: "配音.m4a", volume: 0.8), "缺键解码 == 默认构造")

        let negative = try JSONDecoder().decode(
            EditVoiceover.self,
            from: Data(#"{"fileName":"配音.m4a","volume":0.8,"startOutputTime":-3.5}"#.utf8))
        XCTAssertEqual(negative.startOutputTime, 0, "解码负值钳 0")

        XCTAssertEqual(EditVoiceover(fileName: "配音.m4a", startOutputTime: -1).startOutputTime, 0, "init 负值钳 0")
        XCTAssertEqual(EditVoiceover(fileName: "配音.m4a", startOutputTime: .nan).startOutputTime, 0, "NaN 钳 0")
        XCTAssertEqual(EditVoiceover(fileName: "配音.m4a", startOutputTime: .infinity).startOutputTime, 0, "∞ 钳 0")

        let anchored = EditVoiceover(fileName: "配音.m4a", volume: 0.6, startOutputTime: 30)
        let data = try JSONEncoder().encode(anchored)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.contains("\"startOutputTime\":30"), "encode 恒写起点键（实际 \(json)）")
        XCTAssertEqual(try JSONDecoder().decode(EditVoiceover.self, from: data), anchored, "roundtrip 保留正值")
    }

    /// 片尾自动停：片尾 0.05s 内 true；中途 false；成片时长 0 恒 false。
    @MainActor
    func testShouldAutoStopVoiceover() {
        XCTAssertTrue(ZoomEditorModel.shouldAutoStopVoiceover(playhead: 10 - 0.05, outputDuration: 10), "恰好 0.05 内")
        XCTAssertTrue(ZoomEditorModel.shouldAutoStopVoiceover(playhead: 9.96, outputDuration: 10), "片尾 0.05 内")
        XCTAssertTrue(ZoomEditorModel.shouldAutoStopVoiceover(playhead: 10, outputDuration: 10), "到片尾")
        XCTAssertTrue(ZoomEditorModel.shouldAutoStopVoiceover(playhead: 10.5, outputDuration: 10), "越过片尾")
        XCTAssertFalse(ZoomEditorModel.shouldAutoStopVoiceover(playhead: 9.94, outputDuration: 10), "片尾 0.05 外")
        XCTAssertFalse(ZoomEditorModel.shouldAutoStopVoiceover(playhead: 5, outputDuration: 10), "中途")
        XCTAssertFalse(ZoomEditorModel.shouldAutoStopVoiceover(playhead: 0, outputDuration: 10), "片头")
        XCTAssertFalse(ZoomEditorModel.shouldAutoStopVoiceover(playhead: 0, outputDuration: 0), "时长 0 → false")
        XCTAssertFalse(ZoomEditorModel.shouldAutoStopVoiceover(playhead: 1, outputDuration: 0), "时长 0 → false")
    }

    /// 临时文件：`.<目标名>.rec-<UUID>.m4a`；匹配器只认「隐藏 + .rec-<合法 UUID> + .m4a」。
    func testVoiceoverTemporaryFileNameAndMatcher() {
        let temp = VoiceoverRecorder.temporaryFileName(forDestination: "clip_配音.m4a")
        XCTAssertTrue(temp.hasPrefix(".clip_配音.m4a.rec-"), "隐藏 + 目标名前缀（实际 \(temp)）")
        XCTAssertTrue(temp.hasSuffix(".m4a"), "保留 .m4a 扩展名（AVAudioFile 按扩展名定容器）")
        XCTAssertTrue(VoiceoverRecorder.isTemporaryRecording(fileName: temp))
        XCTAssertNotEqual(temp, VoiceoverRecorder.temporaryFileName(forDestination: "clip_配音.m4a"), "UUID 逐次不同")
        // 非临时文件：正式配音 / 原片 / 系统隐藏文件 / UUID 段不合法 / 非隐藏
        for name in ["clip_配音.m4a", "clip.mp4", ".DS_Store", ".rec-.m4a",
                     ".clip_配音.m4a.rec-not-a-uuid.m4a",
                     "clip_配音.m4a.rec-\(UUID().uuidString).m4a"] {
            XCTAssertFalse(VoiceoverRecorder.isTemporaryRecording(fileName: name), "不应匹配：\(name)")
        }
    }

    /// 时长阈值：≥ 0.2s 且有限才有效；NaN / ∞ 无效。
    func testVoiceoverRecordingDurationThreshold() {
        XCTAssertTrue(VoiceoverRecorder.isUsableDuration(0.2), "恰 0.2s 有效")
        XCTAssertTrue(VoiceoverRecorder.isUsableDuration(12.5))
        XCTAssertFalse(VoiceoverRecorder.isUsableDuration(0.19), "0.19s 视为误触")
        XCTAssertFalse(VoiceoverRecorder.isUsableDuration(0))
        XCTAssertFalse(VoiceoverRecorder.isUsableDuration(.nan))
        XCTAssertFalse(VoiceoverRecorder.isUsableDuration(.infinity))
    }

    /// Ruling N 文件收尾（无引擎）：时长达标 → 临时文件替换正式文件（正式文件不存在则直接落位）；
    /// 不足 → 删临时文件、返回 nil，上一次录音保全；目录里不留残留。
    func testVoiceoverFinalizeReplacesDestinationAndDiscardsShortTake() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceoverFinalize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("clip_配音.m4a")
        func writeTemporary(_ content: String) throws -> URL {
            let url = directory.appendingPathComponent(
                VoiceoverRecorder.temporaryFileName(forDestination: "clip_配音.m4a"))
            try content.write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        func contents() throws -> String { try String(contentsOf: destination, encoding: .utf8) }

        // 首录：正式文件不存在 → 临时文件落位
        let first = try writeTemporary("第一次")
        let landed = try XCTUnwrap(
            VoiceoverRecorder.finalizeTemporaryFile(at: first, destination: destination, duration: 0.5),
            "达标录音返回正式地址")
        XCTAssertEqual(landed.lastPathComponent, "clip_配音.m4a")
        XCTAssertEqual(try contents(), "第一次")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "临时文件已消失")

        // 误触：不足 0.2s → 删临时文件、返回 nil、上一次录音保全
        let short = try writeTemporary("误触")
        XCTAssertNil(try VoiceoverRecorder.finalizeTemporaryFile(at: short, destination: destination, duration: 0.1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: short.path), "过短临时文件已删")
        XCTAssertEqual(try contents(), "第一次", "上一次录音未被动过")

        // 重录：正式文件已在 → 替换为新的
        let second = try writeTemporary("第二次")
        _ = try VoiceoverRecorder.finalizeTemporaryFile(at: second, destination: destination, duration: 3)
        XCTAssertEqual(try contents(), "第二次", "正式文件被替换")
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(leftovers, ["clip_配音.m4a"], "只余正式文件（实际 \(leftovers)）")
    }

    /// 孤儿清理：同目录残留的 `.….rec-<UUID>.m4a` 删除；在途临时文件（本进程录制中）与非临时文件不动。
    func testVoiceoverRemovesOrphanTemporaryFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceoverOrphan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let orphan = directory.appendingPathComponent(
            VoiceoverRecorder.temporaryFileName(forDestination: "old_配音.m4a"))
        let active = directory.appendingPathComponent(
            VoiceoverRecorder.temporaryFileName(forDestination: "live_配音.m4a"))
        let official = directory.appendingPathComponent("old_配音.m4a")
        let movie = directory.appendingPathComponent("old.mp4")
        for url in [orphan, active, official, movie] {
            try Data("x".utf8).write(to: url)
        }

        VoiceoverRecorder.removeOrphanTemporaryFiles(in: directory, excluding: [active.path])

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path), "孤儿临时文件已删")
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path), "在途临时文件不动")
        XCTAssertTrue(FileManager.default.fileExists(atPath: official.path), "正式配音不动")
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path), "原片不动")
    }
}

/// 配音模型接线钉测（Task 11）：起点随配音槽经无关编辑存活（落库 → 草稿回读 → 重开装载）、
/// `setVoiceoverVolume` 钳 0…1 且不动起点、`removeVoiceover` 置 nil（经 applyClipEdit：撤销可恢复）。
@MainActor
final class VoiceoverModelTests: XCTestCase {
    func testVoiceoverModelSetRemoveVolumeCarriesThroughEdits() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceoverModel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("配音夹具.mp4")
        try await EditorMovieFixture.makeMovie(at: url, seconds: 3)
        let item = RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent, sizeBytes: 1, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        XCTAssertEqual(model.outputDuration, 3, accuracy: 0.05, "夹具 3s（起点 2.5 须落在成片内）")

        // 经模型设配音（录制停止时的落库形态：文件名按约定、音量承旧、起点 = 本次播放头）
        let recorded = EditVoiceover(
            fileName: VoiceoverRecorder.fileName(forSourceName: item.name), volume: 0.8, startOutputTime: 2.5)
        XCTAssertEqual(recorded.fileName, "配音夹具_配音.m4a", "文件名按约定")
        model.voiceover = recorded

        // 无关编辑（applyClipEdit 闸）后配音槽含起点存活 + 草稿回读
        model.setBlendMode(.screen)
        XCTAssertEqual(model.blendMode, .screen, "无关编辑确已发生")
        XCTAssertEqual(model.voiceover, recorded, "无关编辑后配音槽（含起点）存活")
        XCTAssertEqual(vm.loadDraft(for: item, sourceDuration: 3).voiceover, recorded, "草稿回读携带起点")

        // 音量钳制，起点不动
        model.setVoiceoverVolume(1.7)
        XCTAssertEqual(model.voiceover?.volume ?? 0, 1, "超限钳到 1")
        XCTAssertEqual(model.voiceover?.startOutputTime ?? -1, 2.5, "改音量不动起点")
        XCTAssertEqual(vm.loadDraft(for: item, sourceDuration: 3).voiceover?.volume ?? 0, 1, "草稿回读音量")
        model.setVoiceoverVolume(-0.5)
        XCTAssertEqual(model.voiceover?.volume ?? -1, 0, "负值钳到 0")
        XCTAssertEqual(vm.loadDraft(for: item, sourceDuration: 3).voiceover?.startOutputTime ?? -1, 2.5)

        // 草稿重开（init 装载面）起点仍在
        let reopened = ZoomEditorModel(item: item, listViewModel: vm)
        XCTAssertEqual(reopened.voiceover?.startOutputTime ?? -1, 2.5, "重开装载起点")
        reopened.prepareForClose()

        // 删除 → nil（经 applyClipEdit：撤销可恢复）
        model.removeVoiceover()
        XCTAssertNil(model.voiceover)
        XCTAssertNil(vm.loadDraft(for: item, sourceDuration: 3).voiceover, "草稿回读已无配音")
        model.undo()
        XCTAssertEqual(model.voiceover?.startOutputTime ?? -1, 2.5, "撤销 removeVoiceover 恢复起点")
        model.prepareForClose()
    }
}
