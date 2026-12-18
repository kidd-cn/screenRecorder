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
}
