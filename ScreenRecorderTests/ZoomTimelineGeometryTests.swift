import XCTest

@testable import Hummingbird

/// 时间线条几何钉测（交互层修复）：时间 → 像素映射、把手/段体/背景命中分区、
/// 播放头钳制。旧版这些常量埋在 SwiftUI 视图里（DragGesture 坐标换算），
/// 迁移到 AppKit 后在此钉死。
final class ZoomTimelineGeometryTests: XCTestCase {
    /// 评审 I2：音频车道绘制/命中只取 `volume != nil` 的帧；纯变换帧排除且保留原数组下标。
    func testAudioLaneKeyframeEntriesExcludeTransformOnlyFrames() {
        let scaleOnly = EditKeyframe(outputTime: 1, scale: 1.5)
        let volume = EditKeyframe(outputTime: 2, volume: 0.4)
        let rotationOnly = EditKeyframe(outputTime: 3, rotationDegrees: 90)
        let entries = ZoomTimelineCanvas.volumeKeyframeEntries([scaleOnly, volume, rotationOnly])
        XCTAssertEqual(entries.map(\.index), [1], "只有音量帧进音频车道")
        XCTAssertEqual(entries.first?.keyframe, volume)
        XCTAssertTrue(ZoomTimelineCanvas.volumeKeyframeEntries([scaleOnly, rotationOnly]).isEmpty,
                      "纯变换帧不画/不可命中")
    }

    func testScaleIsWidthOverDuration() {
        XCTAssertEqual(ZoomTimelineGeometry.scale(width: 600, sourceDuration: 60), 10)
        XCTAssertEqual(ZoomTimelineGeometry.scale(width: 300, sourceDuration: 2), 150)
    }

    func testScaleDegradesToPositiveFloorWhenDurationNotReady() {
        // 源时长 0（媒体信息未就绪）→ 600 / 0.001（旧版 max(0.001) 同款退化口径）。
        XCTAssertEqual(
            ZoomTimelineGeometry.scale(width: 600, sourceDuration: 0),
            600 / 0.001,
            accuracy: 1e-6)
    }

    func testBlocksMapTimeRangeToPixels() {
        let blocks = ZoomTimelineGeometry.blocks(
            ranges: [(index: 0, start: 1, end: 3), (index: 1, start: 5, end: 6)],
            scale: 10,
            height: 64)
        // 叠层车道挪移（C-1 Task 5 有意行为变更）：块带从画布 [4, 60] 下移进视频带
        // [16, 28]（上缘让出叠层车道 16pt）→ 块 y = 16+4、高 = 12−8 = 4。
        XCTAssertEqual(blocks, [
            ZoomTimelineGeometry.Block(index: 0, rect: CGRect(x: 10, y: 20, width: 20, height: 4)),
            ZoomTimelineGeometry.Block(index: 1, rect: CGRect(x: 50, y: 20, width: 10, height: 4))
        ])
    }

    func testBlocksClampNegativeStartToZero() {
        let blocks = ZoomTimelineGeometry.blocks(
            ranges: [(index: 0, start: -2, end: 1)], scale: 10, height: 64)
        XCTAssertEqual(blocks[0].rect.minX, 0)
        XCTAssertEqual(blocks[0].rect.width, 30) // 端差 3s × 10（宽按端差不按起点钳制）
    }

    func testZeroLengthSegmentKeepsMinimumVisibleWidth() {
        let blocks = ZoomTimelineGeometry.blocks(
            ranges: [(index: 0, start: 1, end: 1)], scale: 10, height: 64)
        XCTAssertEqual(blocks[0].rect.width, ZoomTimelineGeometry.minimumBlockWidth)
    }

