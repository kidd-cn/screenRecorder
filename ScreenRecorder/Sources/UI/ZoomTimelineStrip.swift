import AppKit
import Combine
import SwiftUI

/// 时间线条几何（纯逻辑，无头钉测面）：时间 → 像素映射与命中测试。
/// 与旧 SwiftUI 版布局常量逐一对应：段块上下内缩 4pt（offset y:4 + height-8）、
/// 端点把手宽 8pt、段块最小可见宽 2pt。画布用 NSView 默认非翻转坐标（y 向上）；
/// 条带上下对称内缩，两套 y 向不影响命中结果。
enum ZoomTimelineGeometry {
    /// 端点把手宽度（旧 SwiftUI 拖拽把手 8pt）。
    static let handleWidth: CGFloat = 8
    /// 段块上下内缩（旧 offset y:4 + height-8）。
    static let verticalInset: CGFloat = 4
    /// 段块最小可见宽度（旧 `max(width, 2)`）。
    static let minimumBlockWidth: CGFloat = 2
    /// 播放头线宽（旧 1.5pt）。
    static let playheadWidth: CGFloat = 1.5

    /// 比例尺 = 条宽 / max(源时长, 0.001)（源时长未就绪前的退化口径，与旧版一致）。
    static func scale(width: CGFloat, sourceDuration: TimeInterval) -> CGFloat {
        width / max(sourceDuration, 0.001)
    }

    // MARK: 时间线缩放/平移（2026-11-21 剪映专业版对齐·批次 1）

    /// 有效像素率 = 条宽 ÷ 可视时长（可视时长 = 源时长 ÷ 缩放倍率）。zoom ≥ 1（1 = 全程
    /// 适配，与旧版恒等）。
    static func pxPerSec(width: CGFloat, sourceDuration: TimeInterval, zoom: Double) -> CGFloat {
        guard sourceDuration.isFinite, sourceDuration > 0 else { return width / 0.001 }
        let span = max(sourceDuration / max(zoom, 1), 0.001)
        return width / span
    }

    /// 平移钳制：左缘时间 ∈ [0, 源时长 − 可视时长]（zoom = 1 时恒 0）。
    static func clampedOffset(_ offset: TimeInterval, sourceDuration: TimeInterval, zoom: Double) -> TimeInterval {
        guard sourceDuration.isFinite, sourceDuration > 0 else { return 0 }
        let span = sourceDuration / max(zoom, 1)
        return min(max(0, offset), max(0, sourceDuration - span))
    }

    /// 时间 → 视图 x（pxPerSec 已含缩放；offset = 左缘时间）。
    static func timeToX(_ t: TimeInterval, pxPerSec: CGFloat, offset: TimeInterval) -> CGFloat {
        CGFloat(t - offset) * pxPerSec
    }

    /// 视图 x → 时间（钳制归调用方——钳制范围依赖当前 zoom）。
    static func xToTime(_ x: CGFloat, pxPerSec: CGFloat, offset: TimeInterval) -> TimeInterval {
        offset + x / max(pxPerSec, 0.001)
    }

    /// 吸附（剪映对齐）：提案时间落在任一磁点 ± 容差内 → 吸到最近磁点，否则原值。
    /// 磁点由调用方收集（0/时长/各剪除段端点/播放头；被拖段自身端点须排除）。
    static func snapped(_ proposed: TimeInterval,
                        candidates: [TimeInterval],
                        toleranceSeconds: TimeInterval) -> TimeInterval {
        guard toleranceSeconds > 0 else { return proposed }
        var best = proposed
        var bestDistance = toleranceSeconds
        for candidate in candidates {
            let distance = abs(candidate - proposed)
            if distance < bestDistance {
                best = candidate
                bestDistance = distance
            }
        }
        return best
    }

    /// 磁吸主逻辑（剪映对齐·带粘滞与穿越检测）：
    /// 1. **粘滞**——上一吸附点仍在 1.5× 容差内 → 保持吸附（磁点「咬住」手感，防抖动
    ///    交替吸脱）；
    /// 2. **邻近**——proposed 容差内有磁点 → 吸最近；
    /// 3. **穿越**——previous → proposed 光标路径跨越磁点即吸（鼠标事件合并使快速拖动
    ///    单格跳 10-20px、直接越过容差窗——只做邻近检测磁吸会「体感不存在」的根因），
    ///    取被穿越者中距 proposed 最近者；
    /// 4. 均未命中 → nil（调用方清指示线、用原值）。
    static func magnetSnap(proposed: TimeInterval,
                           previous: TimeInterval?,
                           activeSnap: TimeInterval?,
                           candidates: [TimeInterval],
                           toleranceSeconds: TimeInterval) -> (time: TimeInterval, snapped: Bool)? {
        guard toleranceSeconds > 0, !candidates.isEmpty else { return nil }
        if let active = activeSnap, abs(proposed - active) <= toleranceSeconds * 1.5 {
            return (active, true) // 粘滞
        }
        var nearest: TimeInterval?
        var nearestDistance = toleranceSeconds
        for candidate in candidates {
            let distance = abs(candidate - proposed)
            if distance < nearestDistance {
                nearest = candidate
                nearestDistance = distance
            }
        }
        if let nearest { return (nearest, true) } // 邻近
        if let previous {
            let lo = min(previous, proposed)
            let hi = max(previous, proposed)
            var crossed: TimeInterval?
            var crossedDistance = TimeInterval.greatestFiniteMagnitude
            for candidate in candidates where lo < candidate && candidate < hi {
                let distance = abs(candidate - proposed)
                if distance < crossedDistance {
                    crossed = candidate
                    crossedDistance = distance
                }
            }
            if let crossed { return (crossed, true) } // 穿越
        }
        return nil
    }

    /// 时间码（剪映同款 HH:MM:SS:FF，帧率缺省 30）：totalFrames = round(seconds × fps)
    /// ——0.999s @30 → 00:00:00:30（帧位 30 属上溢？不：30 帧 @30fps = 1.0s 边界，
    /// round 后恰进位到秒位，故 ff 恒 < fps）。fps ≤ 0 → "—"。
    static func timecode(_ seconds: TimeInterval, fps: Double = 30) -> String {
        guard seconds.isFinite, seconds >= 0, fps > 0 else { return "—" }
        let totalFrames = Int((seconds * fps).rounded())
        let framesPerSecond = Int(fps.rounded())
        let ff = totalFrames % max(framesPerSecond, 1)
        let totalSeconds = totalFrames / max(framesPerSecond, 1)
        return String(format: "%02d:%02d:%02d:%02d", totalSeconds / 3600, (totalSeconds % 3600) / 60, totalSeconds % 60, ff)
    }

    struct Block: Equatable {
        let index: Int
        let rect: CGRect
    }

    /// 命中分类（剪辑 v2 片段流）：缩放段把手/段体、接缝把手（含首尾裁切缝）、片段块
    ///（2026-12-19 换位命中面）、背景。
    enum Hit: Equatable {
        case background
        case leadingHandle(index: Int)
        case trailingHandle(index: Int)
        case segment(index: Int)
        case seamHandle(index: Int)
        case clipBlock(index: Int)
    }

    /// 段块矩形（画布坐标）：x = timeToX(start)（含平移），宽 = max((end − start) × scale,
    /// 2)，纵向 = 视频带内缩 verticalInset。**有意行为变更（C-1 Task 5 叠层车道挪移）**：
    /// 块带从画布 [verticalInset, height − verticalInset] 下移进视频带
    /// [audioLaneHeight, height − rulerHeight − 16]——叠层车道占走原带上缘 16pt，
    /// 命中区与绘制区同步下移（Review Focus 5）。
    static func blocks(ranges: [(index: Int, start: TimeInterval, end: TimeInterval)],
                       scale: CGFloat, height: CGFloat,
                       offset: TimeInterval = 0) -> [Block] {
        let band = videoBandRect(height: height, width: 0)
        let blockHeight = max(band.height - 2 * verticalInset, 1)
        return ranges.map { range in
            let x = max(timeToX(range.start, pxPerSec: scale, offset: offset), 0)
            let width = max((range.end - range.start) * scale, minimumBlockWidth)
            return Block(
                index: range.index,
                rect: CGRect(x: x, y: band.minY + verticalInset, width: width,
                             height: blockHeight))
        }
    }

    /// 命中（缩放段层 + 接缝把手）：缩放段块优先，接缝把手其次（接缝竖线 ± 把手宽
    /// 热区），背景兜底。
    /// 接缝热区半宽（4pt——比把手窄；热区过宽会在短 clip 密集时盖满整条时间线，
    /// 波纹删除武装不起来——2026-11-21 用户反馈根因）。
    static let seamHitHalfWidth: CGFloat = 4

    /// 命中（缩放段层 + 接缝把手）：缩放段块优先；接缝取**最近**一条且 ≤4pt
    ///（多接缝拥挤时先到先得会武断吞掉相邻热区）。
    /// 旧签名（接缝位置数组，下标隐含接缝号）保留给纯几何钉测；画布用带显式接缝号的
    /// 重载——合成段（定格/倒放）相邻接缝被过滤后，位置数组下标不再等于接缝号。
    static func hit(at point: CGPoint, zoomBlocks: [Block],
                    seamPositions: [CGFloat], height: CGFloat) -> Hit {
        let seams = seamPositions.enumerated().map {
            (seam: $0.offset + 1, position: $0.element)
        }
        return hit(at: point, zoomBlocks: zoomBlocks, seams: seams, height: height)
    }

    /// 命中重载：接缝带显式接缝号（Task 16——过滤掉定格/倒放相邻接缝后仍能返回
    /// 真实接缝号，避免转场菜单/移动接缝错位）。取最近一条且 ≤ `seamHitHalfWidth`。
    static func hit(at point: CGPoint, zoomBlocks: [Block],
                    seams: [(seam: Int, position: CGFloat)], height: CGFloat,
                    clipBlocks: [(index: Int, rect: CGRect)] = []) -> Hit {
        let zoomHit = hit(at: point, in: zoomBlocks)
        if zoomHit != .background { return zoomHit }
        var nearest: (position: Int, seam: Int)?
        var nearestDistance = seamHitHalfWidth
        for (j, entry) in seams.enumerated() {
            let distance = abs(point.x - entry.position)
            if distance <= nearestDistance {
                nearest = (j, entry.seam)
                nearestDistance = distance
            }
        }
        if let nearest { return .seamHandle(index: nearest.seam) }
        for block in clipBlocks.reversed() {
            if block.rect.contains(point) { return .clipBlock(index: block.index) }
        }
        _ = height
        return .background
    }

    /// 视频带逐片段块矩形（2026-12-19 换位命中面，Task 7）：成品轴 x = timeToX(输出
    /// 起点，输出起点 = 前序 `displayDuration` 累加——与 compositionPlacements 同一
    /// 铺排真源），宽 = `displayDuration × scale`（变速片段折算），纵向 = 视频带全高。
    /// 换位拖拽/块单击的命中面；缩放段块与接缝手柄命中优先于本层（hit 分类序）。
    static func clipBlocks(clips: [EditClip], scale: CGFloat,
                           offset: TimeInterval, height: CGFloat) -> [(index: Int, rect: CGRect)] {
        let band = videoBandRect(height: height, width: 0)
        var cursor: TimeInterval = 0
        return clips.enumerated().map { index, clip in
            let start = cursor
            cursor += clip.displayDuration
            let x = timeToX(start, pxPerSec: scale, offset: offset)
            // 宽 = displayDuration × scale（deferred 清理 #3：无下限——任何下限都会让
            // 亚像素片段与相邻块重叠、命中错位；最短片段 0.05s 保证非零宽）。
            let width = clip.displayDuration * scale
            return (index: index,
                    rect: CGRect(x: x, y: band.minY, width: width, height: band.height))
        }
    }

