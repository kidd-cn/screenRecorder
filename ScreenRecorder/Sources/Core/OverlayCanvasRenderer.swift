import CoreGraphics
import Foundation

/// 覆盖轨画布渲染真源（C-1 Task 2）：预览叠层视图与导出逐帧合成共用此唯一绘制入口
/// ——纯函数 CG 绘制（无状态），输入归一化几何（左上原点 0…1，相对输出画布）+
/// 成品轴时间窗，输出 sRGB 透明底 CGImage；贴到哪一层（预览 NSView / 导出 CIImage
/// 合成）由调用方定。归一化 → CG 坐标翻转只在 `canvasRect` 写一次，其余路径不得再翻。
/// 字体/描边等 kind 扩展绘制位留给 C-2（本批只有 box 填充）。
enum OverlayCanvasRenderer {
    /// 画布叠层帧：活跃元素（成品轴 `start ≤ t < end` 半开）按**数组顺序**绘制
    /// ——数组后者压前者 = z 顶层，与时间线车道命中口径一致（Task 5）。无活跃元素
    /// → nil（调用方零开销跳过整帧合成）。单元素 fillHex 解析失败跳过不画（NSLog
    /// 记录，不炸整帧——样式坏不连坐其余元素）。
    static func cgImage(for overlays: [EditOverlay], at outputTime: TimeInterval,
                        canvasSize: CGSize) -> CGImage? {
        let active = overlays.filter { $0.start <= outputTime && outputTime < $0.end }
        guard !active.isEmpty, canvasSize.width.isFinite, canvasSize.height.isFinite,
              canvasSize.width > 0, canvasSize.height > 0 else { return nil }
        let width = Int(canvasSize.width.rounded(.awayFromZero))
        let height = Int(canvasSize.height.rounded(.awayFromZero))
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        for overlay in active {
            guard let fill = fillColor(hex: overlay.fillHex, opacity: overlay.opacity) else {
                NSLog("OverlayCanvasRenderer: 叠层 %@ fillHex 解析失败（%@），跳过该元素",
                      overlay.id, overlay.fillHex)
                continue
            }
            context.setFillColor(fill)
            context.fill(canvasRect(for: overlay.rect, canvasSize: canvasSize))
        }
        return context.makeImage()
    }

    /// 归一化左上原点 rect → CG 左下原点 rect 翻转映射（纯函数；**唯一翻转点**）：
    /// x/宽高按画布比例线性缩放，y 取「画布高 − 归一化 maxY × 画布高」——归一化
    /// 顶边落在 CG 的 maxY 处（图顶）。
    nonisolated static func canvasRect(for normalized: CGRect,
                                       canvasSize: CGSize) -> CGRect {
        CGRect(
            x: normalized.minX * canvasSize.width,
            y: canvasSize.height * (1 - normalized.maxY),
            width: normalized.width * canvasSize.width,
            height: normalized.height * canvasSize.height)
    }

    /// #RRGGBB → sRGB CGColor（alpha = opacity 钳 0…1；输入未必先过 validate）。
    /// 解析失败 nil（调用方跳过该元素）。可省 `#` 前缀；大小写不敏感。
    private static func fillColor(hex: String, opacity: Double) -> CGColor? {
        var body = Substring(hex)
        if body.first == "#" { body = body.dropFirst() }
        guard body.count == 6, let value = UInt32(body, radix: 16) else { return nil }
        return CGColor(
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            components: [
                CGFloat((value >> 16) & 0xFF) / 255,
                CGFloat((value >> 8) & 0xFF) / 255,
                CGFloat(value & 0xFF) / 255,
                CGFloat(min(max(opacity, 0), 1))])
    }
}