    func testHitBackgroundOutsideAllBlocks() {
        let blocks = ZoomTimelineGeometry.blocks(
            ranges: [(index: 0, start: 1, end: 3)], scale: 10, height: 64)
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 5, y: 22), in: blocks), .background)
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 100, y: 22), in: blocks), .background)
        // 纵向越界（块带外）也算背景——叠层车道挪移后段块只占 [20, 24]。
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 20, y: 1), in: blocks), .background)
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 20, y: 30), in: blocks), .background,
                       "块带上方（让位给叠层车道区域）→ 背景")
    }

    func testHitSplitsBlockIntoLeadingBodyTrailing() {
        // 块 x ∈ [10, 30)：把手各 8pt → 前把手 x ≤ 18、后把手 x ≥ 22、段体 18 < x < 22。
        // 叠层车道挪移（C-1 Task 5 有意行为变更）：块带下移 → 探针 y 从 30 改 22（块带 [20, 24]）。
        let blocks = ZoomTimelineGeometry.blocks(
            ranges: [(index: 0, start: 1, end: 3)], scale: 10, height: 64)
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 12, y: 22), in: blocks), .leadingHandle(index: 0))
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 20, y: 22), in: blocks), .segment(index: 0))
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 28, y: 22), in: blocks), .trailingHandle(index: 0))
    }

    func testNarrowBlockPrefersLeadingHandle() {
        // 最小宽 2pt 的窄段：两端把手重叠，入点把手优先（与视觉自左向右一致）。
        // 叠层车道挪移（C-1 Task 5 有意行为变更）：探针 y 从 30 改 22。
        let blocks = ZoomTimelineGeometry.blocks(
            ranges: [(index: 0, start: 1, end: 1)], scale: 10, height: 64)
        XCTAssertEqual(
            ZoomTimelineGeometry.hit(at: CGPoint(x: 10.5, y: 22), in: blocks),
            .leadingHandle(index: 0))
    }

    func testHitReturnsOwnIndexForEachBlock() {
        // 块 0 x∈[0,20)、块 1 x∈[40,60)；各取把手区内一点（minX+3 < 把手宽 8）。
        // 叠层车道挪移（C-1 Task 5 有意行为变更）：探针 y 从 30 改 22。
        let blocks = ZoomTimelineGeometry.blocks(
            ranges: [(index: 0, start: 0, end: 2), (index: 1, start: 4, end: 6)],
            scale: 10, height: 64)
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 3, y: 22), in: blocks), .leadingHandle(index: 0))
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 43, y: 22), in: blocks), .leadingHandle(index: 1))
        // 段体区（两端把手之间）同样按块归属。
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 10, y: 22), in: blocks), .segment(index: 0))
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 50, y: 22), in: blocks), .segment(index: 1))
    }

    func testPlayheadXClampsToStripBounds() {
        XCTAssertEqual(ZoomTimelineGeometry.playheadX(playhead: 2, scale: 10, width: 100), 20)
        // zoom 平移语义（批次 1）：左界外钳到 −playheadWidth（线宽距离，线全隐）。
        XCTAssertEqual(ZoomTimelineGeometry.playheadX(playhead: -5, scale: 10, width: 100), -1.5)
        XCTAssertEqual(ZoomTimelineGeometry.playheadX(playhead: 100, scale: 10, width: 100), 98.5)
    }

    /// 缩放/平移映射钉测（2026-11-21 剪映对齐·批次 1）：time↔x 往返 + offset 钳制。
    func testZoomMappingAndOffsetClamp() {
        let pxPerSec = ZoomTimelineGeometry.pxPerSec(width: 664, sourceDuration: 48.4, zoom: 4)
        XCTAssertEqual(pxPerSec, 664 / 12.1, accuracy: 1e-9)
        XCTAssertEqual(ZoomTimelineGeometry.timeToX(15, pxPerSec: pxPerSec, offset: 10),
                       5 * pxPerSec, accuracy: 1e-9)
        XCTAssertEqual(
            ZoomTimelineGeometry.xToTime(ZoomTimelineGeometry.timeToX(15, pxPerSec: pxPerSec, offset: 10),
                                         pxPerSec: pxPerSec, offset: 10),
            15, accuracy: 1e-9, "time↔x 往返保值")
        XCTAssertEqual(ZoomTimelineGeometry.clampedOffset(100, sourceDuration: 48.4, zoom: 4),
                       48.4 - 12.1, accuracy: 1e-9, "右界 = 源时长 − 可视时长")
        XCTAssertEqual(ZoomTimelineGeometry.clampedOffset(-1, sourceDuration: 48.4, zoom: 4), 0)
        XCTAssertEqual(ZoomTimelineGeometry.clampedOffset(0, sourceDuration: 48.4, zoom: 1), 0,
                       "zoom 1 平移恒 0")
    }

    /// 吸附钉测（剪映对齐）：容差内吸最近磁点、容差外原值、零容差不吸附。
    func testSnappedToNearestCandidateWithinTolerance() {
        let candidates: [TimeInterval] = [0, 3.0, 3.19, 12.18, 48.4]
        XCTAssertEqual(ZoomTimelineGeometry.snapped(3.21, candidates: candidates, toleranceSeconds: 0.1),
                       3.19, "容差内吸最近磁点")
        XCTAssertEqual(ZoomTimelineGeometry.snapped(3.5, candidates: candidates, toleranceSeconds: 0.1),
                       3.5, "容差外原值")
        XCTAssertEqual(ZoomTimelineGeometry.snapped(3.05, candidates: candidates, toleranceSeconds: 0.1),
                       3.0, "等距取先入者（确定性）")
        XCTAssertEqual(ZoomTimelineGeometry.snapped(3.5, candidates: candidates, toleranceSeconds: 0),
                       3.5, "零容差 = 不吸附")
    }

    /// 磁吸主逻辑钉测（剪映对齐·粘滞/邻近/穿越/无吸附四态；穿越态是「快速拖动事件
    /// 合并跳过容差窗」的根因修复——磁吸「体感不存在」的解药）。
    func testMagnetSnap() {
        let candidates: [TimeInterval] = [0, 3.0, 3.19, 12.18, 48.4]
        // 邻近：容差内吸最近
        XCTAssertEqual(
            ZoomTimelineGeometry.magnetSnap(proposed: 3.15, previous: nil, activeSnap: nil,
                                            candidates: candidates, toleranceSeconds: 0.1)?.time,
            3.19)
        // 粘滞：上一吸附点在 1.5× 容差内 → 咬住不放（即使已出邻近容差）
        XCTAssertEqual(
            ZoomTimelineGeometry.magnetSnap(proposed: 3.32, previous: 3.32, activeSnap: 3.19,
                                            candidates: candidates, toleranceSeconds: 0.1)?.time,
            3.19, "1.5×容差内粘滞咬住")
        // 粘滞解除：拉出 1.5× 容差且邻近无磁点 → 无吸附
        XCTAssertNil(
            ZoomTimelineGeometry.magnetSnap(proposed: 3.4, previous: 3.32, activeSnap: 3.19,
                                            candidates: candidates, toleranceSeconds: 0.1))
        // 穿越：光标从 3.5 一步跳到 12.5（事件合并形态）——路径跨过 12.18 → 吸之
        XCTAssertEqual(
            ZoomTimelineGeometry.magnetSnap(proposed: 12.5, previous: 3.5, activeSnap: nil,
                                            candidates: candidates, toleranceSeconds: 0.1)?.time,
            12.18, "快速拖动跨越磁点也吸附")
        // 穿越：反方向
        XCTAssertEqual(
            ZoomTimelineGeometry.magnetSnap(proposed: 2.9, previous: 3.5, activeSnap: nil,
                                            candidates: candidates, toleranceSeconds: 0.1)?.time,
            3.0, "反向跨越同样吸附")
        // 无吸附：容差外且路径无磁点
        XCTAssertNil(
            ZoomTimelineGeometry.magnetSnap(proposed: 6.0, previous: 5.8, activeSnap: nil,
                                            candidates: candidates, toleranceSeconds: 0.1))
        // 零容差 = 磁吸关闭
        XCTAssertNil(
            ZoomTimelineGeometry.magnetSnap(proposed: 3.19, previous: 3.19, activeSnap: nil,
                                            candidates: candidates, toleranceSeconds: 0))
        // 穿越不吸「被拖段自身端点」的语义由调用方排除候选保证（magnetSnap 不再单测）
    }

    /// 波形桶区间钳制钉测（2026-11-21 draw 崩溃回归）：源时间超桶表时两端都钳。
    func testClampedBucketRange() {
        // 正常区间
        XCTAssertEqual(
            ZoomTimelineGeometry.clampedBucketRange(sourceStart: 0.30, sourceEnd: 0.50,
                                                    bucketSeconds: 0.02, count: 100),
            15...25)
        // 起点超桶表上界（音轨短于视频）→ 两端钳到 count-1，不越界
        XCTAssertEqual(
            ZoomTimelineGeometry.clampedBucketRange(sourceStart: 900, sourceEnd: 901,
                                                    bucketSeconds: 0.02, count: 100),
            99...99, "超上界钳 count-1（曾交换后越界崩溃）")
        // 负时间钳 0
        XCTAssertEqual(
            ZoomTimelineGeometry.clampedBucketRange(sourceStart: -1, sourceEnd: 0.04,
                                                    bucketSeconds: 0.02, count: 100),
            0...2)
        // 倒序区间自动交换
        XCTAssertEqual(
            ZoomTimelineGeometry.clampedBucketRange(sourceStart: 0.50, sourceEnd: 0.30,
                                                    bucketSeconds: 0.02, count: 100),
            15...25)
        XCTAssertNil(ZoomTimelineGeometry.clampedBucketRange(sourceStart: 0, sourceEnd: 1,
                                                             bucketSeconds: 0.02, count: 0))
    }

    /// 车道判定钉测（2026-11-22 双击音频道不加关键帧回归 + 剪映复刻改版）：
    /// 非翻转坐标 y=0 在底部，音频子行 = 底部 16pt。
    func testAudioLaneDetection() {
        let height: CGFloat = 84
        XCTAssertTrue(ZoomTimelineGeometry.isAudioLane(y: 0, height: height), "底边 = 音频子行")
        XCTAssertTrue(ZoomTimelineGeometry.isAudioLane(y: 15, height: height), "16pt 以内 = 音频子行")
        XCTAssertFalse(ZoomTimelineGeometry.isAudioLane(y: 16, height: height), "16pt 起 = 视频缩略图带")
        XCTAssertFalse(ZoomTimelineGeometry.isAudioLane(y: 80, height: height), "顶部（ruler 区）= 视频带")
        XCTAssertFalse(ZoomTimelineGeometry.isAudioLane(y: 10, height: 0), "零高退化")
    }

    /// Q4（快赢批）：时间线缩放块铺排走**成品轴**——倒放镜像/跨剪切拆分；块下标保留
    /// 源段下标（命中/选中/删除仍按段下标寻址）。此前块直接画 `segments` 源坐标，比例尺
    /// 却是成品轴——有剪切点/倒放时错位。
    func testZoomBlockRangesMapToOutputAxisWithReversedMirror() {
        // clips：正向 [0,1) + 倒放 [1,3)；zoom 段 [0.5,2) 跨接缝
        let document = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 1),
            EditClip(sourceStart: 1, sourceEnd: 3, reversed: true),
        ], zoomSegments: [])
        let displayed: [(index: Int, start: TimeInterval, end: TimeInterval)] = [(7, 0.5, 2.0)]
        let ranges = ZoomTimelineCanvas.zoomBlockRanges(displayed: displayed, document: document)
        XCTAssertEqual(ranges.count, 2, "跨接缝拆两块")
        XCTAssertEqual(ranges[0].index, 7, "块下标保留源段下标")
        XCTAssertEqual(ranges[0].start, 0.5, accuracy: 1e-9, "正向段交集 [0.5,1) 原样")
        XCTAssertEqual(ranges[0].end, 1.0, accuracy: 1e-9)
        XCTAssertEqual(ranges[1].start, 2.0, accuracy: 1e-9, "倒放镜像：源 2 → 输出 2（块起点）")
        XCTAssertEqual(ranges[1].end, 3.0, accuracy: 1e-9, "倒放镜像：源 1 → 输出 3（块终点）")
        // 与映射真源逐点一致
        XCTAssertEqual(document.outputTime(forSourceTime: 2.0) ?? -1, ranges[1].start, accuracy: 1e-9)
        XCTAssertEqual(document.outputTime(forSourceTime: 1.0) ?? -1, ranges[1].end, accuracy: 1e-9)
        // 像素：镜像块画在成品轴 [20,30)（源坐标 [10,20) 会画错位——变异还原正向公式即红）。
        // 叠层车道挪移（C-1 Task 5 有意行为变更）：块带下移 → 块 y/高 4/56 → 20/4。
        let blocks = ZoomTimelineGeometry.blocks(ranges: ranges, scale: 10, height: 64)
        XCTAssertEqual(blocks[1].rect, CGRect(x: 20, y: 20, width: 10, height: 4))
    }

    /// Task 3（快赢批 E）：定格窗内铺缩放块（与画面实际缩放形态一致）。定格窗画面恒为
    /// 冻结帧 s——该帧落在 zoom 段（源轴半开 [start, end)）内时整窗按该缩放绘制，
    /// 块须铺满定格**输出窗**，与相邻普通段块连续无缺口（此前源区间退化 [s, s) 无交集
    /// → 定格窗漏块，画面在缩放、块却断档）。
    func testZoomBlockRangesCoversFreezeWindow() {
        // clips：正向 [0,2) + 定格 @2 占输出 1s + 正向 [2,4)；zoom 段 [1,3) 覆盖冻结点 2
        let document = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 2),
            EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 1),
            EditClip(sourceStart: 2, sourceEnd: 4),
        ], zoomSegments: [])
        let displayed: [(index: Int, start: TimeInterval, end: TimeInterval)] = [(3, 1.0, 3.0)]
        let ranges = ZoomTimelineCanvas.zoomBlockRanges(displayed: displayed, document: document)
        XCTAssertEqual(ranges.count, 3, "普通段交集 [1,2) + 定格窗 [2,3) + 普通段交集 [3,4)")
        XCTAssertEqual(ranges[0].start, 1.0, accuracy: 1e-9)
        XCTAssertEqual(ranges[0].end, 2.0, accuracy: 1e-9)
        XCTAssertEqual(ranges[1].start, 2.0, accuracy: 1e-9, "定格输出窗 [2,3) 认领")
        XCTAssertEqual(ranges[1].end, 3.0, accuracy: 1e-9)
        XCTAssertEqual(ranges[2].start, 3.0, accuracy: 1e-9)
        XCTAssertEqual(ranges[2].end, 4.0, accuracy: 1e-9)
        // 块下标保留源段下标（命中/选中/删除仍按段下标寻址）
        XCTAssertTrue(ranges.allSatisfy { $0.index == 3 })
        // 与相邻普通段块连续无缺口
        XCTAssertEqual(ranges[0].end, ranges[1].start, accuracy: 1e-9)
        XCTAssertEqual(ranges[1].end, ranges[2].start, accuracy: 1e-9)
        // 认领的块 == compositionPlacements 里定格段的输出区间（同一真源）
        guard let frozen = EditDocument.compositionPlacements(document).first(where: \.isFrozen) else {
            XCTFail("测试文档应含定格落位")
            return
        }
        XCTAssertTrue(ranges.contains {
            $0.start == frozen.outputStart && $0.end == frozen.outputStart + frozen.outputDuration
        }, "定格窗块 == 落位输出区间")
    }

    /// Task 3 反向闸：无缩放就无块——纯定格文档（无 zoom 段）不产出任何块；
    /// zoom 段**不覆盖**冻结点（半开口径：段出点 == s 不算覆盖）时定格窗同样不铺
    ///（窗内画面未被缩放，铺块会谎报形态）。
    func testZoomBlockRangesFreezeOnlyDocument() {
        // 纯定格、无 zoom 段 → displayed 空 → 无块
        let document = EditDocument(clips: [
            EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 1),
        ], zoomSegments: [])
        XCTAssertTrue(
            ZoomTimelineCanvas.zoomBlockRanges(displayed: [], document: document).isEmpty,
            "无 zoom 段 → 无块（避免误铺）")
        // zoom 段 [0.5,2) 恰止于冻结点 2（半开不含）→ 只铺普通段块，定格窗留空
        let straddling = EditDocument(clips: [
            EditClip(sourceStart: 0, sourceEnd: 2),
            EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 1),
            EditClip(sourceStart: 2, sourceEnd: 4),
        ], zoomSegments: [])
        let displayed: [(index: Int, start: TimeInterval, end: TimeInterval)] = [(0, 0.5, 2.0)]
        let ranges = ZoomTimelineCanvas.zoomBlockRanges(displayed: displayed, document: straddling)
        XCTAssertEqual(ranges.count, 1, "段出点 == 冻结点 → 不认领定格窗")
        XCTAssertEqual(ranges[0].start, 0.5, accuracy: 1e-9)
        XCTAssertEqual(ranges[0].end, 2.0, accuracy: 1e-9)
    }

    /// 时间码钉测（剪映同款 HH:MM:SS:FF @30）。
    func testTimecodeFormat() {
        XCTAssertEqual(ZoomTimelineGeometry.timecode(0), "00:00:00:00")
        XCTAssertEqual(ZoomTimelineGeometry.timecode(13.939), "00:00:13:28",
                       "13.939×30 = 418.17 → 418 帧 = 13s28f")
        XCTAssertEqual(ZoomTimelineGeometry.timecode(3661.5), "01:01:01:15", "小时段")
        XCTAssertEqual(ZoomTimelineGeometry.timecode(-1), "—")
        XCTAssertEqual(ZoomTimelineGeometry.timecode(.nan), "—")
        XCTAssertEqual(ZoomTimelineGeometry.timecode(1, fps: 0), "—")
    }

    // MARK: - 覆盖轨叠层车道（C-1 Task 5：车道贴 ruler 下缘，视频带让出上缘 16pt）

    /// 车道矩形（y 向上）：minY = height − rulerHeight − overlayLaneHeight，紧贴 ruler
    /// 下缘；与挪移后的视频带恰共缘（纵向不相交），两者并集 == 旧视频带 ∪ 车道。
    func testOverlayLaneRectSitsUnderRuler() {
        let lane = ZoomTimelineGeometry.overlayLaneRect(height: 100, width: 320)
        XCTAssertEqual(lane, CGRect(x: 0, y: 64, width: 320, height: 16),
                       "100 − 20 − 16 = 64：车道紧贴 ruler 下缘")
        let band = ZoomTimelineGeometry.videoBandRect(height: 100, width: 320)
        XCTAssertEqual(band.maxY, lane.minY, accuracy: 1e-9,
                       "车道与视频带恰共缘（带上缘让位给车道）")
        XCTAssertLessThanOrEqual(band.maxY, lane.minY, "纵向不相交")
        // 并集 == 旧视频带 ∪ 车道：旧带 [16, 80]（车道让位前占其上缘）→ 并集仍 [16, 80]
        XCTAssertEqual(lane.union(band), CGRect(x: 0, y: 16, width: 320, height: 64),
                       "并集 == 旧视频带 ∪ 车道")
    }

    /// 视频带几何有意行为变更（叠层车道挪移）：top 相比旧值（height − rulerHeight）
    /// 下移 16pt（= overlayLaneHeight），bottom 仍 audioLaneHeight。
    func testVideoBandRectShrinksByLane() {
        let band = ZoomTimelineGeometry.videoBandRect(height: 100, width: 320)
        XCTAssertEqual(band.maxY, 100 - ZoomTimelineGeometry.rulerHeight
            - ZoomTimelineGeometry.overlayLaneHeight, accuracy: 1e-9,
                       "band.top 相比旧值（height − rulerHeight）下移 overlayLaneHeight")
        XCTAssertEqual(band.minY, ZoomTimelineGeometry.audioLaneHeight, accuracy: 1e-9,
                       "bottom 仍 audioLaneHeight")
    }

    /// 车道命中（纯函数）：x→时间→落窗元素 [start, end) 半开；块外 nil。
    func testOverlayHitInsideAndOutside() {
        let lane = ZoomTimelineGeometry.overlayLaneRect(height: 100, width: 320)
        let overlays: [(id: String, start: TimeInterval, end: TimeInterval)] = [("a", 1, 2)]
        // pxPerSec 100、offset 0 → 块 x ∈ [100, 200)
        XCTAssertEqual(
            ZoomTimelineGeometry.overlayHit(
                x: 150, laneRect: lane, overlays: overlays, pxPerSec: 100, offset: 0),
            "a", "块内 x → id")
        XCTAssertNil(
            ZoomTimelineGeometry.overlayHit(
                x: 50, laneRect: lane, overlays: overlays, pxPerSec: 100, offset: 0),
            "块左外 → nil")
        XCTAssertNil(
            ZoomTimelineGeometry.overlayHit(
                x: 250, laneRect: lane, overlays: overlays, pxPerSec: 100, offset: 0),
            "块右外 → nil")
        XCTAssertNil(
            ZoomTimelineGeometry.overlayHit(
                x: 200, laneRect: lane, overlays: overlays, pxPerSec: 100, offset: 0),
            "半开 [start, end)：t == end 不算块内")
    }

    /// 时间重叠的元素：命中取**数组后者**（= 车道块 z 顶，与数组序绘制一致）。
    func testOverlayHitOverlappingTakesLaterArrayIndex() {
        let lane = ZoomTimelineGeometry.overlayLaneRect(height: 100, width: 320)
        let overlays: [(id: String, start: TimeInterval, end: TimeInterval)] = [
            ("early", 1, 3), ("late", 2, 4)]
        XCTAssertEqual(
            ZoomTimelineGeometry.overlayHit(
                x: 250, laneRect: lane, overlays: overlays, pxPerSec: 100, offset: 0),
            "late", "重叠区取数组后者（z 顶）")
        XCTAssertEqual(
            ZoomTimelineGeometry.overlayHit(
                x: 150, laneRect: lane, overlays: overlays, pxPerSec: 100, offset: 0),
            "early", "仅先者覆盖区取先者")
    }
}