    static func hit(at point: CGPoint, in blocks: [Block]) -> Hit {
        for block in blocks.reversed() { // 后绘制者在视觉上层，优先命中
            let rect = block.rect
            guard rect.contains(point) else { continue }
            let handle = min(handleWidth, rect.width)
            if point.x <= rect.minX + handle {
                return .leadingHandle(index: block.index)
            }
            if point.x >= rect.maxX - handle {
                return .trailingHandle(index: block.index)
            }
            return .segment(index: block.index)
        }
        return .background
    }

    // MARK: 剪映专业版像素复刻（01.png）车道几何：非翻转坐标（y=0 底部）
    //   [0, 16)            音频波形子行
    //   [16, h-36)         视频缩略图带（C-1 Task 5 有意行为变更：上缘让出叠层车道 16pt）
    //   [h-36, h-20)       覆盖轨叠层车道（新）
    //   [h-20, h]          时间刻度尺 ruler
    static let audioLaneHeight: CGFloat = 16
    static let rulerHeight: CGFloat = 20

    /// 车道判定（纯函数）：音频子行 = 底部 16pt。
    static func isAudioLane(y: CGFloat, height: CGFloat) -> Bool {
        guard height > 0 else { return false }
        return y < audioLaneHeight
    }

    // MARK: 覆盖轨叠层车道（C-1 Task 5）：车道贴 ruler 下缘，视频带让出上缘 16pt。

    /// 叠层车道高（16pt，紧贴 ruler 下缘；视频带 top 相应下移）。
    static let overlayLaneHeight: CGFloat = 16

    /// 叠层车道矩形（纯函数，y 向上）：minY = height − rulerHeight − overlayLaneHeight；
    /// 可用高度不足（h < ruler + lane）时收缩，退化画布不越 ruler 上界。
    nonisolated static func overlayLaneRect(height: CGFloat, width: CGFloat) -> CGRect {
        let laneHeight = min(overlayLaneHeight, max(height - rulerHeight, 0))
        return CGRect(
            x: 0, y: max(height - rulerHeight - laneHeight, 0),
            width: width, height: laneHeight)
    }

    /// 视频带矩形（纯函数）：上缘让出叠层车道（top = lane.minY，相比旧值
    /// `height − rulerHeight` 下移 overlayLaneHeight——有意行为变更），bottom 仍
    /// audioLaneHeight。filmstrip/接缝线/轨道描边/波纹红罩等带内绘制区统一取此。
    nonisolated static func videoBandRect(height: CGFloat, width: CGFloat) -> CGRect {
        let top = overlayLaneRect(height: height, width: width).minY
        return CGRect(
            x: 0, y: audioLaneHeight, width: width,
            height: max(top - audioLaneHeight, 0))
    }

    /// 叠层车道命中（纯函数，钉测与 mouseDown 共用）：x → 时间 → 落窗元素（半开
    /// [start, end)）；重叠取**数组后者** = 车道块 z 顶（与数组序绘制一致）；无 → nil。
    /// laneRect 只做横向边界守卫——y 域判定（点击是否落在车道内）由调用方先行。
    nonisolated static func overlayHit(x: CGFloat, laneRect: CGRect,
                                       overlays: [(id: String, start: TimeInterval, end: TimeInterval)],
                                       pxPerSec: CGFloat, offset: TimeInterval) -> String? {
        guard x >= laneRect.minX, x <= laneRect.maxX else { return nil }
        let t = xToTime(x, pxPerSec: pxPerSec, offset: offset)
        var hit: String?
        for overlay in overlays where overlay.start <= t && t < overlay.end {
            hit = overlay.id // 数组后者 = z 顶
        }
        return hit
    }

    /// 刻度尺主刻度间隔（纯函数，剪映自适应）：候选档里选使像素间距 ≥ 72pt 的最小档。
    static func rulerInterval(pxPerSec: CGFloat) -> TimeInterval {
        let candidates: [TimeInterval] = [0.5, 1, 2, 3, 5, 10, 15, 30, 60, 120]
        for candidate in candidates where CGFloat(candidate) * pxPerSec >= 72 {
            return candidate
        }
        return candidates.last ?? 60
    }

    /// 刻度标签（mm:ss，剪映同款短格式）。
    static func rulerLabel(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    // MARK: 时间线格线（Task 19b：jy.png 秒级穿透轨道区 + 帧级行为级）

    /// 刻度高度（jy.png 对照微调：实测细分 ≈ 主刻度一半以上）。帧级细分 4pt 为
    /// **行为级推断**（两张参照均未放大到帧级——brief 裁定，待帧级参照图校准）。
    static let rulerMajorTickHeight: CGFloat = 14
    static let rulerMinorTickHeight: CGFloat = 7
    static let frameTickHeight: CGFloat = 4

    /// 帧级格线启用阈值：帧间距 <6pt 时逐帧线粘连成面、无信息量（行为级推断，brief 裁定）。
    static let frameGridMinPxPerFrame: CGFloat = 6

    /// 帧级格线开关（纯函数）：`pxPerFrame = pxPerSec / fps ≥ 6`；fps ≤ 0 关（退化保护）。
    static func isFrameGridActive(pxPerSec: CGFloat, fps: Double) -> Bool {
        guard fps > 0, pxPerSec.isFinite else { return false }
        return pxPerSec / CGFloat(fps) >= frameGridMinPxPerFrame
    }

    /// 标尺细分步长（纯函数）：帧级 = 逐帧（1/fps——0.2s 细分在帧级已过密无意义，brief
    /// 裁定切换）；秒级 = 剪映现状 major/5（两参照细分密度口径不一致，brief 裁定维持）。
    static func rulerMinorStep(major: TimeInterval, frameGridActive: Bool, fps: Double) -> TimeInterval {
        frameGridActive ? 1.0 / max(fps, 1) : major / 5
    }

    /// 可见刻度时间序列（纯函数，标尺刻度与轨道区格线共用同一 x 源）：起点取可见窗
    /// （含 ±40pt 出血）内第一个步进格（0 起时与旧标尺循环同口径），上界 =
    /// `offset + visibleSpan + major`——旧循环上界漏乘 offset，平移后右侧大半 ruler/轨道区
    /// 无刻度（zoom > 1 平移即现；本函数修正供绘制侧共用，offset = 0 时序列与旧循环逐条相同）。
    static func tickTimes(offset: TimeInterval, visibleSpan: TimeInterval,
                          step: TimeInterval, major: TimeInterval,
                          pxPerSec: CGFloat) -> [TimeInterval] {
        guard step > 0, step.isFinite, pxPerSec.isFinite, pxPerSec > 0 else { return [] }
        let bleed = 40 / pxPerSec // 与绘制侧 x 出血窗（±40pt）同口径
        let first = max(0, ((offset - bleed) / step).rounded(.down) * step)
        let last = offset + visibleSpan + major
        var times: [TimeInterval] = []
        var tick = first
        while tick <= last {
            times.append(tick)
            tick += step
        }
        return times
    }

    /// 轨道区格线矩形（纯函数，钉测与绘制共用）：每条 ruler 底 → 视图底（非翻转坐标
    /// [0, rulerTop]）、1px 宽（x − 0.5 落像素缝，与细分刻度同位）。
    static func gridlineRects(tickXs: [CGFloat], rulerTop: CGFloat) -> [CGRect] {
        tickXs.map { CGRect(x: $0 - 0.5, y: 0, width: 1, height: max(rulerTop, 0)) }
    }

    /// 轨道格线密度地板（Minor 1，超长素材全览防灰洗；控制者裁定 6pt——用户实际参照
    /// 场景 70 分钟素材在 4pt 地板下 ≈5.71pt 仍会画 ≈175 条全高线，灰洗未消除）：
    /// rulerInterval 回退 120s 档时 minor = 24s 的像素间距无下界——3 小时全览 ≈2.2pt
    /// （≈450 条）、70 分钟 ≈5.7pt（≈175 条）在整条轨道带叠成近似实底的灰洗。
    /// 细分间距 < 6pt → 跳过**穿透轨道区**的格线；标尺本身的短刻度（7pt 高）保留
    /// 不变（仅占标尺带、呈梳齿而非满带灰洗）。帧级 pxPerFrame ≥ 6 恒不受影响。
    static let gridlineMinSpacingPx: CGFloat = 6

    /// 是否绘制轨道区格线（纯函数）：细分像素间距 ≥ 地板才画。
    static func shouldDrawGridlines(minorSpacingPx: CGFloat) -> Bool {
        minorSpacingPx.isFinite && minorSpacingPx >= gridlineMinSpacingPx
    }

    // MARK: 缩略图垂直居中（用户反馈修正：filmstrip 帧在视频带内垂直居中，不贴上缘）

    /// 等比缩放模式（缩略图帧两种视觉语义；filmstrip 槽位帧现行裁定 = fill 满铺——
    /// 2026-12-05 用户新裁定「缩略图要铺满整个格子」推翻此前 letterbox 裁定，fit
    /// 保留为缝的 letterbox 语义参考，现无生产调用点）。
    enum AspectScaleMode {
        /// 满铺裁切：等比放大铺满 target，超出部分由调用方 clip 裁剪（filmstrip 槽位帧
        /// 与定格块叠帧共用——「铺满整个格子」；双轴居中）。
        case fill
        /// letterbox：整帧等比缩放**完整放入** target 并双轴居中，上下留空（缝保留的
        /// letterbox 语义；tall 帧由 fit 自然钳到带高，不溢出兜底）。
        case fit
    }

    /// 等比缩放绘制矩形（纯函数，钉测与绘制共用；`AspectScaleMode` 双语义单一真源）。
    static func aspectScaledRect(imageSize: CGSize, in target: CGRect,
                                 mode: AspectScaleMode) -> CGRect {
        let imageAspect = imageSize.width / max(imageSize.height, 1)
        let targetAspect = target.width / max(target.height, 1)
        switch mode {
        case .fill:
            if imageAspect > targetAspect {
                let width = target.height * imageAspect
                return CGRect(x: target.midX - width / 2, y: target.minY,
                              width: width, height: target.height)
            }
            let height = target.width / max(imageAspect, 0.0001)
            return CGRect(x: target.minX, y: target.midY - height / 2,
                          width: target.width, height: height)
        case .fit:
            let scale = min(
                target.width / max(imageSize.width, 0.0001),
                target.height / max(imageSize.height, 0.0001))
            let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
            return CGRect(x: target.midX - size.width / 2, y: target.midY - size.height / 2,
                          width: size.width, height: size.height)
        }
    }

    /// 满铺（fill）语义便捷入口——filmstrip 槽位帧与定格块叠帧共用。
    static func aspectFillRect(imageSize: CGSize, in target: CGRect) -> CGRect {
        aspectScaledRect(imageSize: imageSize, in: target, mode: .fill)
    }

    /// letterbox（fit）语义便捷入口——缝保留的 letterbox 语义（filmstrip 槽位帧已按
    /// 2026-12-05 用户裁定切回 fill；现仅钉测消费）。
    static func aspectFitRect(imageSize: CGSize, in target: CGRect) -> CGRect {
        aspectScaledRect(imageSize: imageSize, in: target, mode: .fit)
    }

    /// 波形桶区间（纯函数，含越界钳制）：源时间区间 → bucket 下标闭区间；两端钳进
    /// [0, count-1]（音轨可短于视频——钳一端后交换会越界，2026-11-21 draw 崩溃根因）。
    /// count ≤ 0 → nil。
    static func clampedBucketRange(sourceStart: TimeInterval, sourceEnd: TimeInterval,
                                   bucketSeconds: TimeInterval, count: Int) -> ClosedRange<Int>? {
        guard count > 0, bucketSeconds > 0 else { return nil }
        var lower = Int(sourceStart / bucketSeconds)
        var upper = Int(sourceEnd / bucketSeconds)
        if upper < lower { swap(&lower, &upper) }
        lower = min(max(lower, 0), count - 1)
        upper = min(max(upper, 0), count - 1)
        return lower...upper
    }

    /// 播放头横坐标（含平移；钳在 [−playheadWidth, width − playheadWidth]——zoom 后
    /// 播放头可在视图左缘之外）。
    static func playheadX(playhead: TimeInterval, scale: CGFloat, width: CGFloat,
                          offset: TimeInterval = 0) -> CGFloat {
        min(max(timeToX(playhead, pxPerSec: scale, offset: offset), -playheadWidth),
            max(width - playheadWidth, 0))
    }
}

/// 时间线条（AppKit 原生绘制与事件）：点击背景跳播、点段选中、右键删段、拖端点把手
/// 调入出点。替代旧 SwiftUI `DragGesture`/`onTapGesture`/`contextMenu`——该窗口族
/// （手建 `NSWindow + NSHostingView`）内 SwiftUI 手势/菜单层整层不响应（macOS 26
/// 实测，见 RecordingListView 头注；列表窗同轮修复已证 AppKit 通道可用）。
struct ZoomTimelineStrip: NSViewRepresentable {
    let model: ZoomEditorModel

