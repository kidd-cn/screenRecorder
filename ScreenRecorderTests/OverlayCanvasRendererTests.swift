import CoreGraphics
import Foundation
import XCTest

@testable import Hummingbird

/// OverlayCanvasRenderer 钉测（C-1 Task 2）：预览/导出共用绘制真源——归一化左上原点
/// → CG 左下原点翻转映射（纯函数）、活跃窗半开 `start ≤ t < end` 过滤、数组顺序 =
/// z 序（数组后者压前者）、无活跃元素 → nil、透明底。像素探针直接读 CGImage buffer
/// （premultipliedLast sRGB 8bpc：内存首行 = 图顶，(x, y) =（列, 自图顶行数））。
final class OverlayCanvasRendererTests: XCTestCase {
    /// 像素探针：读 RGBA 字节。填充走 opacity 1 → 预乘恒等，RGB 字节即 fillHex 原值。
    private struct RGBA: Equatable {
        let r: UInt8, g: UInt8, b: UInt8, a: UInt8
    }

    private func pixel(at x: Int, y: Int, in image: CGImage) -> RGBA {
        let data = image.dataProvider!.data! as Data
        let offset = y * image.bytesPerRow + x * 4
        return RGBA(r: data[offset], g: data[offset + 1],
                    b: data[offset + 2], a: data[offset + 3])
    }

    // MARK: - canvasRect（归一化 → CG 翻转映射）

    /// 归一化左上四分位 {0,0,0.5,0.5} → CG 上部（minY 在下半 = h/2）；宽高按归一化比例缩放。
    func testCanvasRectFlipsYOrigin() {
        let rect = OverlayCanvasRenderer.canvasRect(
            for: CGRect(x: 0, y: 0, width: 0.5, height: 0.5),
            canvasSize: CGSize(width: 100, height: 100))
        XCTAssertEqual(rect, CGRect(x: 0, y: 50, width: 50, height: 50),
                       "归一化左上四分位映射为 CG 上部四分位（minY == h/2）")

        // 右半映射钉测（与绘制探针同几何）：x ∈ [50, 100)、y 全幅
        let rightHalf = OverlayCanvasRenderer.canvasRect(
            for: CGRect(x: 0.5, y: 0, width: 0.5, height: 1),
            canvasSize: CGSize(width: 100, height: 100))
        XCTAssertEqual(rightHalf, CGRect(x: 50, y: 0, width: 50, height: 100))
    }

    // MARK: - cgImage（活跃窗 + 像素级填充 + 透明底）

    /// 右半元素 rect {0.5,0,0.5,1} [0,10]，t=5 → 像素 (75,50) 不透明且 RGB == fillHex
    /// 原值；左半 (25,50) 透明（透明底钉测）。
    func testRendererDrawsActiveElementAtNormalizedPosition() {
        let image = OverlayCanvasRenderer.cgImage(
            for: [EditOverlay(start: 0, end: 10,
                              rect: CGRect(x: 0.5, y: 0, width: 0.5, height: 1),
                              fillHex: "#FF3B30", opacity: 1)],
            at: 5, canvasSize: CGSize(width: 100, height: 100))
        XCTAssertNotNil(image, "有活跃元素 → 非空帧")
        XCTAssertEqual(pixel(at: 75, y: 50, in: image!), RGBA(r: 255, g: 59, b: 48, a: 255),
                       "右半像素 = #FF3B30 不透明")
        XCTAssertEqual(pixel(at: 25, y: 50, in: image!), RGBA(r: 0, g: 0, b: 0, a: 0),
                       "左半透明（预乘零 alpha → RGB 必零）")
    }