/// 接缝号映射钉测（2026-11-22「多个删除没法设置转场」回归）：seamPositions 下标 j
/// ↔ 接缝号 j+1——裸下标曾致右键第一缝加转场被 validate 丢弃、其余缝错位一档。
final class SeamNumberMappingTests: XCTestCase {
    func testHitReturnsSeamNumberNotPositionIndex() {
        // 三 clip，接缝白线在 x = 100 / 200 / 300（位置下标 0/1/2 ↔ 接缝号 1/2/3）
        // 点第一条白线（位置下标 0）→ 接缝号 1（validate/转场键即此号）
        let first = ZoomTimelineGeometry.hit(
            at: CGPoint(x: 102, y: 30),
            zoomBlocks: [], seamPositions: [100, 200, 300], height: 64)
        guard case .seamHandle(let seam1) = first else {
            XCTFail("白线上应命中接缝，实得 \(first)")
            return
        }
        XCTAssertEqual(seam1, 1, "位置下标 0 → 接缝号 1（裸下标曾致此缝加转场被丢弃）")
        // 点第二条白线（位置下标 1）→ 接缝号 2
        let second = ZoomTimelineGeometry.hit(
            at: CGPoint(x: 202, y: 30),
            zoomBlocks: [], seamPositions: [100, 200, 300], height: 64)
        guard case .seamHandle(let seam2) = second else {
            XCTFail("第二条白线应命中接缝，实得 \(second)")
            return
        }
        XCTAssertEqual(seam2, 2, "位置下标 1 → 接缝号 2")
    }