    func makeNSView(context: Context) -> ZoomTimelineCanvas {
        let canvas = ZoomTimelineCanvas()
        canvas.model = model
        // 圆角由画布自身 layer 裁切（圆角贴合卡面；SwiftUI .clipShape 不用——见类内
        // 订阅注释：本窗口族 SwiftUI 桥半残，能少依赖就少依赖）。
        canvas.wantsLayer = true
        canvas.layer?.cornerRadius = 8
        canvas.layer?.masksToBounds = true
        return canvas
    }

    func updateNSView(_ canvas: ZoomTimelineCanvas, context: Context) {
        canvas.model = model // didSet 重挂订阅；本通道在本窗口族只走一次（探针实证）
        canvas.needsDisplay = true
        canvas.displayIfNeeded()
    }
}

@MainActor
final class ZoomTimelineCanvas: NSView {
    weak var model: ZoomEditorModel? {
        didSet { observeModel() }
    }

    /// 模型变化 → 重绘订阅（2026-11-21「红块不可见」根因修复）：本窗口族（手建
    /// `NSWindow + NSHostingView`）的 SwiftUI→NSViewRepresentable 更新通道实测**只走
    /// 一次**（探针实证：updateNSView 恰一次且 pre-layout，后续模型变化不再抵达——
    /// 同窗口族手势/菜单层死文档化的病理族）。画布自持 objectWillChange 订阅驱动重绘
    ///（FloatingControlBarPanel `$state` 订阅同款纪律），绕过宿主桥。
    private var changeObservation: AnyCancellable?