    /// 无活跃元素 → nil：空数组、窗外（t=11 > end=10）、end 端点（半开 [start, end)，
    /// t=10 不活跃——纯函数落点可精确断言）。
    func testRendererReturnsNilOutsideTimeWindow() {
        let overlay = EditOverlay(start: 0, end: 10,
                                  rect: CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
        XCTAssertNil(OverlayCanvasRenderer.cgImage(for: [], at: 5,
                                                   canvasSize: CGSize(width: 100, height: 100)),
                     "空数组 → nil")
        XCTAssertNil(OverlayCanvasRenderer.cgImage(for: [overlay], at: 11,
                                                   canvasSize: CGSize(width: 100, height: 100)),
                     "窗外 → nil")
        XCTAssertNil(OverlayCanvasRenderer.cgImage(for: [overlay], at: 10,
                                                   canvasSize: CGSize(width: 100, height: 100)),
                     "end 端点半开不活跃 → nil")
    }

    /// 数组顺序 = z 序：全幅红压底 + 中央蓝压顶 → 重叠中心像素 = 数组后者（蓝）色；
    /// 蓝元素未覆盖区仍是红（z 序非替换，是逐层覆盖）。
    func testRendererZOrderIsArrayOrder() {
        let image = OverlayCanvasRenderer.cgImage(
            for: [EditOverlay(start: 0, end: 10,
                              rect: CGRect(x: 0, y: 0, width: 1, height: 1),
                              fillHex: "#FF3B30", opacity: 1),
                  EditOverlay(start: 0, end: 10,
                              rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                              fillHex: "#007AFF", opacity: 1)],
            at: 5, canvasSize: CGSize(width: 100, height: 100))
        XCTAssertEqual(pixel(at: 50, y: 50, in: image!), RGBA(r: 0, g: 122, b: 255, a: 255),
                       "重叠中心 = 数组后者颜色")
        XCTAssertEqual(pixel(at: 5, y: 5, in: image!), RGBA(r: 255, g: 59, b: 48, a: 255),
                       "顶层元素未覆盖区仍是底层色")
    }

    // MARK: - C-2 文本绘制（CoreText）+ 入场淡入

    /// 全图墨像素扫描（单次读 buffer——`pixel(at:y:in:)` 每次调用拷贝整份 Data，
    /// 全图扫描直接走 dataProvider 一次读出）：返回 (列, 行, alpha)，行 = 自图顶行数。
    private func inkPixels(in image: CGImage) -> [(col: Int, row: Int, alpha: UInt8)] {
        let data = image.dataProvider!.data! as Data
        var result: [(col: Int, row: Int, alpha: UInt8)] = []
        for row in 0..<image.height {
            let rowBase = row * image.bytesPerRow
            for col in 0..<image.width {
                let alpha = data[rowBase + col * 4 + 3]
                if alpha > 0 { result.append((col, row, alpha)) }
            }
        }
        return result
    }

    /// rect {0.1,0.1,0.4,0.2}（画布 200×200 → CG 域：行 20..<60、列 20..<100）内
    /// fontSize 0.3 的 "字" → 全图非零 alpha 像素**全部**落在该域内（含上界行 20——
    /// 首行绘于 path 顶：左上原点语义 + 零额外翻转，误加翻转整块坠底即出域）且数量 > 0。
    func testTextDrawsGlyphPixelsInsideRectTopLeft() {
        let image = OverlayCanvasRenderer.cgImage(
            for: [EditOverlay(kind: .text, start: 0, end: 10,
                              rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2),
                              fillHex: "#FF3B30", opacity: 1,
                              text: "字", fontSize: 0.3)],
            at: 5, canvasSize: CGSize(width: 200, height: 200))
        XCTAssertNotNil(image, "文本元素活跃 → 非空帧")
        let ink = inkPixels(in: image!)
        XCTAssertGreaterThan(ink.count, 0, "glyph 必有非零像素")
        let outside = ink.filter {
            !(20..<60).contains($0.row) || !(20..<100).contains($0.col)
        }
        XCTAssertTrue(outside.isEmpty,
                      "非零像素必须全落 rect CG 域（行 20..<60、列 20..<100），出域样例 \(Array(outside.prefix(5)))")
    }