    func testHitBackgroundBeyondHotzone() {
        let hit = ZoomTimelineGeometry.hit(
            at: CGPoint(x: 150, y: 30),
            zoomBlocks: [],
            seamPositions: [100, 200, 300],
            height: 64)
        XCTAssertEqual(hit, .background, "距白线 >4pt = 背景（波纹删除可武装）")
    }
}

/// 刻度尺钉测（剪映 01.png 像素复刻）：主刻度间隔自适应 + mm:ss 标签。
final class RulerTests: XCTestCase {
    func testRulerIntervalAdapts() {
        // 14px/s（zoom 1 @664pt/48.4s）：0.5s = 7pt ✗、1s = 14 ✗……3s = 41 ✗、5s = 70 ✗、10s = 140 ✓
        XCTAssertEqual(ZoomTimelineGeometry.rulerInterval(pxPerSec: 13.7), 10)
        // 高倍放大 200×：0.5s 即 ≥72pt
        XCTAssertEqual(ZoomTimelineGeometry.rulerInterval(pxPerSec: 300), 0.5)
        // 极低像素率全档不满足 → 回退最大 120s
        XCTAssertEqual(ZoomTimelineGeometry.rulerInterval(pxPerSec: 0.1), 120)
    }

    func testRulerLabel() {
        XCTAssertEqual(ZoomTimelineGeometry.rulerLabel(0), "00:00")
        XCTAssertEqual(ZoomTimelineGeometry.rulerLabel(3), "00:03")
        XCTAssertEqual(ZoomTimelineGeometry.rulerLabel(66), "01:06")
    }
}