    // MARK: 媒体池拖放（2026-12-20 Task 3）：卡片 onDrag（NSItemProvider 字符串 = 来源
    // id）→ 画布 .string 拖放目的地；拖动中显示插入指示线（青色全高），松手按落点插入
    //（insertSourceAtOutputTime：缝插/段内分割插/末尾追加，剪映同款）。
    private var dropInsertionTime: TimeInterval?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            registerForDraggedTypes([.string])
        }
    }

    private func dropOutputTime(at point: CGPoint) -> TimeInterval? {
        guard let model else { return nil }
        let scale = pxPerSec(model: model)
        let offset = model.timelineOffset
        let raw = ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: offset)
        return min(max(raw, 0), model.outputDuration)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard model != nil,
              sender.draggingPasteboard.canReadObject(forClasses: [NSString.self]) else { return [] }
        dropInsertionTime = dropOutputTime(at: convert(sender.draggingLocation, from: nil))
        needsDisplay = true
        return .move
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropInsertionTime = dropOutputTime(at: convert(sender.draggingLocation, from: nil))
        needsDisplay = true
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropInsertionTime = nil
        needsDisplay = true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer {
            dropInsertionTime = nil
            needsDisplay = true
        }
        guard let model else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        guard let time = dropOutputTime(at: point),
              let sourceID = sender.draggingPasteboard.string(forType: .string) else { return false }
        model.insertSourceAtOutputTime(id: sourceID, outputTime: time)
        return true
    }

    private func observeModel() {
        changeObservation?.cancel()
        guard let model else { return }
        changeObservation = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { // objectWillChange 先于变更落地——hop 一拍再重绘
                guard let self else { return }
                self.needsDisplay = true
                self.displayIfNeeded()
            }
        }
    }

    /// 拖拽会话（mouseDown 建立、mouseDragged 出预览、mouseUp 经统一闸提交）：
    /// 缩放段端点（既有）/ 剪除段端点（剪辑 v1）/ 空白处新建剪除段拖选（剪辑 v1）。
    private struct DragSession {
        enum Kind {
            case zoomHandle(index: Int, isLeading: Bool, originalStart: TimeInterval, originalEnd: TimeInterval)
            /// 接缝拖动（seamIndex ∈ 0...clips.count；baseSourceTime = 接缝当前源时间）。
            case seamHandle(seamIndex: Int, baseSourceTime: TimeInterval)
            /// 空白处波纹删除拖选（锚 = 成品时间）。
            case rippleDelete(anchor: TimeInterval)
            /// 音量关键帧拖动（originalTime = 拖动起始的关键帧时间——validate 重排后
            /// 下标漂移，按时间寻址）。
            case keyframeHandle(originalTime: TimeInterval)
            /// 叠层整块拖动（C-1 Task 5）：grabOffset = 按下处相对元素起点的偏移；
            /// 拖拽中画预览位，松手经 `setOverlayTimeRange` 统一闸提交（validate + 钳制）。
            case overlayMove(id: String, grabOffset: TimeInterval,
                             originalStart: TimeInterval, originalEnd: TimeInterval)
            /// 片段块换位（2026-12-19 平权 Part 2 Task 8；光标锚定 2026-12-20）：
            /// fromIndex = 按下片段；targetIndex = 移除后坐标系的目标下标——**光标落在
            /// 短化序列哪个片段之内/之前，就插到它前面**（光标越过缝 = 插入位越过缝）。
            case reorder(fromIndex: Int, targetIndex: Int)
        }
        var kind: Kind
        let startX: CGFloat
        /// 上一事件的光标/被拖端点时间（磁吸穿越检测基准；逐 mouseDragged 更新）。
        var lastSnappedTime: TimeInterval
    }

    private var dragSession: DragSession?
    /// 换位拖拽预览（源块半透明跟手 + 目标接缝高亮线；Task 8 / 2026-12-20 跟手修正）。
    private var reorderDragPreview: (fromIndex: Int, targetIndex: Int, dragDX: CGFloat)?
    /// 片段块按下待定态（2026-12-19 换位 Task 7）：未拖 ≥6px 前是单击候选（选中 +
    /// 播放头落点）；拖越阈值 → Task 8 升格为换位会话。nil = 无待定。
    private var pendingClipPress: (index: Int, startX: CGFloat, time: TimeInterval)?
    /// 当前激活的磁吸点（拖拽中画黄色指示线；松手/脱吸清除）。
    private var activeSnapIndicator: TimeInterval?
    /// 叠层拖拽预览（C-1 Task 5：未提交位移画在拖拽位；mouseUp 经模型闸提交后清除）。
    private var overlayDragPreview: (id: String, start: TimeInterval, end: TimeInterval)?

    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: 滚轮/捏合（剪映对齐·时间线缩放平移）：⌘+滚轮 或 捏合 = 光标处缩放；
    // 普通滚轮（横向或纵向）= 平移。

    override func scrollWheel(with event: NSEvent) {
        guard let model, model.timelineDuration > 0, bounds.width > 0 else {
            return super.scrollWheel(with: event)
        }
        let scale = pxPerSec(model: model)
        let point = convert(event.locationInWindow, from: nil)
        let cursorTime = ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: model.timelineOffset)
        if event.modifierFlags.contains(.command) {
            // 缩放（光标锚定：缩放前后光标下时间不变）：自然方向 = 向上滚放大。
            let factor = exp(-Double(event.scrollingDeltaY) * 0.01)
            model.timelineZoom = min(max(model.timelineZoom * factor, 1), 200)
            let newScale = pxPerSec(model: model)
            model.timelineOffset = ZoomTimelineGeometry.clampedOffset(
                cursorTime - point.x / max(newScale, 0.001),
                sourceDuration: model.timelineDuration, zoom: model.timelineZoom)
        } else {
            // 平移：横向分量优先（触控板横扫），否则纵向分量（鼠标滚轮）。
            let delta = event.scrollingDeltaX != 0 ? event.scrollingDeltaX : event.scrollingDeltaY
            guard delta != 0 else { return }
            model.timelineOffset = ZoomTimelineGeometry.clampedOffset(
                model.timelineOffset + TimeInterval(delta / max(scale, 0.001)),
                sourceDuration: model.timelineDuration, zoom: model.timelineZoom)
        }
    }

    /// 触控板捏合缩放（光标锚定）。
    override func magnify(with event: NSEvent) {
        guard let model, model.timelineDuration > 0, bounds.width > 0 else { return }
        let scale = pxPerSec(model: model)
        let point = convert(event.locationInWindow, from: nil)
        let cursorTime = ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: model.timelineOffset)
        let factor = 1 + Double(event.magnification)
        model.timelineZoom = min(max(model.timelineZoom * factor, 1), 200)
        let newScale = pxPerSec(model: model)
        model.timelineOffset = ZoomTimelineGeometry.clampedOffset(
            cursorTime - point.x / max(newScale, 0.001),
            sourceDuration: model.timelineDuration, zoom: model.timelineZoom)
    }

    /// 尺寸变化即重绘（比例尺依赖条宽；macOS NSView 无 needsDisplayOnBoundsChange）。
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    // MARK: 布局

    /// 有效像素率与平移（模型持有缩放态；画布经订阅重绘）。
    private func pxPerSec(model: ZoomEditorModel) -> CGFloat {
        // 比例尺按**成品轴**时长（剪掉素材后时间线 = 成片时长——误用源时长会留白/越界）
        ZoomTimelineGeometry.pxPerSec(
            width: bounds.width, sourceDuration: model.timelineDuration, zoom: model.timelineZoom)
    }

    /// 缩放段块铺排（纯函数，钉测用——快赢批 Q4）：每段的显示源区间（拖拽预览优先）
    /// 经 `EditDocument.mappedOutputRanges(start:end:)` 铺到**成品轴**（倒放镜像/跨剪切
    /// 拆分）；一个源段可产出多块，块**下标保留源段下标**——命中/选中/右键删除/拖拽
    /// 仍按段下标寻址（拖拽端点的既有源坐标提交路径不变，见 currentRanges 残余注记）。
    /// 定格窗（快赢批 Task 3）：冻结帧 s 落在 zoom 段内时映射认领定格输出窗——
    /// 块与画面实际缩放形态一致（映射侧见 `EditDocument.mappedOutputRanges`）。
    nonisolated static func zoomBlockRanges(
        displayed: [(index: Int, start: TimeInterval, end: TimeInterval)],
        document: EditDocument
    ) -> [(index: Int, start: TimeInterval, end: TimeInterval)] {
        var ranges: [(index: Int, start: TimeInterval, end: TimeInterval)] = []
        for entry in displayed {
            for piece in document.mappedOutputRanges(start: entry.start, end: entry.end) {
                ranges.append((index: entry.index, start: piece.start, end: piece.end))
            }
        }
        return ranges
    }

    /// 缩放块取数（快赢批 Q4）：显示区间（源坐标，含拖拽预览）→ `zoomBlockRanges`
    /// 映射到成品轴。时间线比例尺/刻度/接缝/缩略图本就是成品轴——此前块直接画源坐标，
    /// 有剪切点/倒放时错位。**残余**（最小实现，brief 允许）：拖拽端点的采集（
    /// `beginZoomDrag`）与提交（`commitDrag`）仍走源坐标、拖拽位移按输出轴像素差 1:1
    /// 叠加到源坐标——速度 ≠ 1 的片段内块跟手速度 = 光标 ÷ speed；跨剪切拖拽时各块
    /// 按所在 clip 速度折算，松手提交的是源坐标提案（钳制语义不变）。磁吸候选也仍是
    /// 源坐标（既有行为）。定格窗内块由映射认领输出窗（Task 3，见 zoomBlockRanges 注）。
    private func currentRanges() -> [(index: Int, start: TimeInterval, end: TimeInterval)] {
        guard let model else { return [] }
        let displayed = model.segments.indices.map { index -> (index: Int, start: TimeInterval, end: TimeInterval) in
            let range = model.displayedRange(at: index)
            return (index, range.start, range.end)
        }
        return Self.zoomBlockRanges(displayed: displayed, document: model.clipsDocument)
    }

    private func currentBlocks(scale: CGFloat) -> [ZoomTimelineGeometry.Block] {
        ZoomTimelineGeometry.blocks(
            ranges: currentRanges(), scale: scale, height: bounds.height,
            offset: model?.timelineOffset ?? 0)
    }

    // MARK: 绘制（旧版视觉逐项对齐：背景 .quaternary 近似 / 段块选中 0.55、未选 0.3 /
    // 缓入出白端帽 0.35 / 端点把手白 0.75 / 播放头 accent 1.5pt；剪辑 v1 追加：剪除段
    // 红块全高 0.35 + 白把手，先画（下层），缩放段块后画（上层）盖过重叠区）

    override func draw(_ dirtyRect: NSRect) {
        guard let model else { return }
        let scale = pxPerSec(model: model)
        let offset = model.timelineOffset

        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(rect: bounds).fill()

        let rulerTop = bounds.height - ZoomTimelineGeometry.rulerHeight // ruler 底缘（y 向上）
        let laneCenter = ZoomTimelineGeometry.audioLaneHeight / 2
        // 视频带（C-1 Task 5：上缘让出叠层车道 16pt——带内绘制区统一取此矩形）
        let band = ZoomTimelineGeometry.videoBandRect(height: bounds.height, width: bounds.width)

        // ── 时间刻度尺 + 轨道区格线（剪映 jy.png 像素复刻·Task 19b）──
        let pxPerSecRuler = scale
        let major = ZoomTimelineGeometry.rulerInterval(pxPerSec: pxPerSecRuler)
        // 帧级（pxPerFrame ≥ 6）：细分切逐帧刻度 + 帧格线（行为级，待帧级参照图校准）；
        // 秒级细分维持 major/5（两参照细分密度口径不一致，brief 裁定）。
        let frameGrid = ZoomTimelineGeometry.isFrameGridActive(
            pxPerSec: pxPerSecRuler, fps: model.effectiveFPS)
        let minor = ZoomTimelineGeometry.rulerMinorStep(
            major: major, frameGridActive: frameGrid, fps: model.effectiveFPS)
        let visibleSpan = Double(bounds.width) / max(pxPerSecRuler, 0.001)
        let ticks = ZoomTimelineGeometry.tickTimes(
            offset: offset, visibleSpan: visibleSpan, step: minor, major: major,
            pxPerSec: pxPerSecRuler)
            .map { (time: $0, x: ZoomTimelineGeometry.timeToX($0, pxPerSec: pxPerSecRuler, offset: offset)) }
            .filter { $0.x >= -40 && $0.x <= bounds.width + 40 }

        // 轨道区格线（jy.png 秒级穿透）：每个细分刻度位置一条，ruler 底 → 视图底、
        // 1px，画在**最底层**（背景后、红块/缩略图/波形/块之前）——被片段内容覆盖，
        // 只在空白轨道区可见。帧级 alpha 0.06 比秒级 0.10 更淡。
        // 密度地板（Minor 1）：细分像素间距 < 4pt 时跳过格线（超长素材全览 ≈2.2pt，
        // 450 条全高线叠成灰洗）；标尺短刻度保留不变（仅占 7pt 带、呈梳齿）。
        let minorSpacingPx = CGFloat(minor) * pxPerSecRuler
        if ZoomTimelineGeometry.shouldDrawGridlines(minorSpacingPx: minorSpacingPx) {
            NSColor.secondaryLabelColor.withAlphaComponent(frameGrid ? 0.06 : 0.10).setFill()
            for rect in ZoomTimelineGeometry.gridlineRects(
                tickXs: ticks.map(\.x), rulerTop: rulerTop) {
                NSBezierPath(rect: rect).fill()
            }
        }

        // 标尺刻度与标签（主刻度 14pt / 细分 7pt——jy.png 实测细分 ≈ 主刻度一半以上；
        // 帧级细分 = 逐帧 1px × 4pt；主刻度与标签逻辑不变）
        let rulerFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        for tick in ticks {
            let isMajor = abs(tick.time.truncatingRemainder(dividingBy: major)) < 1e-6
                || abs(tick.time.truncatingRemainder(dividingBy: major) - major) < 1e-6
            NSColor.secondaryLabelColor.withAlphaComponent(isMajor ? 0.8 : 0.35).setFill()
            NSBezierPath(rect: CGRect(
                x: tick.x - 0.5, y: rulerTop,
                width: 1,
                height: isMajor ? ZoomTimelineGeometry.rulerMajorTickHeight
                    : frameGrid ? ZoomTimelineGeometry.frameTickHeight
                    : ZoomTimelineGeometry.rulerMinorTickHeight)).fill()
            if isMajor {
                let label = ZoomTimelineGeometry.rulerLabel(tick.time) as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: rulerFont, .foregroundColor: NSColor.secondaryLabelColor]
                let size = label.size(withAttributes: attributes)
                label.draw(at: CGPoint(x: tick.x + 4, y: rulerTop + 4), withAttributes: attributes)
                _ = size
            }
        }

        // 轨道缩略图 filmstrip（剪映对齐·批次 3+4a；多源版 2026-12-19）：**逐片段**用
        // 其来源的帧网格——槽位取该来源网格上 [sourceStart, sourceEnd) 的格子，落位经
        // `mappedOutputRanges`（复用 Q4 钉测面：倒放镜像 / 剪除无映射自然跳过）。此前
        // 全局主源槽位扫描 + `outputTime(forSourceTime:)` 首匹配在池源片段上失配——池
        // 片段源区间与主源重叠时槽位全被主源认领，池片段缩略图空白（真机实锤）。
        // 未就绪/无视频轨来源 → 空过。定格段（源区间退化）无槽位，由下方叠帧覆盖。
        if scale > 0 {
            let viewLeft = offset
            let viewRight = offset + Double(bounds.width) / max(scale, 0.001)
            for clip in model.clipsDocument.clips {
                guard let strip = model.filmstrips[clip.sourceID] else { continue }
                let interval = strip.interval
                let firstSlot = max(Int(ceil(clip.sourceStart / interval - 1e-9)), 0)
                var slot = firstSlot
                while true {
                    let sourceTime = TimeInterval(slot) * interval
                    slot += 1
                    guard sourceTime < clip.sourceEnd - 1e-9 else { break }
                    guard let image = strip.images[sourceTime] else { continue }
                    // 槽位源区间 → 成品铺排（倒放段镜像；被删源区间无映射 → 空区间跳过）
                    let slotTail = min(sourceTime + interval, clip.sourceEnd)
                    for range in model.clipsDocument.mappedOutputRanges(
                        start: sourceTime, end: slotTail) {
                        if range.end < viewLeft - interval || range.start > viewRight + interval {
                            continue // 可视外
                        }
                        let x = ZoomTimelineGeometry.timeToX(
                            range.start, pxPerSec: scale, offset: offset)
                        let slotWidth = max(CGFloat(range.end - range.start) * scale, 2)
                        // 帧绘制 = **aspect-fill 满铺**（2026-12-05 用户新裁定「缩略图铺满
                        // 整个格子」）：等比放大恰好覆盖槽位矩形、双轴居中，溢出由绘制
                        // 薄壳 clip 裁掉。
                        drawAspectFill(image, in: CGRect(
                            x: x, y: band.minY, width: slotWidth, height: band.height))
                    }
                }
            }
        }

        // 定格/倒放段叠加（Task 16）：定格 = 冻结帧缩略 + 右端时长角标；倒放的帧序由
        // 上方 filmstrip 的「槽位源时间 → 成品时间」映射天然镜像（块左缘 = 源区间尾部），
        // 无需另建序列。两者都叠「定格」/「倒放」caption；窄块按块矩形裁切，不溢出。
        drawSynthesizedClipOverlays(model: model, scale: scale, offset: offset)

        // 池来源片段名称条（Phase B-2 时间线来源区分）：主源片段不另标（片头标签已示
        // 主源文件名），非 nil `sourceID` 的片段在块内左上叠「来源文件名 + 时长」，
        // 窄块放不下则省略（裁进块矩形，不溢出）。
        drawPoolSourceClipLabels(model: model, scale: scale, offset: offset)

        // 换位拖拽预览（Task 8）：源块半透明 + 目标接缝高亮线（3pt 蓝条）。
        if let session = dragSession, case .reorder(let fromIndex, let targetIndex) = session.kind,
           scale > 0, let preview = reorderDragPreview {
            let blocks = ZoomTimelineGeometry.clipBlocks(
                clips: model.clips, scale: scale, offset: offset, height: bounds.height)
            let band = ZoomTimelineGeometry.videoBandRect(height: bounds.height, width: bounds.width)
            if let source = blocks.first(where: { $0.index == fromIndex }) {
                // 幽灵块跟手：源块矩形按指针位移刚性平移。
                NSColor.white.withAlphaComponent(0.4).setFill()
                NSBezierPath(rect: source.rect.offsetBy(
                    dx: preview.dragDX, dy: 0)).fill()
            }
            let boundaries = model.clipsDocument.seamBoundaries(of: model.clips)
            // 预览线 = 目标下标的插入缝（当前布局）：t ≥ f ⇔ 缝 t+1，否则缝 t。
            let seamS = targetIndex >= fromIndex ? targetIndex + 1 : targetIndex
            let seamTime = seamS == 0 ? 0 : boundaries[seamS - 1]
            let seamX = ZoomTimelineGeometry.timeToX(seamTime, pxPerSec: scale, offset: offset)
            NSColor.systemBlue.withAlphaComponent(0.9).setFill()
            NSBezierPath(rect: CGRect(x: seamX - 1.5, y: band.minY, width: 3,
                                      height: band.height)).fill()
        }

        // 媒体池拖放插入指示线（Task 3）：青色全高，区别于换位的蓝色带内线。
        if let dropTime = dropInsertionTime, scale > 0 {
            let x = ZoomTimelineGeometry.timeToX(dropTime, pxPerSec: scale, offset: offset)
            NSColor.systemTeal.withAlphaComponent(0.9).setFill()
            NSBezierPath(rect: CGRect(x: x - 1.5, y: 0, width: 3, height: bounds.height)).fill()
        }

        // 片段流：接缝竖线（白 1pt）+ 选中 clip 高亮（蓝 1pt 描边）；缩略图/波形经
        // 成品→源映射逐列查采样。接缝位置数组供命中热区。
        var seamPositions: [CGFloat] = []
        if !model.clips.isEmpty {
            var cursor: TimeInterval = 0
            NSColor.white.withAlphaComponent(0.6).setFill()
            for clip in model.clips {
                cursor += clip.displayDuration
                let x = ZoomTimelineGeometry.timeToX(cursor, pxPerSec: scale, offset: offset)
                seamPositions.append(x)
                NSBezierPath(rect: CGRect(
                    x: x - 0.5, y: band.minY,
                    width: 1, height: band.height)).fill()
            }
            // 转场标记（批次 4c-2）：橙色菱形挂在带转场的接缝上（视频带上缘）。
            for (seam, _) in model.transitions {
                guard seam >= 1, seam - 1 < seamPositions.count else { continue }
                let x = seamPositions[seam - 1]
                let center = CGPoint(x: x, y: band.maxY - 7)
                let size: CGFloat = 7
                let diamond = NSBezierPath()
                diamond.move(to: CGPoint(x: center.x, y: center.y + size / 2))
                diamond.line(to: CGPoint(x: center.x + size / 2, y: center.y))
                diamond.line(to: CGPoint(x: center.x, y: center.y - size / 2))
                diamond.line(to: CGPoint(x: center.x - size / 2, y: center.y))
                diamond.close()
                NSColor.systemOrange.setFill()
                diamond.fill()
            }

            // 音频子行上缘细线（波形/缩略图分界）
            NSColor.separatorColor.withAlphaComponent(0.6).setFill()
            NSBezierPath(rect: CGRect(
                x: 0, y: ZoomTimelineGeometry.audioLaneHeight,
                width: bounds.width, height: 1)).fill()
            if let selected = model.selectedClipIndex, model.clips.indices.contains(selected) {
                var startCursor: TimeInterval = 0
                for (index, clip) in model.clips.enumerated() {
                    let clipStart = startCursor
                    let clipEnd = startCursor + clip.displayDuration
                    startCursor = clipEnd
                    guard index == selected else { continue }
                    let x0 = ZoomTimelineGeometry.timeToX(clipStart, pxPerSec: scale, offset: offset)
                    let x1 = ZoomTimelineGeometry.timeToX(clipEnd, pxPerSec: scale, offset: offset)
                    NSColor.systemBlue.withAlphaComponent(0.9).setStroke()
                    NSBezierPath(rect: CGRect(x: x0 + 0.5, y: 0.5, width: max(x1 - x0 - 1, 1), height: bounds.height - 1)).stroke()
                }
            }
        }

        // 音频波形带（剪映对齐·批次 2）：可见范围逐像素列聚合桶 min/max，中线对称
        // 画在 [0.25h, 0.75h] 带（蓝色半透明；在红块之下——剪除区音频被红罩压暗可见）。
        // 波形数据未就绪/无音轨 → 空过（条带保持背景）。
        // 定格段音频静音（Task 16；倒放段 E 批 Task 6 起反转出声、按镜像源时间正常映射波形桶）。
        let mutedWindows = model.clipsDocument.mutedOutputWindows()
        let waveforms = model.waveforms
        if !waveforms.isEmpty, scale > 0 {
            let bucketSeconds = 0.02
            let laneCenter = ZoomTimelineGeometry.audioLaneHeight / 2
            let laneHalf = ZoomTimelineGeometry.audioLaneHeight / 2 - 2
            NSColor.systemTeal.withAlphaComponent(0.55).setFill()
            let placements = EditDocument.compositionPlacements(model.clipsDocument)
            let columns = Int(bounds.width)
            for column in 0..<max(columns, 0) {
                // 成品时间 → 源时间（波纹删除后列与源桶的对应经映射；裁掉列跳过）
                let outputT0 = offset + Double(column) / scale
                let outputT1 = outputT0 + 1 / scale
                if mutedWindows.contains(where: { outputT0 >= $0.start && outputT0 < $0.end }) {
                    continue // 定格段不画波形桶（音频静音）
                }
                // 成品列 → 所属片段 → 该片段**来源**的波形桶（相对源起索引）。此前全局
                // 主源桶数组直查：池片段列画的是主源文件同区间振幅（错数据，2026-12-19）。
                guard let placement = placements.first(where: {
                        outputT0 >= $0.outputStart
                            && outputT0 < $0.outputStart + $0.outputDuration }),
                      let buckets = waveforms[placement.sourceID], !buckets.isEmpty else { continue }
                // 源时间 = 输出起点偏移 × 速度；倒放段镜像（与 sourceTime(forOutputTime:)
                // 同公式）。区间按片段源起点归零后交给桶索引（各来源桶自 0 起铺）。
                let in0 = (outputT0 - placement.outputStart) * placement.speed
                let in1 = (min(outputT1, placement.outputStart + placement.outputDuration)
                           - placement.outputStart) * placement.speed
                let sourceT0 = placement.isReversed
                    ? placement.sourceEnd - in0 : placement.sourceStart + in0
                let sourceT1 = placement.isReversed
                    ? placement.sourceEnd - in1 : placement.sourceStart + in1
                guard let bucketRange = ZoomTimelineGeometry.clampedBucketRange(
                    sourceStart: sourceT0 - placement.sourceStart,
                    sourceEnd: sourceT1 - placement.sourceStart,
                    bucketSeconds: bucketSeconds, count: buckets.count) else { continue }
                var minimum = Float(1)
                var maximum = Float(-1)
                for index in bucketRange {
                    minimum = min(minimum, buckets[index].minimum)
                    maximum = max(maximum, buckets[index].maximum)
                }
                guard maximum > minimum else { continue }
                let x = CGFloat(column)
                let top = laneCenter + CGFloat(maximum) * laneHalf
                let bottom = laneCenter + CGFloat(minimum) * laneHalf
                NSBezierPath(rect: CGRect(x: x, y: bottom, width: 1, height: max(top - bottom, 1))).fill()
            }
        }
        if scale > 0 {
            // 静音段波形子行置灰：平直线（不假装有波形）。
            NSColor.secondaryLabelColor.withAlphaComponent(0.3).setFill()
            for window in mutedWindows {
                let x0 = ZoomTimelineGeometry.timeToX(window.start, pxPerSec: scale, offset: offset)
                let x1 = ZoomTimelineGeometry.timeToX(window.end, pxPerSec: scale, offset: offset)
                NSBezierPath(rect: CGRect(
                    x: x0, y: laneCenter - 0.5,
                    width: max(x1 - x0, 1), height: 1)).fill()
            }
        }

        // 剪除段块（下层、全高、红）：把手视觉与缩放段同款白 0.75。
        let ranges = currentRanges()
        let blocks = ZoomTimelineGeometry.blocks(ranges: ranges, scale: scale, height: bounds.height)
        for (position, block) in blocks.enumerated() {
            let range = ranges[position]
            let selected = block.index == model.selectedIndex
            NSColor.systemGreen
                .withAlphaComponent(selected ? 0.55 : 0.3)
                .setFill()
            NSBezierPath(roundedRect: block.rect, xRadius: 3, yRadius: 3).fill()

            // 缓入/缓出窗口端帽：仅长段绘制（与 `zoomProgress` 收敛语义一致的视觉近似，
            // 旧版同款条件与宽度上限 24pt）。
            if range.end - range.start
                > OfflineZoomRenderer.easingInWindow + OfflineZoomRenderer.easingOutWindow
            {
                NSColor.white.withAlphaComponent(0.35).setFill()
                let inWidth = min(OfflineZoomRenderer.easingInWindow * scale, 24)
                let outWidth = min(OfflineZoomRenderer.easingOutWindow * scale, 24)
                NSBezierPath(rect: CGRect(
                    x: block.rect.minX, y: block.rect.minY,
                    width: inWidth, height: block.rect.height)).fill()
                NSBezierPath(rect: CGRect(
                    x: block.rect.maxX - outWidth, y: block.rect.minY,
                    width: outWidth, height: block.rect.height)).fill()
            }

            // 端点把手（入点/出点拖动热区与视觉同位）。
            NSColor.white.withAlphaComponent(0.75).setFill()
            let handle = min(ZoomTimelineGeometry.handleWidth, block.rect.width)
            NSBezierPath(rect: CGRect(
                x: block.rect.minX, y: block.rect.minY,
                width: handle, height: block.rect.height)).fill()
            NSBezierPath(rect: CGRect(
                x: block.rect.maxX - handle, y: block.rect.minY,
                width: handle, height: block.rect.height)).fill()
        }

        // 片头标签（剪映 01.png 款）：文件名 + 总时间码，黑底半透明圆角（缩略图带左上）。
        let nameLabel = ("\(model.item.name)  \(model.durationTimecode)") as NSString
        let nameAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.white]
        let nameSize = nameLabel.size(withAttributes: nameAttributes)
        let tagRect = CGRect(x: 2, y: band.maxY - nameSize.height - 10,
                             width: nameSize.width + 12, height: nameSize.height + 6)
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: tagRect, xRadius: 3, yRadius: 3).fill()
        nameLabel.draw(at: CGPoint(x: tagRect.minX + 6, y: tagRect.minY + 3), withAttributes: nameAttributes)

        // 轨道选中青色描边（剪映 01.png：整条轨道 teal 1pt 外框）
        NSColor.systemTeal.withAlphaComponent(0.9).setStroke()
        NSBezierPath(rect: CGRect(
            x: 0.5, y: band.minY + 0.5,
            width: bounds.width - 1,
            height: band.height - 1)).stroke()

        // 波纹删除拖选红罩预览（成品区间，盖段块之上——松手即删除接合）。
        if let preview = model.ripplePreview {
            let x0 = ZoomTimelineGeometry.timeToX(preview.0, pxPerSec: scale, offset: offset)
            let x1 = ZoomTimelineGeometry.timeToX(preview.1, pxPerSec: scale, offset: offset)
            NSColor.systemRed.withAlphaComponent(0.35).setFill()
            NSBezierPath(rect: CGRect(
                x: x0, y: band.minY,
                width: max(x1 - x0, 1),
                height: band.height)).fill()
        }

        // 覆盖轨叠层车道（C-1 Task 5）：车道背景（比视频带再淡一档）+ 叠层块（成品轴
        // 元素窗；选中 0.55 / 未选 0.3，镜像既有段块透明度纪律）+ 块内 kind 本地名
        //（过窄截断——裁进块矩形不溢出）。拖拽预览位优先（未提交位移画在拖拽位）。
        let overlayLane = ZoomTimelineGeometry.overlayLaneRect(
            height: bounds.height, width: bounds.width)
        if overlayLane.height > 0 {
            NSColor.quaternaryLabelColor.withAlphaComponent(0.5).setFill()
            NSBezierPath(rect: overlayLane).fill()
            let kindFont = NSFont.systemFont(ofSize: 9, weight: .medium)
            for overlay in model.overlays {
                let times: (start: TimeInterval, end: TimeInterval)
                if let preview = overlayDragPreview, preview.id == overlay.id {
                    times = (preview.start, preview.end)
                } else {
                    times = (overlay.start, overlay.end)
                }
                let x = ZoomTimelineGeometry.timeToX(times.start, pxPerSec: scale, offset: offset)
                let width = max((times.end - times.start) * scale,
                                ZoomTimelineGeometry.minimumBlockWidth)
                let blockRect = CGRect(
                    x: x, y: overlayLane.minY + 2, width: width, height: overlayLane.height - 4)
                let selected = overlay.id == model.selectedOverlayID
                NSColor.systemPurple.withAlphaComponent(selected ? 0.55 : 0.3).setFill()
                NSBezierPath(roundedRect: blockRect, xRadius: 3, yRadius: 3).fill()
                // kind 本地名：块内左上，裁进块矩形（过窄截断，不溢出相邻块）。
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: blockRect).addClip()
                (overlayKindLabel(overlay.kind) as NSString).draw(
                    at: CGPoint(x: blockRect.minX + 3, y: blockRect.minY + 2),
                    withAttributes: [.font: kindFont, .foregroundColor: NSColor.white])
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        // 音量关键帧菱形（剪映对齐·批次 4c-2）：音频车道中线，accent 绿旋转方块。
        // 只画带 volume 的帧——纯变换帧不属于音频车道（评审 I2：此前按 volume 0 画出，
        // 会被误当音量帧拖动/删除）。
        for entry in Self.volumeKeyframeEntries(model.keyframes) {
            let keyframe = entry.keyframe
            let position = keyframePosition(keyframe, scale: scale, offset: offset)
            let size: CGFloat = 8
            let diamond = NSBezierPath()
            diamond.move(to: CGPoint(x: position.x, y: position.y + size / 2))
            diamond.line(to: CGPoint(x: position.x + size / 2, y: position.y))
            diamond.line(to: CGPoint(x: position.x, y: position.y - size / 2))
            diamond.line(to: CGPoint(x: position.x - size / 2, y: position.y))
            diamond.close()
            NSColor.systemGreen.setFill()
            diamond.fill()
            NSColor.white.withAlphaComponent(0.9).setStroke()
            diamond.lineWidth = 1
            diamond.stroke()
        }

        // 磁吸指示线（剪映对齐·黄色竖线：拖拽中吸附生效的可视反馈，盖段块之上）。
        if let snapTime = activeSnapIndicator, dragSession != nil {
            let snapX = ZoomTimelineGeometry.timeToX(
                snapTime, pxPerSec: scale, offset: offset)
            NSColor.systemYellow.setFill()
            NSBezierPath(rect: CGRect(x: snapX - 0.5, y: 0, width: 1, height: bounds.height)).fill()
        }

        // 播放头（剪映 01.png 款）：白色 1.5pt 竖线贯穿全高 + ruler 顶部青色圆点。
        let playheadX = ZoomTimelineGeometry.playheadX(
            playhead: model.playhead, scale: scale, width: bounds.width, offset: offset)
        NSColor.white.setFill()
        NSBezierPath(rect: CGRect(
            x: playheadX, y: 0,
            width: ZoomTimelineGeometry.playheadWidth, height: bounds.height)).fill()
        let dotRadius: CGFloat = 5
        let dot = NSBezierPath(
            ovalIn: CGRect(x: playheadX + ZoomTimelineGeometry.playheadWidth / 2 - dotRadius,
                           y: bounds.height - dotRadius * 2 - 3,
                           width: dotRadius * 2, height: dotRadius * 2))
        NSColor.systemTeal.setFill()
        dot.fill()
    }

    /// 定格/倒放段叠加绘制（Task 16）：
    /// - 定格：取冻结点最近 filmstrip 槽位作块内缩略图 + 右端时长角标；
    /// - 倒放：缩略图帧序由 filmstrip 的源时间↔成品时间镜像映射决定，块上只用 caption；
    /// - 两者 clip 矩形内裁切，`caption`/角标放不下时宁可省略也不溢出相邻块。
    private func drawSynthesizedClipOverlays(model: ZoomEditorModel, scale: CGFloat,
                                            offset: TimeInterval) {
        let band = ZoomTimelineGeometry.videoBandRect(height: bounds.height, width: bounds.width)
        guard band.height > 0, scale > 0 else { return }
        let captionFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
        var cursor: TimeInterval = 0
        for clip in model.clips {
            let start = cursor
            cursor += clip.displayDuration
            guard clip.frozenDuration != nil || clip.reversed else { continue }
            let x0 = ZoomTimelineGeometry.timeToX(start, pxPerSec: scale, offset: offset)
            let x1 = ZoomTimelineGeometry.timeToX(cursor, pxPerSec: scale, offset: offset)
            let rect = CGRect(x: x0, y: band.minY,
                              width: max(x1 - x0, ZoomTimelineGeometry.minimumBlockWidth),
                              height: band.height)
            guard rect.maxX > 0, rect.minX < bounds.width else { continue } // 可视外不画

            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: rect).addClip()

            if clip.frozenDuration != nil {
                if let strip = model.filmstrips[clip.sourceID],
                   let image = nearestFilmstripImage(to: clip.sourceStart, strip: strip) {
                    drawAspectFill(image, in: rect)
                }
                // 轻暗罩：让 caption/角标在任意画面上都可读。
                NSColor.black.withAlphaComponent(0.18).setFill()
                NSBezierPath(rect: rect).fill()
            }

            let caption = clip.frozenDuration != nil ? "定格" : "倒放"
            let badge = clip.frozenDuration.map { String(format: "%.1fs", $0) }
            drawSynthesisLabels(caption: caption, badge: badge, font: captionFont, in: rect)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// 池来源片段名称条（Phase B-2）：普通池来源块左上叠「来源文件名 + 时长」；
    /// 定格/倒放块已有「定格/倒放」caption，不叠加（避免文案重叠），其来源仍可由
    /// 素材页辨认。块窄到放不下时省略；绘制裁进块矩形。
    private func drawPoolSourceClipLabels(model: ZoomEditorModel, scale: CGFloat,
                                          offset: TimeInterval) {
        let band = ZoomTimelineGeometry.videoBandRect(height: bounds.height, width: bounds.width)
        guard band.height > 0, scale > 0 else { return }
        let font = NSFont.systemFont(ofSize: 9, weight: .medium)
        var cursor: TimeInterval = 0
        for clip in model.clips {
            let start = cursor
            cursor += clip.displayDuration
            guard clip.sourceID != nil, clip.frozenDuration == nil, !clip.reversed,
                  let label = model.poolSourceLabel(for: clip) else { continue }
            let x0 = ZoomTimelineGeometry.timeToX(start, pxPerSec: scale, offset: offset)
            let x1 = ZoomTimelineGeometry.timeToX(cursor, pxPerSec: scale, offset: offset)
            let rect = CGRect(x: x0, y: band.minY,
                              width: max(x1 - x0, ZoomTimelineGeometry.minimumBlockWidth),
                              height: band.height)
            guard rect.maxX > 0, rect.minX < bounds.width else { continue } // 可视外不画
            let size = synthesisTagSize(label, font: font)
            guard rect.width >= size.width + 6 else { continue } // 放不下 → 省略

            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: rect).addClip()
            drawSynthesisTag(label, font: font,
                             at: CGPoint(x: rect.minX + 3, y: rect.maxY - size.height - 3))
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// 块内 caption（左上）与时长角标（右上，仅定格）。先量宽再决定画谁；
    /// 两者都放不下则只画能放下的那个，调用方已把绘制裁进块矩形（绝不溢出）。
    private func drawSynthesisLabels(caption: String, badge: String?,
                                     font: NSFont, in rect: CGRect) {
        let inset: CGFloat = 3
        let captionSize = synthesisTagSize(caption, font: font)
        let badgeSize = badge.map { synthesisTagSize($0, font: font) } ?? .zero
        let bothWidth = captionSize.width + badgeSize.width + inset * 3
        let canCaption = rect.width >= captionSize.width + inset * 2
        let canBadge = badgeSize.width > 0 && rect.width >= badgeSize.width + inset * 2
        let y = rect.maxY - max(captionSize.height, badgeSize.height) - inset

        if canCaption, badge == nil || rect.width >= bothWidth {
            drawSynthesisTag(caption, font: font,
                             at: CGPoint(x: rect.minX + inset, y: y))
            if let badge, canBadge {
                drawSynthesisTag(badge, font: font,
                                 at: CGPoint(x: rect.maxX - badgeSize.width - inset, y: y))
            }
        } else if canBadge, let badge {
            // 极窄定格块：caption 放不下时优先保留时长角标（信息量更大）。
            drawSynthesisTag(badge, font: font,
                             at: CGPoint(x: rect.maxX - badgeSize.width - inset, y: y))
        } else if canCaption {
            drawSynthesisTag(caption, font: font,
                             at: CGPoint(x: rect.minX + inset, y: y))
        }
    }

    private func synthesisTagSize(_ text: String, font: NSFont) -> CGSize {
        let size = (text as NSString).size(withAttributes: [.font: font])
        return CGSize(width: size.width + 8, height: size.height + 4)
    }

    private func drawSynthesisTag(_ text: String, font: NSFont, at origin: CGPoint) {
        let size = synthesisTagSize(text, font: font)
        let tagRect = CGRect(origin: origin, size: size)
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: tagRect, xRadius: 3, yRadius: 3).fill()
        (text as NSString).draw(
            at: CGPoint(x: tagRect.minX + 4, y: tagRect.minY + 2),
            withAttributes: [.font: font, .foregroundColor: NSColor.white])
    }

    /// 冻结点最近的 filmstrip 槽位（Task 16：定格段无源区间，不能依赖槽位→成品映射，
    /// 必须按源时间就近取帧；无槽位 → nil）。
    private func nearestFilmstripImage(to sourceTime: TimeInterval,
                                       strip: OfflineZoomRenderer.Filmstrip) -> CGImage? {
        strip.images.min { abs($0.key - sourceTime) < abs($1.key - sourceTime) }?.value
    }

    /// 叠层 kind 本地名（车道块内标签；C-2 起随 kind 扩充）。
    private func overlayKindLabel(_ kind: EditOverlay.Kind) -> String {
        switch kind {
        case .box: NSLocalizedString("标注框", comment: "Overlay lane box kind label")
        case .text: NSLocalizedString("文本", comment: "Overlay lane text kind label")
        }
    }

    /// aspect-fill 绘制（裁切铺满目标矩形——filmstrip 槽位帧与定格块叠帧共用满铺
    /// 语义）。绘制矩形经 `ZoomTimelineGeometry.aspectFillRect` 纯函数（双轴居中
    /// 钉测面）；letterbox（fit）已无生产调用点，绘制薄壳随之移除，纯函数缝保留。
    private func drawAspectFill(_ image: CGImage, in rect: CGRect) {
        drawScaledImage(image, in: rect, mode: .fill)
    }

    /// 等比缩放绘制共用薄壳：矩形经 `ZoomTimelineGeometry.aspectScaledRect` 纯函数
    /// （fill/fit 双语义钉测面），clip 兜底 + NSImage 绘制。
    private func drawScaledImage(_ image: CGImage, in rect: CGRect,
                                 mode: ZoomTimelineGeometry.AspectScaleMode) {
        let drawRect = ZoomTimelineGeometry.aspectScaledRect(
            imageSize: CGSize(width: image.width, height: image.height), in: rect, mode: mode)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.clip(to: rect)
        NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)).draw(in: drawRect)
        context.restoreGState()
    }

    // MARK: 鼠标事件（原生通道）

    /// Esc 取消换位拖拽（D2）：会话与预览即清（松手语义等同；后续 mouseDragged/
    /// mouseUp 因会话为 nil 自然无操作）。
    override func cancelOperation(_ sender: Any?) {
        if case .reorder = dragSession?.kind {
            dragSession = nil
            reorderDragPreview = nil
        }
        super.cancelOperation(sender)
    }

    override func mouseDown(with event: NSEvent) {
        guard let model else { return }
        let point = convert(event.locationInWindow, from: nil)
        let scale = pxPerSec(model: model)
        let offset = model.timelineOffset
        // 覆盖轨叠层车道（C-1 Task 5）：车道内命中 = 选中叠层（空档 = 取消选择）并武装
        // 整块拖动；车道外落既有音频车道/视频带逻辑（车道与音频车道纵向不相交）。
        let overlayLane = ZoomTimelineGeometry.overlayLaneRect(
            height: bounds.height, width: bounds.width)
        if overlayLane.contains(point) {
            let hitID = ZoomTimelineGeometry.overlayHit(
                x: point.x, laneRect: overlayLane,
                overlays: model.overlays.map { (id: $0.id, start: $0.start, end: $0.end) },
                pxPerSec: scale, offset: offset)
            model.selectedOverlayID = hitID
            if let id = hitID,
               let overlay = model.overlays.first(where: { $0.id == id }) {
                let cursorTime = ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: offset)
                dragSession = DragSession(
                    kind: .overlayMove(id: id, grabOffset: cursorTime - overlay.start,
                                       originalStart: overlay.start, originalEnd: overlay.end),
                    startX: point.x, lastSnappedTime: overlay.start)
            }
            return
        }
        // 音频车道（下车道）优先：关键帧菱形命中 → 拖动/⌥删；双击空白 → 添加。
        if ZoomTimelineGeometry.isAudioLane(y: point.y, height: bounds.height) {
            if let index = nearestKeyframeIndex(at: point, model: model, scale: scale, offset: offset) {
                if event.modifierFlags.contains(.option) {
                    model.removeKeyframe(at: index)
                    return
                }
                dragSession = DragSession(
                    kind: .keyframeHandle(originalTime: model.keyframes[index].outputTime),
                    startX: point.x, lastSnappedTime: model.keyframes[index].outputTime)
                return
            }
            if event.clickCount >= 2 {
                let time = min(max(ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: offset),
                                   0), model.outputDuration)
                model.addKeyframe(at: time, volume: volumeFromY(point.y))
                return
            }
            // 单击音频道 = 跳播（与视频带一致）；拖动落入下方通用波纹删除分支
        }
        let zoomBlocks = currentBlocks(scale: scale)
        let clipBlocks = ZoomTimelineGeometry.clipBlocks(
            clips: model.clips, scale: scale, offset: offset, height: bounds.height)
        switch ZoomTimelineGeometry.hit(at: point, zoomBlocks: zoomBlocks,
                                        seams: seamHandlePositions(), height: bounds.height,
                                        clipBlocks: clipBlocks) {
        case .leadingHandle(let index):
            beginZoomDrag(index: index, isLeading: true, startX: point.x, model: model)
        case .trailingHandle(let index):
            beginZoomDrag(index: index, isLeading: false, startX: point.x, model: model)
        case .segment(let index):
            model.selectedIndex = index
        case .seamHandle(let seamIndex):
            // 接缝把手：base = 接缝当前源时间（输出边界 → 源时间）
            let boundaryOutput = model.clips.prefix(seamIndex).reduce(0) { $0 + $1.displayDuration }
            let baseSource = model.clipsDocument.sourceTime(forOutputTime: boundaryOutput)
                ?? model.clipsDocument.sourceTime(forOutputTime: max(boundaryOutput - 0.01, 0))
                ?? 0
            dragSession = DragSession(
                kind: .seamHandle(seamIndex: seamIndex, baseSourceTime: baseSource),
                startX: point.x, lastSnappedTime: baseSource)
        case .clipBlock(let index):
            let rawTime = ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: offset)
            if event.modifierFlags.contains(.option) {
                // ⌥ + 块上按下 = 框选波纹删除起选（原空白拖选迁移——升格后片段铺满
                // 视频带，空白不复存在；Task 7 手势重划 D2）。
                let snapped = ZoomTimelineGeometry.magnetSnap(
                    proposed: rawTime, previous: nil, activeSnap: nil,
                    candidates: magnetCandidates(model: model),
                    toleranceSeconds: snapTolerance(pxPerSec: scale))
                let anchor = snapped?.time ?? rawTime
                activeSnapIndicator = snapped != nil ? anchor : nil
                dragSession = DragSession(
                    kind: .rippleDelete(anchor: anchor), startX: point.x, lastSnappedTime: anchor)
                return
            }
            // 块按下待定：单击（未拖 ≥6px）= 选中 + 播放头落点；拖动 = 换位（Task 8）。
            pendingClipPress = (index: index, startX: point.x, time: rawTime)
        case .background:
            let rawTime = ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: offset)
            if event.modifierFlags.contains(.command), let clipIndex = model.clipIndex(atOutputTime: rawTime) {
                // ⌘+点击 = 选中 clip（速度面板）
                model.selectedClipIndex = model.selectedClipIndex == clipIndex ? nil : clipIndex
                return
            }
            if event.modifierFlags.contains(.option) {
                // ⌥ + 空白按下：框选波纹删除起选（升格后空白仅剩无 clip 覆盖区）。
                let snapped = ZoomTimelineGeometry.magnetSnap(
                    proposed: rawTime, previous: nil, activeSnap: nil,
                    candidates: magnetCandidates(model: model),
                    toleranceSeconds: snapTolerance(pxPerSec: scale))
                let anchor = snapped?.time ?? rawTime
                activeSnapIndicator = snapped != nil ? anchor : nil
                dragSession = DragSession(
                    kind: .rippleDelete(anchor: anchor), startX: point.x, lastSnappedTime: anchor)
                return
            }
            // 空白按下（无 ⌥）：仅点击跳播（松手未拖；拖选已退役迁 ⌥）。
            let snapped = ZoomTimelineGeometry.magnetSnap(
                proposed: rawTime, previous: nil, activeSnap: nil,
                candidates: magnetCandidates(model: model), toleranceSeconds: snapTolerance(pxPerSec: scale))
            let anchor = snapped?.time ?? rawTime
            activeSnapIndicator = snapped != nil ? anchor : nil
            dragSession = DragSession(
                kind: .rippleDelete(anchor: anchor), startX: point.x, lastSnappedTime: anchor)
        }
    }

    /// 可拖拽接缝（成品坐标 + 显式接缝号）。与定格/倒放相邻的接缝**不建把手**：
    /// `movingSeam` 会拒绝这些接缝（Task 10a 裁定 H），UI 若仍可命中就是拖一个没反应
    /// 的东西。判定口径同 `EditDocument.isSeamAdjacentToSynthesized`（片头缝 0 本就不在
    /// 数组里；片尾缝 = clips.count，末段为合成段时同样过滤）。
    private func seamHandlePositions() -> [(seam: Int, position: CGFloat)] {
        guard let model else { return [] }
        var positions: [(seam: Int, position: CGFloat)] = []
        var cursor: TimeInterval = 0
        let scale = pxPerSec(model: model)
        for (offset, clip) in model.clips.enumerated() {
            cursor += clip.displayDuration
            let seam = offset + 1
            guard !EditDocument.isSeamAdjacentToSynthesized(seam, clips: model.clips) else { continue }
            positions.append((
                seam: seam,
                position: ZoomTimelineGeometry.timeToX(
                    cursor, pxPerSec: scale, offset: model.timelineOffset)))
        }
        return positions
    }

    /// 音频子行几何（剪映复刻）：中线与半幅（y 向上；子行 = 底部 16pt）。
    private var audioLaneCenter: CGFloat { ZoomTimelineGeometry.audioLaneHeight / 2 }
    private var audioLaneHalf: CGFloat { ZoomTimelineGeometry.audioLaneHeight / 2 - 2 }

    /// 音频车道参与绘制/命中的帧（纯函数，钉测用）：只保留 `volume != nil` 的帧，并带回
    /// **原数组下标**（删除/拖动按原下标操作）。纯变换帧（scale/rotation 等）不进音频车道。
    nonisolated static func volumeKeyframeEntries(_ keyframes: [EditKeyframe])
        -> [(index: Int, keyframe: EditKeyframe)] {
        keyframes.enumerated().compactMap { index, keyframe in
            keyframe.volume != nil ? (index, keyframe) : nil
        }
    }

    /// 关键帧菱形中心（画布坐标）。
    private func keyframePosition(_ keyframe: EditKeyframe, scale: CGFloat, offset: TimeInterval) -> CGPoint {
        CGPoint(
            x: ZoomTimelineGeometry.timeToX(keyframe.outputTime, pxPerSec: scale, offset: offset),
            y: audioLaneCenter + CGFloat(keyframe.volume ?? 0) * audioLaneHalf) // 调用方只传音量帧（nil 防御性按 0）
    }

    /// 最近**音量**关键帧下标（≤8pt 命中；返回原数组下标）。纯变换帧不参与音频车道
    /// 命中（评审 I2：此前可被拖动写成音量帧 / ⌥ 删除）。
    private func nearestKeyframeIndex(at point: CGPoint, model: ZoomEditorModel,
                                      scale: CGFloat, offset: TimeInterval) -> Int? {
        var nearest: Int?
        var nearestDistance: CGFloat = 8
        for entry in Self.volumeKeyframeEntries(model.keyframes) {
            let position = keyframePosition(entry.keyframe, scale: scale, offset: offset)
            let distance = hypot(point.x - position.x, point.y - position.y)
            if distance <= nearestDistance {
                nearest = entry.index
                nearestDistance = distance
            }
        }
        return nearest
    }

    /// 音频道纵坐标 → 音量（0…1）。
    private func volumeFromY(_ y: CGFloat) -> Double {
        Double(min(max((y - audioLaneCenter) / max(audioLaneHalf, 1), 0), 1))
    }

    private func beginZoomDrag(index: Int, isLeading: Bool, startX: CGFloat, model: ZoomEditorModel) {
        guard model.segments.indices.contains(index) else { return }
        let segment = model.segments[index]
        let origin = isLeading ? segment.start : segment.end
        dragSession = DragSession(
            kind: .zoomHandle(index: index, isLeading: isLeading,
                              originalStart: segment.start, originalEnd: segment.end),
            startX: startX, lastSnappedTime: origin)
    }

    /// 磁点容差（吸附剪映对齐）：把手宽度换算秒（1.25×——磁吸窗略宽于把手，配合粘滞）。
    private func snapTolerance(pxPerSec: CGFloat) -> TimeInterval {
        TimeInterval(ZoomTimelineGeometry.handleWidth / max(pxPerSec, 0.001)) * 1.25
    }

    /// 磁点收集（剪映对齐）：0 / 源时长 / 播放头 / 各剪除段与缩放段端点（排除集由调用方过滤）。
    private func magnetCandidates(model: ZoomEditorModel, excludingCut cutIndex: Int? = nil,
                                  excludingZoom zoomIndex: Int? = nil) -> [TimeInterval] {
        var candidates: [TimeInterval] = [0, model.timelineDuration, model.playhead]
        for (index, clip) in model.clips.enumerated() where index != cutIndex {
            candidates.append(contentsOf: [clip.sourceStart, clip.sourceEnd])
        }
        for (index, segment) in model.segments.enumerated() where index != zoomIndex {
            candidates.append(contentsOf: [segment.start, segment.end])
        }
        return candidates
    }

    /// 磁吸一步（邻近/粘滞/穿越 + 指示线维护）：返回生效时间；nil = 不吸附（清线用原值）。
    private func magnet(_ proposed: TimeInterval, previous: TimeInterval,
                        model: ZoomEditorModel, scale: CGFloat,
                        excludingCut cutIndex: Int? = nil, excludingZoom zoomIndex: Int? = nil) -> TimeInterval {
        let result = ZoomTimelineGeometry.magnetSnap(
            proposed: proposed, previous: previous, activeSnap: activeSnapIndicator,
            candidates: magnetCandidates(model: model, excludingCut: cutIndex, excludingZoom: zoomIndex),
            toleranceSeconds: snapTolerance(pxPerSec: scale))
        if let result {
            activeSnapIndicator = result.time
            return result.time
        }
        activeSnapIndicator = nil
        return proposed
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // 片段块待定态：拖越阈值 → 升格换位会话（Task 8：grabOffset = 此刻指针相对
        // 块输出起点——块随指针刚性平移的锚）；未越阈值保持单击候选，不产生预览。
        if let pending = pendingClipPress, let model {
            let scale = pxPerSec(model: model)
            let offset = model.timelineOffset
            if abs(point.x - pending.startX) >= 6 {
                pendingClipPress = nil
                dragSession = DragSession(
                    kind: .reorder(fromIndex: pending.index, targetIndex: pending.index),
                    startX: pending.startX, lastSnappedTime: 0)
            }
            return
        }
        guard let session = dragSession, let model else { return }
        let scale = pxPerSec(model: model)
        let offset = model.timelineOffset
        let delta = (point.x - session.startX) / scale
        switch session.kind {
        case .zoomHandle(let index, let isLeading, let originalStart, let originalEnd):
            let start = isLeading ? originalStart + delta : originalStart
            let end = isLeading ? originalEnd : originalEnd + delta
            model.dragPreview = ZoomEditorModel.DragPreview(index: index, start: start, end: end)
            // 拖动扫查：预览跟随被拖端点（输出坐标）
            model.scrub(to: isLeading ? start : end)
        case .seamHandle(let seamIndex, let baseSourceTime):
            // 接缝拖动：光标成品位移 → 源位移（× 邻接 clip 速度——取右 clip，越界回左）
            let currentTime = ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: offset)
            let outputDelta = currentTime - session.lastSnappedTime
            let neighbourSpeed = model.clips.indices.contains(seamIndex)
                ? model.clips[seamIndex].speed
                : (model.clips.last?.speed ?? 1)
            let sourceTarget = baseSourceTime + outputDelta * neighbourSpeed
            model.moveSeam(at: seamIndex, toSourceTime: sourceTarget)
            model.scrub(to: currentTime)
        case .reorder(let fromIndex, _):
            // 换位光标锚定（2026-12-20——前两版败因：绝对最近缝在长片段上恒自身、
            // 前缘规则要拖满邻居全长）：插入位 = **光标**在短化序列（移除拖拽片段）
            // 中落在哪个片段之内/之前 → 插到它前面。光标越过缝 ⇔ 插入位越过缝，
            // 手感与视觉（幽灵块跟手 + 缝高亮线）一致。播放头/ticker 不受影响。
            let pointerTime = max(
                ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: offset), 0)
            var target = 0
            var cursor2: TimeInterval = 0
            for (index, clip) in model.clips.enumerated() {
                if index == fromIndex { continue }
                let end = cursor2 + clip.displayDuration
                if pointerTime < end - 1e-9 { break } // 光标在本片段区间内/之前 → 插它前面
                cursor2 = end
                target += 1
            }
            dragSession?.kind = .reorder(fromIndex: fromIndex, targetIndex: target)
            reorderDragPreview = (fromIndex: fromIndex, targetIndex: target,
                                  dragDX: point.x - session.startX)
        case .rippleDelete(let anchor):
            // 波纹删除拖选（⌥ 武装——Task 7 手势重划 D2：原空白拖选退役）：红罩预览
            //（含磁吸/穿越）；扫查跟随光标（原始成品坐标）。无 ⌥ → 仅点击跳播路径。
            guard event.modifierFlags.contains(.option) else { return }
            guard abs(point.x - session.startX) >= 4 else { return }
            let previous = session.lastSnappedTime
            let raw = ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: offset)
            let snappedTime = magnet(raw, previous: previous, model: model, scale: scale)
            model.ripplePreview = (min(anchor, snappedTime), max(anchor, snappedTime))
            model.scrub(to: snappedTime)
            dragSession?.lastSnappedTime = snappedTime
        case .keyframeHandle(let originalTime):
            _ = originalTime
            // 拖动关键帧：横向=时间（钳成片时长），纵向=音量；逐事件提交（撤销栈逐快照）
            let newTime = min(max(ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: offset),
                                 0), model.outputDuration)
            model.moveKeyframe(fromOriginalTime: session.lastSnappedTime,
                               to: newTime, volume: volumeFromY(point.y))
            dragSession?.lastSnappedTime = newTime
        case .overlayMove(let id, let grabOffset, let originalStart, let originalEnd):
            // 叠层整块拖动（C-1 Task 5）：光标时间 − 按下偏移 = 提案起点 → 磁吸（既有
            // 磁点集）→ 预览画在拖拽位（未提交）；越界由提交闸 validate 钳制兜底。
            let cursorTime = ZoomTimelineGeometry.xToTime(point.x, pxPerSec: scale, offset: offset)
            let snapped = magnet(cursorTime - grabOffset, previous: session.lastSnappedTime,
                                 model: model, scale: scale)
            let length = max(originalEnd - originalStart, 0)
            overlayDragPreview = (id: id, start: snapped, end: snapped + length)
            dragSession?.lastSnappedTime = snapped
            model.scrub(to: snapped)
        }
    }
    override func mouseUp(with event: NSEvent) {
        defer {
            dragSession = nil
            activeSnapIndicator = nil // 磁吸指示线松手即清
            model?.ripplePreview = nil
            if model?.dragPreview != nil { model?.dragPreview = nil }
            overlayDragPreview = nil
            reorderDragPreview = nil
        }
        // 片段块单击（未拖 ≥6px）：选中该片段 + 播放头落到点击点（2026-12-19 D2）。
        if let pending = pendingClipPress {
            pendingClipPress = nil
            if let model {
                model.selectedClipIndex = pending.index
                model.seek(to: pending.time)
            }
            return
        }
        guard let session = dragSession, let model else { return }
        switch session.kind {
        case .reorder(let fromIndex, let targetIndex):
            // 换位提交：拖回原位 = 无操作（不走闸、不污染撤销栈）。
            if targetIndex != fromIndex {
                model.moveClip(fromIndex: fromIndex, toIndex: targetIndex)
            }
        case .zoomHandle(let index, _, _, _):
            if let preview = model.dragPreview {
                model.commitDrag(index: index, start: preview.start, end: preview.end)
            }
        case .seamHandle:
            break // moveSeam 已逐拖拽事件提交（统一闸+撤销栈逐事件快照）
        case .rippleDelete(let anchor):
            if let preview = model.ripplePreview {
                model.cutOutputRange(lower: preview.0, upper: preview.1)
                model.settlePlayhead()
                _ = anchor
            } else {
                model.seek(to: session.lastSnappedTime) // 点击背景跳播
            }
        case .keyframeHandle:
            break // moveKeyframe 已逐拖拽事件提交（撤销栈逐事件快照）
        case .overlayMove(let id, _, _, _):
            // 叠层整块拖动提交（C-1 Task 5）：拖拽过 → 预览位经统一闸（validate + 钳制
            // + 撤销栈 + 草稿）；未拖拽 = 仅选中（mouseDown 已置位），无需提交。
            if let preview = overlayDragPreview {
                model.setOverlayTimeRange(id: id, start: preview.start, end: preview.end)
            }
        }
    }

    /// 右键（含 Control+左键）：缩放段块 → 先选中再弹「删除分段」菜单；接缝/背景无菜单。
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let model else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let scale = pxPerSec(model: model)
        switch ZoomTimelineGeometry.hit(at: point, zoomBlocks: currentBlocks(scale: scale),
                                        seams: seamHandlePositions(), height: bounds.height) {
        case .leadingHandle(let hitIndex), .trailingHandle(let hitIndex), .segment(let hitIndex):
            guard model.segments.indices.contains(hitIndex) else { return nil }
            model.selectedIndex = hitIndex
            return ZoomEditorMenus.deleteSegment(at: hitIndex, model: model)
        case .seamHandle(let seamIndex):
            guard model.clips.indices.contains(seamIndex - 1), seamIndex < model.clips.count else {
                return nil // 片头/片尾缝无转场
            }
            return ZoomEditorMenus.transitionMenu(at: seamIndex, model: model)
        case .clipBlock(let hitIndex):
            // 片段块右键：先选中（⌫ 分割删除等键盘流可用）；块专属菜单后续批次。
            model.selectedClipIndex = hitIndex
            return nil
        case .background:
            return nil
        }
    }

}