    /// 未知名字体（Review Focus 3）：CoreText 自动回退仍渲染——非零像素 > 0，不炸不跳。
    func testTextBogusFontNameStillRenders() {
        let image = OverlayCanvasRenderer.cgImage(
            for: [EditOverlay(kind: .text, start: 0, end: 10,
                              rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2),
                              fillHex: "#FF3B30", opacity: 1,
                              text: "字", fontName: "NoSuchFont-XYZ", fontSize: 0.3)],
            at: 5, canvasSize: CGSize(width: 200, height: 200))
        XCTAssertNotNil(image, "未知字体名回退不跳元素 → 非空帧")
        XCTAssertGreaterThan(inkPixels(in: image!).count, 0, "回退字体仍出墨")
    }

    /// 描边非空心（Review Focus 2）：白字 + 黑描边 strokeWidth 0.02 → 图内存在接近白
    /// （RGB ≥ 200）像素——kCTStrokeWidthAttributeName 负值 = 描边+填充同绘；空心
    /// 渲染只剩黑描边（黑预乘 RGB 恒 0），近白像素存在即证明填充未丢。文本/字体选
    /// Helvetica-Bold "H"（粗笔画钉定——排除细横画被 4pt 描边盖满的偶然零填充）。
    func testTextStrokeKeepsFillNotHollow() {
        let image = OverlayCanvasRenderer.cgImage(
            for: [EditOverlay(kind: .text, start: 0, end: 10,
                              rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2),
                              fillHex: "#FFFFFF", opacity: 1,
                              text: "H", fontName: "Helvetica-Bold",
                              fontSize: 0.3, strokeHex: "#000000", strokeWidth: 0.02)],
            at: 5, canvasSize: CGSize(width: 200, height: 200))
        XCTAssertNotNil(image, "描边文本元素 → 非空帧")
        let data = image!.dataProvider!.data! as Data
        var hasNearWhite = false
        var offset = 0
        while offset < data.count {
            if data[offset + 3] > 0, data[offset] >= 200,
               data[offset + 1] >= 200, data[offset + 2] >= 200 {
                hasNearWhite = true
                break
            }
            offset += 4
        }
        XCTAssertTrue(hasNearWhite, "描边+填充同绘非空心：必有近白填充像素")
    }

    /// 入场淡入（kind 无关单路径）：box 元素 entrance .fade opacity 1 → t = start + 0.25
    /// 探针 alpha ∈ [100, 155]（255×0.5=127.5 量化带）；t ≥ start + 0.5 → 255；
    /// entrance .none 同点位 → 255（乘数路径正确收敛）。
    func testEntranceFadeAlphaMidway() {
        func fadeBox(entrance: EditOverlay.Entrance) -> EditOverlay {
            EditOverlay(start: 0, end: 10,
                        rect: CGRect(x: 0.5, y: 0, width: 0.5, height: 1),
                        fillHex: "#FF3B30", opacity: 1, entrance: entrance)
        }
        let midway = OverlayCanvasRenderer.cgImage(
            for: [fadeBox(entrance: .fade)], at: 0.25,
            canvasSize: CGSize(width: 100, height: 100))
        let midAlpha = pixel(at: 75, y: 50, in: midway!).a
        XCTAssertTrue((100...155).contains(midAlpha),
                      "t = start + entranceDuration/2 → alpha 半程量化带 100…155，实际 \(midAlpha)")

        let finished = OverlayCanvasRenderer.cgImage(
            for: [fadeBox(entrance: .fade)], at: 0.5,
            canvasSize: CGSize(width: 100, height: 100))
        XCTAssertEqual(pixel(at: 75, y: 50, in: finished!).a, 255,
                       "t ≥ start + entranceDuration → 乘数收敛 1 → 全不透明")

        let noEntrance = OverlayCanvasRenderer.cgImage(
            for: [fadeBox(entrance: .none)], at: 0.25,
            canvasSize: CGSize(width: 100, height: 100))
        XCTAssertEqual(pixel(at: 75, y: 50, in: noEntrance!).a, 255,
                       "entrance .none 同点位无乘数 → 全不透明")
    }

    /// 入场淡入同样作用于文本元素：t = start + 0.1（乘数 0.2）→ 存在墨像素且全部
    /// alpha < 255（未乘淡入必有 255 满墨芯）、rect 外仍透明。
    func testEntranceFadeAppliesToText() {
        let image = OverlayCanvasRenderer.cgImage(
            for: [EditOverlay(kind: .text, start: 0, end: 10,
                              rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2),
                              fillHex: "#FF3B30", opacity: 1,
                              text: "字", fontSize: 0.3, entrance: .fade)],
            at: 0.1, canvasSize: CGSize(width: 200, height: 200))
        XCTAssertNotNil(image, "淡入中文本元素 → 非空帧")
        let ink = inkPixels(in: image!)
        XCTAssertFalse(ink.isEmpty, "淡入中仍有墨")
        XCTAssertTrue(ink.allSatisfy { $0.alpha < 255 },
                      "乘数 0.2 下不存在满墨像素（alpha 全 < 255）")
        let outside = ink.filter {
            !(20..<60).contains($0.row) || !(20..<100).contains($0.col)
        }
        XCTAssertTrue(outside.isEmpty, "rect 外仍透明")
    }

    /// 空文本元素 = 无活跃元素：帧 nil（渲染层跳过；模型不拒空文本，剪映允许占位）。
    func testEmptyTextSkipsElement() {
        XCTAssertNil(OverlayCanvasRenderer.cgImage(
            for: [EditOverlay(kind: .text, start: 0, end: 10,
                              rect: CGRect(x: 0.3, y: 0.42, width: 0.4, height: 0.16),
                              text: "")],
            at: 5, canvasSize: CGSize(width: 200, height: 200)),
            "空文本 → 剔除后无活跃元素 → nil")
    }
}