/// Task 19b 时间线格线钉测（jy.png + 02.png 双参照）：帧级阈值开关、细分步长切换
///（帧级 = 逐帧，秒级 = major/5 维持现状——brief 裁定）、刻度枚举（含平移补齐）、
/// 格线几何（ruler 底 → 视图底 1px，与细分刻度同位）、刻度高度微调常量。
final class TimelineGridlineTests: XCTestCase {
    // MARK: 帧格线阈值（行为级：pxPerFrame = pxPerSec / fps ≥ 6）

    func testFrameGridThresholdOn() {
        XCTAssertTrue(ZoomTimelineGeometry.isFrameGridActive(pxPerSec: 180, fps: 30),
                      "180/30 = 6 → 恰达阈值 on")
        XCTAssertTrue(ZoomTimelineGeometry.isFrameGridActive(pxPerSec: 300, fps: 30),
                      "300/30 = 10 → on")
        XCTAssertTrue(ZoomTimelineGeometry.isFrameGridActive(pxPerSec: 150, fps: 24),
                      "150/24 = 6.25 → on")
    }

    func testFrameGridThresholdOff() {
        XCTAssertFalse(ZoomTimelineGeometry.isFrameGridActive(pxPerSec: 60, fps: 30),
                       "60/30 = 2 → off")
        XCTAssertFalse(ZoomTimelineGeometry.isFrameGridActive(pxPerSec: 179.9, fps: 30),
                       "恰低于阈值 → off")
        XCTAssertFalse(ZoomTimelineGeometry.isFrameGridActive(pxPerSec: 1000, fps: 0),
                       "fps ≤ 0 退化保护 → off")
        XCTAssertFalse(ZoomTimelineGeometry.isFrameGridActive(pxPerSec: 1000, fps: -30),
                       "负 fps → off")
    }

    // MARK: 细分步长（秒级 = major/5 维持；帧级 = 1/fps 逐帧）

    func testMinorStepSecondsModeKeepsMajorOverFive() {
        XCTAssertEqual(
            ZoomTimelineGeometry.rulerMinorStep(major: 5, frameGridActive: false, fps: 30), 1,
            "秒级细分 = 主刻度/5（jy.png 口径，brief 裁定维持现状）")
        XCTAssertEqual(
            ZoomTimelineGeometry.rulerMinorStep(major: 1, frameGridActive: false, fps: 60),
            0.2, accuracy: 1e-12)
    }