/// 编辑器右键菜单（NSMenu 组装薄层）：点击分发代理经 `RetainingMenu` 与菜单同寿命
///（NSMenuItem.target 弱引用），复用列表窗修复的 `MenuActionProxy`。
enum ZoomEditorMenus {
    static func deleteSegment(at index: Int, model: ZoomEditorModel) -> NSMenu {
        let menu = RetainingMenu()
        let proxy = MenuActionProxy { [weak model] in
            Task { @MainActor in model?.removeSegment(at: index) } // NSMenu 动作投递在主线程，显式 hop 与库惯例一致
        }
        let item = NSMenuItem(
            title: NSLocalizedString("删除分段", comment: "Segment menu delete"), action: #selector(MenuActionProxy.picked), keyEquivalent: "")
        item.target = proxy
        menu.addItem(item)
        menu.retainedProxies = [proxy]
        return menu
    }

    /// 接缝转场菜单（批次 4c-2）：已有 → 删除；无 → 添加黑场/溶解（默认 0.5s）。
    @MainActor
    static func transitionMenu(at seamIndex: Int, model: ZoomEditorModel) -> NSMenu {
        let menu = RetainingMenu()
        var proxies: [MenuActionProxy] = []
        func addItem(_ title: String, _ action: @escaping () -> Void) {
            let proxy = MenuActionProxy(action: action)
            let item = NSMenuItem(
                title: title, action: #selector(MenuActionProxy.picked), keyEquivalent: "")
            item.target = proxy
            menu.addItem(item)
            proxies.append(proxy)
        }
        if let existing = model.transitions[seamIndex] {
            // 已有转场：时长档位 + 删除
            for duration in [0.5, 1.0, 1.5, 2.0] {
                let selected = abs(existing.duration - duration) < 1e-9
                addItem(
                    String(format: NSLocalizedString("%.1fs%@", comment: "Transition duration"),
                           duration, selected ? " ✓" : "")) { [weak model] in
                    Task { @MainActor in
                        model?.setTransitionDuration(at: seamIndex, duration: duration)
                    }
                }
            }
            addItem(NSLocalizedString("删除转场", comment: "Transition menu delete")) { [weak model] in
                Task { @MainActor in model?.removeTransition(at: seamIndex) }
            }
        } else {
            addItem(NSLocalizedString("添加黑场转场（1s）", comment: "Add black transition")) { [weak model] in
                Task { @MainActor in model?.addTransition(at: seamIndex, kind: .black) }
            }
            addItem(NSLocalizedString("添加溶解转场（1s）", comment: "Add crossfade transition")) { [weak model] in
                Task { @MainActor in model?.addTransition(at: seamIndex, kind: .crossfade) }
            }
        }
        menu.retainedProxies = proxies
        return menu
    }

}
