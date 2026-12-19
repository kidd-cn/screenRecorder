import CoreGraphics
import CoreText
import Foundation

/// 覆盖轨画布渲染真源（C-1 Task 2 / C-2 Task 2）：预览叠层视图与导出逐帧合成共用此
/// 唯一绘制入口——纯函数 CG 绘制（无状态），输入归一化几何（左上原点 0…1，相对输出
/// 画布）+ 成品轴时间窗，输出 sRGB 透明底 CGImage；贴到哪一层（预览 NSView / 导出
/// CIImage 合成）由调用方定。归一化 → CG 坐标翻转只在 `canvasRect` 写一次，其余路径
/// 不得再翻（CoreText 在未翻转 CG 上下文首行绘于 path 顶，直接 `CTFrameDraw` 零额外
/// 变换）。C-2：kind 分派 box 填充 / text CoreText 绘制（横向段落居中 + 块纵向居中 +
/// 描边负宽同绘填充）+ 入场淡入（kind 无关单路径乘数）。
enum OverlayCanvasRenderer {
    /// 画布叠层帧：活跃元素（成品轴 `start ≤ t < end` 半开）按**数组顺序**绘制
    /// ——数组后者压前者 = z 顶层，与时间线车道命中口径一致（Task 5）。无活跃元素
    /// → nil（调用方零开销跳过整帧合成）；文本元素空内容/字号非法（≤ 0 或非有限）
    /// 在活跃过滤即剔除——无可绘内容，与无活跃元素同为 nil（模型不拒空文本，剪映
    /// 允许占位）。单元素 fillHex 解析失败跳过不画（NSLog 记录，不炸整帧——样式坏
    /// 不连坐其余元素）。
    static func cgImage(for overlays: [EditOverlay], at outputTime: TimeInterval,
                        canvasSize: CGSize) -> CGImage? {
        let active = overlays
            .filter { $0.start <= outputTime && outputTime < $0.end }
            .filter { $0.kind != .text || (!$0.text.isEmpty && $0.fontSize > 0 && $0.fontSize.isFinite) }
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
            // 入场淡入乘数（kind 无关单路径）：fade 元素 alpha 随
            // (t − start)/entranceDuration 线性 0→1，钳 [0, 1]（下界钳 0 防浮点噪声
            // 出负 alpha）；none 恒 1——box 旧路径像素逐位不变。
            let multiplier: Double
            if overlay.entrance == .fade {
                multiplier = max(0, min(1, (outputTime - overlay.start) / EditOverlay.entranceDuration))
            } else {
                multiplier = 1
            }
            guard let fill = fillColor(hex: overlay.fillHex,
                                       opacity: overlay.opacity * multiplier) else {
                NSLog("OverlayCanvasRenderer: 叠层 %@ fillHex 解析失败（%@），跳过该元素",
                      overlay.id, overlay.fillHex)
                continue
            }
            switch overlay.kind {
            case .box:
                context.setFillColor(fill)
                context.fill(canvasRect(for: overlay.rect, canvasSize: canvasSize))
            case .text:
                drawText(overlay, color: fill, in: context, canvasSize: canvasSize)
            }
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

    /// 文本元素 CoreText 绘制（C-2）：归一化字号 × 画布高 = 字号 pt。横向居中
    /// （CTParagraphStyle alignment）+ 块纵向居中于 rect（帧路径 = canvasRect 内
    /// `minY + (rectH − min(h, rectH))/2` 偏移），超框裁剪到 rect（clip 兜 glyph
    /// 出血）。描边 `strokeHex`/`strokeWidth` 齐备时 `kCTStrokeWidthAttributeName`
    /// 取**负值**——负 = 描边+填充同绘，正 = 空心丢填充（剪映式描边字填充不可丢）；
    /// 描边色解析失败视为无描边（不记日志——描边可选态与填充态解耦）。未翻转上下文
    /// 直接 `CTFrameDraw`，零额外变换——首行绘于 path 顶即图顶语义。未知名字体
    /// `CTFontCreateWithName` 自动回退（不炸不跳）；排版建议尺寸非有限/非正跳元素
    /// 不炸整帧（box 纪律）。填充色解析失败已在调用方前置跳过。
    private static func drawText(_ overlay: EditOverlay, color: CGColor,
                                 in context: CGContext, canvasSize: CGSize) {
        let rect = canvasRect(for: overlay.rect, canvasSize: canvasSize)
        let fontSize = overlay.fontSize * canvasSize.height
        let font: CTFont
        if overlay.fontName.isEmpty || overlay.fontName == "system" {
            // 本 SDK 导入该 API 为可空返回；系统 UI 字体实际恒存在，nil 兜底
            // CTFontCreateWithName（恒返回有效字体）——不炸整帧。
            font = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        } else {
            font = CTFontCreateWithName(overlay.fontName as CFString, fontSize, nil)
        }
        var attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
        ]
        if !overlay.strokeHex.isEmpty, overlay.strokeWidth > 0, overlay.strokeWidth.isFinite,
           let stroke = fillColor(hex: overlay.strokeHex, opacity: 1) {
            attributes[kCTStrokeColorAttributeName] = stroke
            let strokePt = -(overlay.strokeWidth * canvasSize.height) // 负值 = 填充+描边同绘
            attributes[kCTStrokeWidthAttributeName] = NSNumber(value: strokePt)
        }
        var alignment = CTTextAlignment.center
        // 指针存活性包进 withUnsafePointer 闭包——CTParagraphStyleCreate 在同作用域
        // 内即完成拷贝，不依赖临时指针出语句存活。
        let paragraphStyle: CTParagraphStyle = withUnsafePointer(to: &alignment) { ptr in
            CTParagraphStyleCreate(
                [CTParagraphStyleSetting(spec: .alignment,
                                         valueSize: MemoryLayout<CTTextAlignment>.size,
                                         value: ptr)], 1)
        }
        attributes[kCTParagraphStyleAttributeName] = paragraphStyle

        guard let attributed = CFAttributedStringCreate(
                  nil, overlay.text as CFString, attributes as CFDictionary)
        else { return }
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        var fitRange = CFRange()
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil,
            CGSize(width: rect.width, height: .greatestFiniteMagnitude), &fitRange)
        guard suggested.height.isFinite, suggested.height > 0 else { return }
        // 块纵向居中：可见块高 = min(排版高, rectH)，块顶 = rect 顶下移 (rectH − 块高)/2。
        // ⚠️ 帧路径**不可**直接取块高——CoreText 路径矮于单行高时 typeset 零行（实测
        // 空帧）；路径取全排版高、顶对齐居中块顶，可见性由 clip(rect) 收口。
        let blockHeight = min(suggested.height, rect.height)
        let centeredBlockTop = rect.minY + (rect.height + blockHeight) / 2
        let frameRect = CGRect(x: rect.minX, y: centeredBlockTop - suggested.height,
                               width: rect.width, height: suggested.height)
        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(location: 0, length: 0),
            CGPath(rect: frameRect, transform: nil), nil)
        context.saveGState()
        context.clip(to: rect) // 超框裁剪到 rect
        CTFrameDraw(frame, context)
        context.restoreGState()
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