    func testMinorStepFrameModeSwitchesToPerFrame() {
        XCTAssertEqual(
            ZoomTimelineGeometry.rulerMinorStep(major: 1, frameGridActive: true, fps: 30),
            1.0 / 30.0, accuracy: 1e-12, "帧级细分切换为逐帧")
        XCTAssertEqual(
            ZoomTimelineGeometry.rulerMinorStep(major: 0.5, frameGridActive: true, fps: 60),
            1.0 / 60.0, accuracy: 1e-12)
    }

    // MARK: 刻度枚举（标尺刻度与格线共用同一 x 源）

    func testTickTimesEnumeratesSpanPlusMajorBleed() {
        // offset = 0：0, 0.5, …, 11.0（span 10 + major 1 出血）→ 23 条，与旧标尺循环同口径
        let times = ZoomTimelineGeometry.tickTimes(
            offset: 0, visibleSpan: 10, step: 0.5, major: 1, pxPerSec: 100)
        XCTAssertEqual(times.first, 0, "offset = 0 从 0 起（旧循环同口径）")
        XCTAssertEqual(times.last ?? -1, 11.0, accuracy: 1e-9, "上界 = span + major（出血）")
        XCTAssertEqual(times.count, 23)
    }

    func testTickTimesCoversPannedRightEdge() {
        // offset = 3：旧循环上界漏乘 offset，平移后右侧大半无刻度；现上界含 offset。
        let panned = ZoomTimelineGeometry.tickTimes(
            offset: 3, visibleSpan: 10, step: 0.5, major: 1, pxPerSec: 100)
        XCTAssertEqual(panned.last ?? -1, 14.0, accuracy: 1e-9,
                       "上界 = offset + span + major（平移后右缘补齐）")
        XCTAssertTrue(panned.allSatisfy { $0.truncatingRemainder(dividingBy: 0.5).magnitude < 1e-9 },
                      "仍落步进格上")
    }

    func testTickTimesZeroStepDegradesToEmpty() {
        XCTAssertTrue(ZoomTimelineGeometry.tickTimes(
            offset: 0, visibleSpan: 10, step: 0, major: 1, pxPerSec: 100).isEmpty,
                      "零步长退化 → 空（不无限循环）")
        XCTAssertTrue(ZoomTimelineGeometry.tickTimes(
            offset: 0, visibleSpan: 10, step: .nan, major: 1, pxPerSec: 100).isEmpty,
                      "非有限步长退化 → 空")
    }

    // MARK: 轨道区格线几何（ruler 底 → 视图底、1px、与细分刻度同位）

    func testGridlineRectsAlignWithMinorTicks() {
        let rects = ZoomTimelineGeometry.gridlineRects(
            tickXs: [0, 16.666_7, 33.333_3], rulerTop: 140)
        XCTAssertEqual(rects.count, 3)
        XCTAssertEqual(rects[0], CGRect(x: -0.5, y: 0, width: 1, height: 140),
                       "x − 0.5 落像素缝、全高 rulerTop、1px 宽")
        XCTAssertEqual(rects[1], CGRect(x: 16.166_7, y: 0, width: 1, height: 140))
        XCTAssertEqual(rects[2], CGRect(x: 32.833_3, y: 0, width: 1, height: 140))
    }

    // MARK: 刻度高度常量（jy.png 对照微调）

    func testRulerTickHeights() {
        XCTAssertEqual(ZoomTimelineGeometry.rulerMajorTickHeight, 14, "主刻度 10 → 14pt")
        XCTAssertEqual(ZoomTimelineGeometry.rulerMinorTickHeight, 7, "细分 5 → 7pt")
        XCTAssertEqual(ZoomTimelineGeometry.frameTickHeight, 4, "帧级细分 1px × 4pt（行为级）")
        XCTAssertEqual(ZoomTimelineGeometry.frameGridMinPxPerFrame, 6, "帧级阈值钉死")
    }

    // MARK: 生效帧率取数（.source → 30，改档按档）

    @MainActor
    func testEffectiveFPSResolvesChoiceWithSourceFallback30() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GridlineFPS-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = RecordingFileMetadata(
            id: directory.appendingPathComponent("帧率.mp4"),
            url: directory.appendingPathComponent("帧率.mp4"),
            name: "帧率.mp4", sizeBytes: 0, createdAt: nil, duration: nil)
        let vm = RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
        let model = ZoomEditorModel(item: item, listViewModel: vm)

        XCTAssertEqual(model.effectiveFPS, 30, ".source（fpsChoice.fps == nil）按源 30")
        model.fpsChoice = .fps60
        XCTAssertEqual(model.effectiveFPS, 60, "改档按档")
        model.fpsChoice = .fps24
        XCTAssertEqual(model.effectiveFPS, 24)
        model.fpsChoice = .fps30
        XCTAssertEqual(model.effectiveFPS, 30)
        model.fpsChoice = .source
        XCTAssertEqual(model.effectiveFPS, 30, "回 .source 再落 30")
    }

    // MARK: 轨道格线密度地板（Minor 1：超长素材全览防灰洗；控制者裁定 6pt）

    /// 地板阈值钉死：6pt（控制者裁定——4pt 下 70min ≈5.71pt 仍画 ≈175 条，灰洗未消除）。
    func testGridlineMinSpacingConstant() {
        XCTAssertEqual(ZoomTimelineGeometry.gridlineMinSpacingPx, 6, "密度地板钉死 6pt")
    }

    /// 正常缩放（major=1s 档，1000pt/12s → 83.3pt/s，细分 0.2s = 16.7pt）→ 画。
    func testGridlineDensityFloorDrawsAtNormalZoom() {
        XCTAssertTrue(ZoomTimelineGeometry.shouldDrawGridlines(minorSpacingPx: 16.7),
                      "细分 16.7pt ≥ 6 → 画")
        XCTAssertTrue(ZoomTimelineGeometry.shouldDrawGridlines(minorSpacingPx: 6),
                      "恰 6pt → 画（含边界）")
    }

    /// 超长素材全览（rulerInterval 回退 120s 档、minor = 24s）：
    /// - 3 小时 / 1000pt：24 × 1000/10800 ≈ 2.22pt → 跳过（约 450 条全高线灰洗）；
    /// - 70 分钟 / 1000pt：24 × 1000/4200 ≈ 5.71pt → 跳过（≈175 条，用户实际参照场景）。
    func testGridlineDensityFloorSkipsLongAssetOverviews() {
        XCTAssertFalse(ZoomTimelineGeometry.shouldDrawGridlines(minorSpacingPx: 2.22),
                       "3h/1000pt 细分 ≈2.22pt < 6 → 跳过格线（防灰洗）")
        XCTAssertFalse(ZoomTimelineGeometry.shouldDrawGridlines(minorSpacingPx: 5.99),
                       "恰低于地板 → 跳过")
        XCTAssertFalse(ZoomTimelineGeometry.shouldDrawGridlines(minorSpacingPx: 5.71),
                       "70min/1000pt 细分 ≈5.71pt < 6 → 跳过（用户参照场景灰洗消除）")
    }

    /// 帧级细分（逐帧 1/fps；帧格线阈值已保证 pxPerFrame ≥ 6）→ 恒 ≥ 地板 → 画。
    func testGridlineDensityFloorNeverTriggersInFrameMode() {
        // pxPerFrame ≥ 6 是帧级启用前置；细分间距 == pxPerFrame。
        XCTAssertTrue(ZoomTimelineGeometry.shouldDrawGridlines(minorSpacingPx: 6),
                      "帧级下界 6pt ≥ 地板 → 始终画")
        XCTAssertTrue(ZoomTimelineGeometry.shouldDrawGridlines(minorSpacingPx: 8.33),
                      "帧级典型 8.33pt → 画")
    }
}

/// 缩略图满铺（fill）钉测（2026-12-05 用户新裁定「缩略图要铺满整个格子」取代此前
/// letterbox 裁定）：`aspectFillRect`（filmstrip 槽位帧绘制唯一真源）等比放大恰好
/// 覆盖 target、双轴居中、溢出部分由绘制侧 clip 裁掉——绘制矩形恒含 target 且以
/// target 垂直中点为中心。
final class AspectFillCenteringTests: XCTestCase {
    /// 视频带（生产比例 h=120）：strip 坐标 [16, 100]（底 16 音频子行、顶 20 标尺）。
    private let band = CGRect(x: 0, y: 16, width: 97, height: 84)

    /// 横屏帧（16:9，帧比 > 带比，素材常态）→ 铺满带高、上下缘贴带、水平溢出裁剪：
    /// 几何上不存在「贴上缘悬空」形态（帧顶 = 带顶 = 帧底 = 带底 = 满铺）。
    func testWideImageFillsBandHeightCentered() {
        let rect = ZoomTimelineGeometry.aspectFillRect(
            imageSize: CGSize(width: 320, height: 180), in: band)
        XCTAssertEqual(rect.height, 84, "宽图铺满带高")
        XCTAssertEqual(rect.minY, 16, "下缘贴带底")
        XCTAssertEqual(rect.maxY, 100, "上缘贴带顶（无上空隙）")
        XCTAssertEqual(rect.midY, band.midY, "帧中心 = 带垂直中点")
        XCTAssertGreaterThan(rect.width, band.width, "水平溢出由 clip 裁剪")
        XCTAssertEqual(rect.midX, band.midX, "水平居中")
    }

    /// 竖拍帧（9:16，帧比 < 带比）→ 钳制铺满槽宽、垂直居中、高度超带（超出部分由
    /// 绘制侧 clip 按「带高裁剪」——现状行为保持）。
    func testTallImageCenteredWithOverflowClip() {
        let rect = ZoomTimelineGeometry.aspectFillRect(
            imageSize: CGSize(width: 180, height: 320), in: band)
        XCTAssertEqual(rect.width, 97, "钳制铺满槽宽")
        XCTAssertEqual(rect.midY, band.midY, "垂直居中（贴上缘锚定的回归在此变红）")
        XCTAssertGreaterThan(rect.height, band.height, "高度超带 → 裁剪语义")
        XCTAssertEqual(rect.midX, band.midX)
    }

    /// 退化帧（零维）不崩、仍居中（防除零挂悬）。
    func testDegenerateImageStaysCentered() {
        let rect = ZoomTimelineGeometry.aspectFillRect(
            imageSize: CGSize(width: 320, height: 0), in: band)
        XCTAssertEqual(rect.midY, band.midY, "零高退化仍垂直居中")
        let rect2 = ZoomTimelineGeometry.aspectFillRect(
            imageSize: CGSize(width: 0, height: 180), in: band)
        XCTAssertEqual(rect2.midY, band.midY, "零宽退化仍垂直居中")
    }

    /// 超高帧（高 > 宽 × 2，如竖屏长截图）填横槽 → 绘制矩形宽 = 槽宽（水平铺满
    /// 「整个格子」）、高溢出带高（源裁切）、裁切对称居中——上下左右均无留空。
    func testVeryTallImageFillsSlotWidth() {
        let rect = ZoomTimelineGeometry.aspectFillRect(
            imageSize: CGSize(width: 1080, height: 2400), in: band)
        XCTAssertEqual(rect.width, 97, "超高帧铺满槽宽（绘制矩形宽 = 目标宽）")
        XCTAssertEqual(rect.minX, band.minX, "水平左缘贴槽（零留空）")
        XCTAssertEqual(rect.maxX, band.maxX, "水平右缘贴槽（零留空）")
        XCTAssertGreaterThan(rect.height, band.height, "高溢出带高 → 源裁切语义")
        XCTAssertEqual(rect.midY, band.midY, "裁切对称（帧中心 = 带垂直中点）")
        XCTAssertGreaterThan(rect.height, band.height * 2, "2.22:1 超高比溢出量翻倍仍居中")
    }

    /// 极窄帧（宽 ≪ 高，比 9:16 更极端的 7:50）同理铺满槽宽、居中裁切——窄到极端
    /// 不改 fill 语义（scale 取 max，宽轴恒铺满）。
    func testExtremelyNarrowImageFillsSlotWidth() {
        let rect = ZoomTimelineGeometry.aspectFillRect(
            imageSize: CGSize(width: 45, height: 320), in: band)
        XCTAssertEqual(rect.width, 97, "极窄帧仍铺满槽宽")
        XCTAssertEqual(rect.minX, band.minX, "水平左缘贴槽")
        XCTAssertEqual(rect.maxX, band.maxX, "水平右缘贴槽")
        XCTAssertGreaterThan(rect.height, band.height, "高溢出裁切")
        XCTAssertEqual(rect.midY, band.midY, "垂直居中")
        XCTAssertEqual(rect.midX, band.midX, "水平居中")
    }

    /// 视频带逐片段块布局（2026-12-19 换位命中面 Task 7）：成品轴首尾相接，宽度按
    /// `displayDuration`（变速片段折算），纵向 = 视频带全高。
    func testClipBlocksLayoutAccumulatesDisplayDurations() {
        let clips = [EditClip(sourceStart: 0, sourceEnd: 1),            // 1s
                     EditClip(sourceStart: 0, sourceEnd: 2, speed: 2)]  // 1s（变速折算）
        let blocks = ZoomTimelineGeometry.clipBlocks(
            clips: clips, scale: 100, offset: 0, height: 100)
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks[0].index, 0)
        XCTAssertEqual(blocks[1].index, 1)
        let band = ZoomTimelineGeometry.videoBandRect(height: 100, width: 0)
        XCTAssertEqual(blocks[0].rect,
                       CGRect(x: 0, y: band.minY, width: 100, height: band.height))
        XCTAssertEqual(blocks[1].rect.minX, 100, accuracy: 1e-6, "首尾相接（缝隙为 0）")
        XCTAssertEqual(blocks[1].rect.width, 100, accuracy: 1e-6, "变速片段宽按 displayDuration")
        XCTAssertEqual(blocks[1].rect.height, band.height)
    }

    /// 亚像素片段不重叠（deferred 清理 #3）：宽 = displayDuration × scale **无下限**
    ///——任何下限都会让亚像素片段与相邻块重叠（原 minimumBlockWidth=2px 实锤）。
    func testClipBlocksNoOverlapForTinyClips() {
        let clips = [EditClip(sourceStart: 0, sourceEnd: 0.005),   // 0.5px @100
                     EditClip(sourceStart: 0.005, sourceEnd: 1)]   // 99.5px
        let blocks = ZoomTimelineGeometry.clipBlocks(
            clips: clips, scale: 100, offset: 0, height: 100)
        XCTAssertEqual(blocks.count, 2)
        XCTAssertLessThanOrEqual(blocks[0].rect.maxX, blocks[1].rect.minX + 1e-6,
                                 "相邻块不重叠（无宽度下限）")
        XCTAssertEqual(blocks[0].rect.width, 0.5, accuracy: 1e-6, "宽 = displayDuration × scale 原值")
    }

    /// 命中优先级（Task 7）：缩放段块 > 接缝手柄（±4pt）> 片段块 > 空白。
    func testHitPrefersSeamHandleThenClipBlock() {
        let clipBlocks = [(index: 0, rect: CGRect(x: 0, y: 10, width: 100, height: 40)),
                          (index: 1, rect: CGRect(x: 100, y: 10, width: 100, height: 40))]
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 50, y: 30), zoomBlocks: [],
                                                seams: [], height: 100,
                                                clipBlocks: clipBlocks),
                       .clipBlock(index: 0), "块中段 → 片段块")
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 98, y: 30), zoomBlocks: [],
                                                seams: [(seam: 1, position: 100)],
                                                height: 100, clipBlocks: clipBlocks),
                       .seamHandle(index: 1), "接缝 ±4pt 优先于块（x98 距缝 2pt）")
        XCTAssertEqual(ZoomTimelineGeometry.hit(at: CGPoint(x: 250, y: 30), zoomBlocks: [],
                                                seams: [], height: 100,
                                                clipBlocks: clipBlocks),
                       .background, "块区外 → 空白")
    }
}

/// letterbox（fit）语义钉测（缝保留语义——2026-12-05 用户新裁定 filmstrip 槽位帧
/// 切回 fill 满铺后，fit 已无生产调用点；纯函数钉测保留作 `AspectScaleMode` 双语义
/// 单一真源之半，便于语义回切时即有钉测护栏）：`aspectFitRect` 整帧完整放入 target
/// 双轴居中、上下留空。
final class AspectFitLetterboxTests: XCTestCase {
    /// 视频带（生产比例 h=120）：strip 坐标 [16, 100]。
    private let band = CGRect(x: 0, y: 16, width: 97, height: 84)

    /// 横屏帧（16:9）→ 按槽宽缩放、带内垂直居中、上下留空（letterbox）。
    func testFitWideImageLetterboxedCentered() {
        let rect = ZoomTimelineGeometry.aspectFitRect(
            imageSize: CGSize(width: 320, height: 180), in: band)
        XCTAssertEqual(rect.width, 97, "宽图按槽宽缩放")
        XCTAssertEqual(rect.height, 54.5625, accuracy: 0.5, "帧高 = 槽宽 ÷ 1.78（< 带高 84）")
        XCTAssertEqual(rect.midY, band.midY, "垂直居中（帧中心 = 带中心）")
        XCTAssertGreaterThan(rect.minY, band.minY, "带底留空（letterbox，非满铺贴带底）")
        XCTAssertLessThan(rect.maxY, band.maxY, "带顶留空（letterbox，非贴上缘）")
    }

    /// 竖拍帧（9:16）→ fit 自然钳到带高（不溢出）、垂直居中、水平两侧留空。
    func testFitTallImageClampedToBandHeightCentered() {
        let rect = ZoomTimelineGeometry.aspectFitRect(
            imageSize: CGSize(width: 180, height: 320), in: band)
        XCTAssertEqual(rect.height, 84, "tall 帧钳到带高（不溢出兜底）")
        XCTAssertEqual(rect.minY, band.minY, "高度贴带（钳制语义）")
        XCTAssertEqual(rect.maxY, band.maxY)
        XCTAssertEqual(rect.midY, band.midY, "垂直居中")
        XCTAssertEqual(rect.midX, band.midX, "水平居中")
        XCTAssertLessThan(rect.width, band.width, "宽 < 槽宽（两侧留空）")
    }

    /// 退化帧（零维）不崩、仍居中。
    func testFitDegenerateImageStaysCentered() {
        let rect = ZoomTimelineGeometry.aspectFitRect(
            imageSize: CGSize(width: 320, height: 0), in: band)
        XCTAssertEqual(rect.midY, band.midY, "零高退化仍垂直居中")
        let rect2 = ZoomTimelineGeometry.aspectFitRect(
            imageSize: CGSize(width: 0, height: 180), in: band)
        XCTAssertEqual(rect2.midY, band.midY, "零宽退化仍垂直居中")
    }
}
