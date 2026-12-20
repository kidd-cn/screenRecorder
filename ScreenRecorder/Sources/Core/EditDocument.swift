import CoreGraphics
import Foundation

/// 剪辑片段（剪辑 v2 片段流·剪映同构）：时间线 = 有序 clip 拼接成的**成品轨**。
/// 波纹删除/接缝修剪/变速全部作用在 clips 上；原文件只读不动。
struct EditClip: Codable, Equatable {
    /// 源入点（源时间轴秒，钳 ≥ 0；定格段 = 冻结的源时刻）。
    var sourceStart: TimeInterval
    /// 源出点（> sourceStart；半开 [sourceStart, sourceEnd)；定格段 == sourceStart）。
    var sourceEnd: TimeInterval
    /// 播放速度（> 0；1 = 原速；显示时长 = (sourceEnd − sourceStart) / speed；定格段强制 1）。
    var speed: Double
    /// 定格时长（秒；非 nil = 定格段——冻结 sourceStart 处的源画面，音频静音）。
    var frozenDuration: TimeInterval?
    /// 倒放（源区间镜像播放：输出起点 ↔ sourceEnd；音频反转播放——E 批 Task 6 起出声）。
    var reversed: Bool
    /// 来源引用（多源拼接 Phase A-1）：nil = **隐式主源**（打开编辑器的那条录屏），
    /// 非 nil = `EditDocument.mediaSources` 池中条目 id。旧草稿无此键 → nil（零迁移）。
    var sourceID: String?

    init(sourceStart: TimeInterval, sourceEnd: TimeInterval, speed: Double = 1,
         frozenDuration: TimeInterval? = nil, reversed: Bool = false,
         sourceID: String? = nil) {
        self.sourceStart = sourceStart
        self.sourceEnd = sourceEnd
        self.speed = speed
        self.frozenDuration = frozenDuration
        self.reversed = reversed
        self.sourceID = sourceID
    }

    /// 显示时长（成品轨上的秒数；定格段 = frozenDuration）。
    var displayDuration: TimeInterval { frozenDuration ?? (sourceEnd - sourceStart) / speed }
}

/// EditClip 手写 Codable（旧草稿无 frozenDuration/reversed 键 → decodeIfPresent 兜底；
/// synthesized 对非可选 reversed 遇缺键直接抛 keyNotFound）。
extension EditClip {
    enum CodingKeys: String, CodingKey {
        case sourceStart, sourceEnd, speed, frozenDuration, reversed, sourceID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceStart = try container.decode(TimeInterval.self, forKey: .sourceStart)
        sourceEnd = try container.decode(TimeInterval.self, forKey: .sourceEnd)
        speed = try container.decodeIfPresent(Double.self, forKey: .speed) ?? 1
        frozenDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .frozenDuration)
        reversed = try container.decodeIfPresent(Bool.self, forKey: .reversed) ?? false
        sourceID = try container.decodeIfPresent(String.self, forKey: .sourceID)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceStart, forKey: .sourceStart)
        try container.encode(sourceEnd, forKey: .sourceEnd)
        try container.encode(speed, forKey: .speed)
        try container.encodeIfPresent(frozenDuration, forKey: .frozenDuration)
        try container.encode(reversed, forKey: .reversed)
        try container.encodeIfPresent(sourceID, forKey: .sourceID)
    }
}

/// 素材池条目（多源拼接 Phase A-1）：导入的本地视频（security-scoped bookmark 锚定，
/// 与配乐 `EditMusicTrack` 同模式）。池条目被片段引用（`EditClip.sourceID`）期间不可移除；
/// 主源（`sourceID == nil`）永不进池、永远可用。
struct EditMediaSource: Codable, Equatable {
    /// 稳定标识（UUID 字符串；片段通过它认领来源）。
    var id: String
    /// 用户选定文件的 security-scoped bookmark（沙盒访问凭证）。
    var bookmark: Data
    /// 展示名（文件名）。
    var name: String
}

/// 配乐轨（剪辑 v2 批次 4b）：导入的本地音频文件（security-scoped bookmark 锚定）+
/// 音量。渲染后与成片混音（循环铺满成片时长）。
struct EditMusicTrack: Codable, Equatable {
    /// 用户选定文件的 security-scoped bookmark（沙盒访问凭证）。
    var bookmark: Data
    /// 展示名（文件名）。
    var name: String
    /// 音量（0…1，默认 0.5——配乐盖过人声是常见事故）。
    var volume: Double
}

/// 画面变换（剪映 02.png 右侧「画面」面板复刻）：缩放/位置/旋转/圆角，作用于成片
/// 画布上的视频内容（content 变换，画布尺寸不变，余处填黑）。
struct EditTransform: Codable, Equatable {
    /// 缩放（1 = 100%；0.1…4）。
    var scale: Double = 1
    /// 垂直缩放（非等比缩放；nil = 等比跟随 scale；0.1…4）。
    var scaleY: Double?
    /// 水平偏移（画布宽度的比例；−2…2）。
    var offsetX: Double = 0
    /// 垂直偏移（画布高度的比例；−2…2；正 = 向上）。
    var offsetY: Double = 0
    /// 旋转角度（度；−180…180）。
    var rotationDegrees: Double = 0
    /// 圆角（min(宽,高) 的比例；0…0.5）。
    var cornerRadius: Double = 0
    /// 水平翻转（false = 原样）。
    var flipH: Bool = false

    static let identity = EditTransform()

    var isIdentity: Bool {
        abs(scale - 1) < 1e-4 && scaleY == nil && !flipH
            && abs(offsetX) < 1e-4 && abs(offsetY) < 1e-4
            && abs(rotationDegrees) < 1e-4 && abs(cornerRadius) < 1e-4
    }

    var validated: EditTransform {
        EditTransform(
            scale: min(max(scale, 0.1), 4),
            scaleY: scaleY.map { min(max($0, 0.1), 4) },
            // offset ±2（快赢批 Q3：±1 会让 alignTransform 的带符号 margin = (1−scale)/2
            // 在 scale 4 时 ±1.5 被钳饱和——贴边失败，400% 档可达）
            offsetX: min(max(offsetX, -2), 2),
            offsetY: min(max(offsetY, -2), 2),
            rotationDegrees: min(max(rotationDegrees, -180), 180),
            cornerRadius: min(max(cornerRadius, 0), 0.5),
            flipH: flipH)
    }
}

/// EditTransform 手写 Codable（旧草稿无 scaleY/flipH 键 → decodeIfPresent 兜底；
/// synthesized 解码遇缺键直接抛 keyNotFound）。
extension EditTransform {
    enum CodingKeys: String, CodingKey {
        case scale, scaleY, offsetX, offsetY, rotationDegrees, cornerRadius, flipH
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scale = try container.decodeIfPresent(Double.self, forKey: .scale) ?? 1
        scaleY = try container.decodeIfPresent(Double.self, forKey: .scaleY)
        offsetX = try container.decodeIfPresent(Double.self, forKey: .offsetX) ?? 0
        offsetY = try container.decodeIfPresent(Double.self, forKey: .offsetY) ?? 0
        rotationDegrees = try container.decodeIfPresent(Double.self, forKey: .rotationDegrees) ?? 0
        cornerRadius = try container.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? 0
        flipH = try container.decodeIfPresent(Bool.self, forKey: .flipH) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scale, forKey: .scale)
        try container.encodeIfPresent(scaleY, forKey: .scaleY)
        try container.encode(offsetX, forKey: .offsetX)
        try container.encode(offsetY, forKey: .offsetY)
        try container.encode(rotationDegrees, forKey: .rotationDegrees)
        try container.encode(cornerRadius, forKey: .cornerRadius)
        try container.encode(flipH, forKey: .flipH)
    }
}

/// 画面调整（剪映 02.png「调整」复刻）：亮度/对比度/饱和度，渲染用 CIColorControls。
struct EditAdjust: Codable, Equatable {
    var brightness: Double = 0   // −0.5…0.5
    var contrast: Double = 1     // 0.5…1.5
    var saturation: Double = 1   // 0…2

    static let identity = EditAdjust()

    var isIdentity: Bool {
        abs(brightness) < 1e-4 && abs(contrast - 1) < 1e-4 && abs(saturation - 1) < 1e-4
    }

    var validated: EditAdjust {
        EditAdjust(brightness: min(max(brightness, -0.5), 0.5),
                   contrast: min(max(contrast, 0.5), 1.5),
                   saturation: min(max(saturation, 0), 2))
    }
}

/// 混合模式（剪映 02.png「基础-混合」复刻，2026-11-22 批次）：作用于成片画布上的
/// 视频内容与黑底画布的合成方式。渲染接线：applyingFrameTransform 尾部 blend 分派
///（Task 6）；rawValue 直落草稿 JSON。
enum EditBlendMode: String, Codable, CaseIterable {
    case normal, screen, multiply, overlay, darken, lighten

    /// 中文显示名（混合菜单）。
    var label: String {
        switch self {
        case .normal: return "正常"
        case .screen: return "滤色"
        case .multiply: return "正片叠底"
        case .overlay: return "叠加"
        case .darken: return "变暗"
        case .lighten: return "变亮"
        }
    }
}

/// 配音槽（剪映 02.png「音频-配音」复刻，2026-11-22 批次）：单槽 = 一条配音文件 + 音量 +
/// 成品时间轴上的起点（Task 11 Ruling L：录制跟随播放头——第 30 秒起录的旁白出现在成品第 30 秒），
/// 渲染后与成片混音。音量钳制归模型层闸（本结构不钳）；起点负值/非有限值钳 0。
/// 已知限制（Ruling M，本批不处理）：录完之后再删减/插入/拖拽接缝，配音**不跟随时间线平移**
///（关键帧会、配音不会），可能错位需重录——配音是「成品时间轴锚点 + 一段完整录音」，不是音轨片段。
struct EditVoiceover: Equatable {
    /// 配音文件名（与成片同目录；渲染时按名寻址）。
    var fileName: String
    /// 音量（0…1；默认 1 = 原样）。
    var volume: Double
    /// 起点在**成品时间轴**上的位置（秒，默认 0 = 片头；混音从该处起插）。
    var startOutputTime: TimeInterval

    init(fileName: String, volume: Double = 1, startOutputTime: TimeInterval = 0) {
        self.fileName = fileName
        self.volume = volume
        self.startOutputTime = Self.clampedStart(startOutputTime)
    }

    /// 起点钳制（纯函数；init 与解码共用）：负值 / NaN / ∞ → 0。
    static func clampedStart(_ time: TimeInterval) -> TimeInterval {
        time.isFinite && time > 0 ? time : 0
    }
}

/// EditVoiceover 手写 Codable（Task 11：旧草稿无 startOutputTime 键 → decodeIfPresent 兜底为 0；
/// synthesized 对非可选字段遇缺键直接抛 keyNotFound。encode 恒写该键；与 EditTransform 同款做法）。
extension EditVoiceover: Codable {
    enum CodingKeys: String, CodingKey {
        case fileName, volume, startOutputTime
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fileName = try container.decode(String.self, forKey: .fileName)
        volume = try container.decodeIfPresent(Double.self, forKey: .volume) ?? 1
        startOutputTime = Self.clampedStart(
            try container.decodeIfPresent(TimeInterval.self, forKey: .startOutputTime) ?? 0)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fileName, forKey: .fileName)
        try container.encode(volume, forKey: .volume)
        try container.encode(startOutputTime, forKey: .startOutputTime)
    }
}

/// 片段间转场（剪辑 v2 批次 4c-2）：挂在**接缝**上（clips[i-1] 与 clips[i] 之间，
/// 键 = i ∈ 1..<clips.count）。转场窗口 [boundary − d/2, boundary + d/2) 占用两侧
/// 各半——成片总时长不变（占用两侧素材的头尾）。v1 两种：黑场 / 交叉溶解。
struct EditTransition: Codable, Equatable {
    enum Kind: String, Codable {
        case black
        case crossfade
    }

    var kind: Kind
    var duration: TimeInterval

    init(kind: Kind, duration: TimeInterval = 1.0) {
        self.kind = kind
        self.duration = min(max(duration, Self.durationRange.lowerBound),
                            Self.durationRange.upperBound)
    }

    /// 合法时长区间（秒；剪映档位同量级）。
    static let durationRange: ClosedRange<TimeInterval> = 0.2...2.0
}

/// 覆盖轨叠层元素（C-1 基建，剪映「贴纸/文本」同构）：画布上的叠加元素，自带
/// **成品时间轴**区间 [start, end)（半开）与画布归一化 rect（左上原点 0…1）。
/// kind：box（C-1）/ text（C-2 文本叠层——内容/字体/字号/描边/入场七要素），
/// 后续字幕/贴纸/马赛克再扩 case；后续 kind 扩字段的解码兜默认沿用同款
/// decodeIfPresent 纪律。
/// 已知限制（本批有意）：波纹编辑（删除/插入/裁剪/接缝移动）暂不**平移**叠层时间轴
/// ——validate 钳到新成品时长兜底；内容级重映射（关键帧走 reanchoredKeyframes 的同款
/// 口径）归后续任务。
struct EditOverlay: Codable, Equatable, Identifiable {
    /// 元素种类（未知字符串解码即抛错——元素级跳过由 `EditDocument` 解码侧负责，不弃整稿）。
    enum Kind: String, Codable {
        case box
        case text
    }

    /// 入场动画种类（C-2：none = 无、fade = 淡入；渲染层按 `entranceDuration`
    /// 对元素 alpha 插值，kind 无关单路径）。
    enum Entrance: String, Codable {
        case none
        case fade
    }

    /// 稳定标识（UUID 字符串；validate 不改写——元素身份）。
    var id: String
    /// 元素种类。
    var kind: Kind
    /// 成品时间轴起点（秒；validate 钳 [0, duration]）。
    var start: TimeInterval
    /// 成品时间轴终点（半开 [start, end)；validate 钳 [0, duration]）。
    var end: TimeInterval
    /// 画布归一化 rect（左上原点，0…1；validate 逐分量钳 0…1）。
    var rect: CGRect
    /// 填充色（#RRGGBB）。
    var fillHex: String
    /// 不透明度（0…1；validate 钳制）。
    var opacity: Double
    /// 文本内容（kind == .text；空串 = 渲染层跳过该元素——模型不拒空文本，剪映允许
    /// 空文本占位）。
    var text: String = ""
    /// 字体名（PostScript 名；"system" = 系统字体；草稿携带本机未知名 → 渲染层
    /// CoreText 自动回退兜底，不炸不跳）。
    var fontName: String = "system"
    /// 归一化字号（**占画布高比例** 0…1，随分辨率缩放；validate 钳 0…1）。
    var fontSize: Double = EditOverlay.defaultFontSize
    /// 描边色（#RRGGBB；空串 = 无描边）。
    var strokeHex: String = ""
    /// 归一化描边宽（**占画布高比例** 0…1；0 = 无描边；validate 钳 0…1）。
    var strokeWidth: Double = 0
    /// 入场动画（默认无）。
    var entrance: Entrance = .none

    init(id: String = UUID().uuidString, kind: Kind = .box,
         start: TimeInterval, end: TimeInterval, rect: CGRect,
         fillHex: String = "#FF3B30", opacity: Double = 0.5,
         text: String = "", fontName: String = "system",
         fontSize: Double = EditOverlay.defaultFontSize,
         strokeHex: String = "", strokeWidth: Double = 0,
         entrance: Entrance = .none) {
        self.id = id
        self.kind = kind
        self.start = start
        self.end = end
        self.rect = rect
        self.fillHex = fillHex
        self.opacity = opacity
        self.text = text
        self.fontName = fontName
        self.fontSize = fontSize
        self.strokeHex = strokeHex
        self.strokeWidth = strokeWidth
        self.entrance = entrance
    }

    /// 最短显示时长（秒；validate 硬约束——钳后跨度不足的元素丢弃，
    /// 与 `EditDocument.minimumClipSourceDuration` 同量级口径）。
    static let minimumDuration: TimeInterval = 0.05

    /// 默认归一化字号（占画布高比例；随分辨率缩放）。
    static let defaultFontSize: Double = 0.08
    /// 默认文本 rect（画布中央带；左上原点归一化）。
    static let defaultTextRect = CGRect(x: 0.3, y: 0.42, width: 0.4, height: 0.16)
    /// 文本默认显示窗长（秒；创建便捷入口钳进成品轴用）。
    static let defaultWindowDuration: TimeInterval = 3
    /// 入场动画时长（秒；剪映同款起步语义，本批固定不可调）。
    static let entranceDuration: TimeInterval = 0.5

    /// 校验 + 规整（纯函数；`EditDocument.validate` 尾部收口）：非有限值（时间/rect/
    /// opacity/fontSize/strokeWidth 任一）整元素丢弃（延续关键帧口径——钳制救不了
    /// NaN）；时间钳 [0, duration]（duration 非有限/非正按 0 处理）、rect 分量逐个钳
    /// 0…1、opacity/fontSize/strokeWidth 钳 0…1；钳后 width/height ≤ 0 或跨度 <
    /// 最短时长 → 丢弃；text 内容**不约束**（空文本合法——渲染层跳过）；**重复 id
    /// 保留先者**；id 不改写。
    /// ⚠️ width/height 判定必须走 `rect.size`（**原值**）——`rect.width/height` 是
    /// 标准化访问器（负尺寸取绝对值），负宽/高会被误判成合法正值。
    static func validate(_ overlays: [EditOverlay], duration: TimeInterval) -> [EditOverlay] {
        let clampedDuration = duration.isFinite && duration > 0 ? duration : 0
        var result: [EditOverlay] = []
        var seenIDs: Set<String> = []
        for var overlay in overlays {
            guard overlay.start.isFinite, overlay.end.isFinite, overlay.opacity.isFinite,
                  overlay.fontSize.isFinite, overlay.strokeWidth.isFinite,
                  overlay.rect.origin.x.isFinite, overlay.rect.origin.y.isFinite,
                  overlay.rect.size.width.isFinite, overlay.rect.size.height.isFinite else { continue }
            overlay.start = min(max(overlay.start, 0), clampedDuration)
            overlay.end = min(max(overlay.end, 0), clampedDuration)
            guard overlay.end - overlay.start >= Self.minimumDuration else { continue }
            overlay.rect = CGRect(
                x: min(max(overlay.rect.origin.x, 0), 1),
                y: min(max(overlay.rect.origin.y, 0), 1),
                width: min(max(overlay.rect.size.width, 0), 1),
                height: min(max(overlay.rect.size.height, 0), 1))
            guard overlay.rect.size.width > 0, overlay.rect.size.height > 0 else { continue }
            overlay.opacity = min(max(overlay.opacity, 0), 1)
            overlay.fontSize = min(max(overlay.fontSize, 0), 1)
            overlay.strokeWidth = min(max(overlay.strokeWidth, 0), 1)
            guard seenIDs.insert(overlay.id).inserted else { continue } // 重复 id 保留先者
            result.append(overlay)
        }
        return result
    }
}

/// EditOverlay 手写 Codable（兜默认同 EditClip 纪律）：id/kind/fillHex/opacity 与文本
/// 六键（text/fontName/fontSize/strokeHex/strokeWidth/entrance）缺键兜 init 缺省值
/// ——旧 box 草稿解码后新字段全默认（box 渲染路径逐位不变的前提）；start/end/rect
/// 缺键或类型不符抛错——元素级失败由 `EditDocument` 解码侧逐项跳过（未知 kind 同理
/// 让 init(from:) 抛错，synthesized 对非可选遇缺键直接抛 keyNotFound）。encode 六键
/// 无条件写出（box 元素也带——解码端兜默认，无害）。
extension EditOverlay {
    enum CodingKeys: String, CodingKey {
        case id, kind, start, end, rect, fillHex, opacity
        case text, fontName, fontSize, strokeHex, strokeWidth, entrance
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .box
        start = try container.decode(TimeInterval.self, forKey: .start)
        end = try container.decode(TimeInterval.self, forKey: .end)
        rect = try container.decode(CGRect.self, forKey: .rect)
        fillHex = try container.decodeIfPresent(String.self, forKey: .fillHex) ?? "#FF3B30"
        opacity = try container.decodeIfPresent(Double.self, forKey: .opacity) ?? 0.5
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        fontName = try container.decodeIfPresent(String.self, forKey: .fontName) ?? "system"
        fontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize)
            ?? EditOverlay.defaultFontSize
        strokeHex = try container.decodeIfPresent(String.self, forKey: .strokeHex) ?? ""
        strokeWidth = try container.decodeIfPresent(Double.self, forKey: .strokeWidth) ?? 0
        entrance = try container.decodeIfPresent(Entrance.self, forKey: .entrance) ?? .none
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(start, forKey: .start)
        try container.encode(end, forKey: .end)
        try container.encode(rect, forKey: .rect)
        try container.encode(fillHex, forKey: .fillHex)
        try container.encode(opacity, forKey: .opacity)
        try container.encode(text, forKey: .text)
        try container.encode(fontName, forKey: .fontName)
        try container.encode(fontSize, forKey: .fontSize)
        try container.encode(strokeHex, forKey: .strokeHex)
        try container.encode(strokeWidth, forKey: .strokeWidth)
        try container.encode(entrance, forKey: .entrance)
    }
}

/// 通用 JSON 值消费面（fileprivate；仅 `EditDocument.init(from:)` 丢弃坏叠层元素时推进
/// unkeyed 容器下标用）：任何 JSON 形态（null/布尔/数/字符串/数组/对象）都解码成功。
/// 本 toolchain 的 unkeyed 容器在 decode 失败时**不推进**下标（经验实证），跳元素必须
/// 显式消费，否则死循环。
private struct OverlaySkipValue: Decodable {
    private enum ObjectKeys: String, CodingKey { case ignored }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer() {
            if single.decodeNil() { return } // null（decodeNil 对非空返回 false，不抛）
            if (try? single.decode(Bool.self)) != nil { return }
            if (try? single.decode(Double.self)) != nil { return }
            if (try? single.decode(String.self)) != nil { return }
        }
        if (try? decoder.unkeyedContainer()) != nil { return }
        if (try? decoder.container(keyedBy: ObjectKeys.self)) != nil { return }
        throw DecodingError.dataCorrupted(DecodingError.Context(
            codingPath: decoder.codingPath, debugDescription: "无法消费的 JSON 元素"))
    }
}

/// 关键帧（02.png 复刻批次 A 泛化；剪辑 v2 批次 4c-2 起点）：**成品时间轴**上锚定的
/// 多属性点。各属性独立插值：相邻设值帧线性、首帧前取首帧值、末帧后取末帧值；某属性
/// 无任何帧 → nil（volume nil 时回退自动首尾 0.5s 淡入淡出，4c-1）。nil = 该帧不含
/// 此属性（不参与该属性的钳制与插值）。
struct EditKeyframe: Codable, Equatable {
    /// 关键帧属性种类（`value(of:atOutputTime:keyframes:)` / `clamp(_:for:)` 寻址用）。
    enum Property: CaseIterable {
        case volume, scale, scaleY, offsetX, offsetY, rotationDegrees, cornerRadius
    }

    /// 输出时间（成品时间轴秒，≥ 0）。
    var outputTime: TimeInterval
    /// 原声音量 0…1（nil = 非音量帧）。
    var volume: Double?
    /// 缩放 0.1…4（1 = 100%）。
    var scale: Double?
    /// 垂直缩放 0.1…4（非等比缩放）。
    var scaleY: Double?
    /// 水平偏移（画布宽度比例，−2…2）。
    var offsetX: Double?
    /// 垂直偏移（画布高度比例，−2…2）。
    var offsetY: Double?
    /// 旋转角度（度，−180…180）。
    var rotationDegrees: Double?
    /// 圆角（min(宽,高) 比例，0…0.5）。
    var cornerRadius: Double?

    /// 成员逐一构造（既有 `EditKeyframe(outputTime:volume:)` 调用点原样兼容；
    /// 未指定属性 = nil）。
    init(outputTime: TimeInterval, volume: Double? = nil, scale: Double? = nil,
         scaleY: Double? = nil, offsetX: Double? = nil, offsetY: Double? = nil,
         rotationDegrees: Double? = nil, cornerRadius: Double? = nil) {
        self.outputTime = outputTime
        self.volume = volume
        self.scale = scale
        self.scaleY = scaleY
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.rotationDegrees = rotationDegrees
        self.cornerRadius = cornerRadius
    }

    /// 该帧上的属性值（nil = 未设）。
    func value(of property: Property) -> Double? {
        switch property {
        case .volume: return volume
        case .scale: return scale
        case .scaleY: return scaleY
        case .offsetX: return offsetX
        case .offsetY: return offsetY
        case .rotationDegrees: return rotationDegrees
        case .cornerRadius: return cornerRadius
        }
    }

    private mutating func setValue(_ newValue: Double?, for property: Property) {
        switch property {
        case .volume: volume = newValue
        case .scale: scale = newValue
        case .scaleY: scaleY = newValue
        case .offsetX: offsetX = newValue
        case .offsetY: offsetY = newValue
        case .rotationDegrees: rotationDegrees = newValue
        case .cornerRadius: cornerRadius = newValue
        }
    }

    /// 单属性钳制（validate 用；区间与 EditTransform.validated 同口径——offset ±2 同
    /// 快赢批 Q3）。
    static func clamp(_ value: Double, for property: Property) -> Double {
        switch property {
        case .volume: return min(max(value, 0), 1)
        case .scale, .scaleY: return min(max(value, 0.1), 4)
        case .offsetX, .offsetY: return min(max(value, -2), 2)
        case .rotationDegrees: return min(max(value, -180), 180)
        case .cornerRadius: return min(max(value, 0), 0.5)
        }
    }

    /// 关键帧集校验 + 规整：时间有限非负、逐属性钳制（volume 0…1 / scale、scaleY
    /// 0.1…4 / offset ±2 / rotation ±180 / corner 0…0.5；已设属性任一非有限 → 整帧
    /// 丢弃，延续音量口径）、**至少一属性非 nil 否则丢帧**、**先排序后去重**（1e-6 内
    /// 保留先者——去重若在排序前执行，无序输入会把更早时间误判为重复而丢弃）。
    static func validate(_ keyframes: [EditKeyframe]) -> [EditKeyframe] {
        var cleaned: [EditKeyframe] = []
        for var keyframe in keyframes {
            guard keyframe.outputTime.isFinite, keyframe.outputTime >= 0 else { continue }
            var kept = false
            for property in Property.allCases {
                guard let raw = keyframe.value(of: property) else { continue }
                guard raw.isFinite else { kept = false; break }
                keyframe.setValue(clamp(raw, for: property), for: property)
                kept = true
            }
            guard kept else { continue } // 全 nil（或含非有限值）→ 丢帧
            cleaned.append(keyframe)
        }
        let sorted = cleaned.sorted { $0.outputTime < $1.outputTime }
        var result: [EditKeyframe] = []
        for keyframe in sorted {
            if let previous = result.last, keyframe.outputTime - previous.outputTime < 1e-6 {
                continue // 去重保留先者
            }
            result.append(keyframe)
        }
        return result
    }

    /// 音量插值（4c-2 口径保留；sourceGain / renderPitchPreservedAudio 调用方不动）。
    static func volume(atOutputTime t: TimeInterval, keyframes: [EditKeyframe]) -> Double? {
        value(of: .volume, atOutputTime: t, keyframes: keyframes)
    }

    /// 属性插值（纯函数；音量插值算法按属性泛化）：仅**设有该属性**的帧参与（缺属性
    /// 帧不参与该属性插值）。帧间线性；首帧前 = 首个设值帧；末帧后 = 末个设值帧；
    /// 空集 / 无该属性帧 → nil。
    static func value(of property: Property, atOutputTime t: TimeInterval,
                      keyframes: [EditKeyframe]) -> Double? {
        let frames = keyframes.compactMap { keyframe -> (time: TimeInterval, value: Double)? in
            keyframe.value(of: property).map { (time: keyframe.outputTime, value: $0) }
        }
        guard let first = frames.first else { return nil }
        if t <= first.time { return first.value }
        guard let last = frames.last else { return nil }
        if t >= last.time { return last.value }
        for (previous, next) in zip(frames, frames.dropFirst())
        where t >= previous.time && t <= next.time {
            let span = next.time - previous.time
            guard span > 1e-9 else { return next.value }
            let progress = (t - previous.time) / span
            return previous.value + (next.value - previous.value) * progress
        }
        return last.value
    }
}

/// 一个片段在合成时间线上的落位（多源拼接 Phase A-1：供 A-2 构造 AVMutableComposition
/// 的**时序计划**；纯数据、无 AVFoundation 依赖）。成品时间 = 合成时间（单一真源）。
struct CompositionPlacement: Equatable {
    /// 片段在 `EditDocument.clips` 中的下标（作者顺序）。
    let clipIndex: Int
    /// 来源引用（nil = 隐式主源）。
    let sourceID: String?
    /// 合成时间轴起点（秒；Σ 前面片段的显示时长）。
    let outputStart: TimeInterval
    /// 合成时间轴占长（秒；== 片段 `displayDuration`；定格段 = frozenDuration）。
    let outputDuration: TimeInterval
    /// 源入点（源时间轴秒）。
    let sourceStart: TimeInterval
    /// 源出点（源时间轴秒；定格段 == sourceStart）。
    let sourceEnd: TimeInterval
    /// 播放速度（合成插入时按 `scaleTimeRange` 重定时间戳）。
    let speed: Double
    /// 定格段（A-2 以离线静帧辅助片段插入）。
    let isFrozen: Bool
    /// 倒放段（A-2 以离线逆序辅助片段插入）。
    let isReversed: Bool
}

/// 剪辑文档（剪辑 v2 片段流 EDL，2026-11-21 剪映对齐批次 4a；4b 增原声/配乐音轨字段；4c-2 增音量关键帧）：
/// 源成片 + 有序片段 + 缩放段（zoom 段恒定义在**源时间轴**——渲染逐源帧查找不变）。
/// **坐标系钉定**：
/// 时间线 UI 与播放头都在**成品时间轴**；源↔成品双向映射（含速度折算）是唯一真源
///（`sourceTime(forOutputTime:)` / `outputTime(forSourceTime:)`）。草稿落
/// `<成片>.zoomdraft.json`（v1 剪除段草稿加载时自动迁移为 clips）。
/// 多源拼接 Phase A-1：媒体池 `mediaSources` + 片段 `sourceID`（nil = 隐式主源）。
struct EditDocument: Codable, Equatable {
    /// 有序片段（validate 后：保留作者顺序、无重叠、源长 ≥ 最短约束、速度合法）。
    var clips: [EditClip]
    /// 媒体池（多源拼接 Phase A-1）：片段经 `sourceID` 认领池中来源；空 = 单源旧文档。
    var mediaSources: [EditMediaSource]
    /// 缩放段（源时间轴；validate 同 ZoomSegment）。
    var zoomSegments: [ZoomSegment]
    /// 原声（源成片自带音轨）音量 0…1（1 = 原样；批次 4b）。
    var sourceVolume: Double
    /// 配乐轨（nil = 未导入；批次 4b）。
    var backgroundMusic: EditMusicTrack?
    /// 音量关键帧（成品时间轴；空 = 自动首尾淡入淡出；批次 4c-2）。
    var keyframes: [EditKeyframe]
    /// 接缝转场（键 = 接缝下标 = 该接缝右侧 clip 的下标；批次 4c-2）。
    var transitions: [Int: EditTransition]
    /// 画面变换（缩放/位置/旋转/圆角；剪映 02.png 画面面板）。
    var transform: EditTransform
    /// 画面调整（亮度/对比度/饱和度；剪映 02.png 调整面板）。
    var adjust: EditAdjust
    /// 混合模式（normal = 原样；剪映 02.png 混合；渲染接线 Task 6）。
    var blendMode: EditBlendMode = .normal
    /// 配音槽（nil = 未配音；渲染混音后续任务；音量钳制归模型层闸）。
    var voiceover: EditVoiceover?
    /// 覆盖轨叠层元素（C-1 基建；画布叠加 box 起步，C-2 起增 kind——详见 `EditOverlay`）。
    /// validate 收口在 `EditDocument.validate` 尾部（钳到成品时长内；init 不验——装载/
    /// 统一闸路径各过一道）。
    var overlays: [EditOverlay] = []

    static let empty = EditDocument(clips: [], zoomSegments: [])

    /// 手写 Codable（旧版草稿缺字段 → 默认值 decodeIfPresent）。
    enum CodingKeys: String, CodingKey {
        case clips, zoomSegments, sourceVolume, backgroundMusic, keyframes, transitions,
             transform, adjust, blendMode, voiceover, mediaSources, overlays
    }

    init(clips: [EditClip], zoomSegments: [ZoomSegment],
         sourceVolume: Double = 1, backgroundMusic: EditMusicTrack? = nil,
         keyframes: [EditKeyframe] = [], transitions: [Int: EditTransition] = [:],
         transform: EditTransform = .identity, adjust: EditAdjust = .identity,
         blendMode: EditBlendMode = .normal, voiceover: EditVoiceover? = nil,
         overlays: [EditOverlay] = [], mediaSources: [EditMediaSource] = []) {
        self.clips = clips
        self.zoomSegments = zoomSegments
        self.sourceVolume = sourceVolume
        self.backgroundMusic = backgroundMusic
        self.keyframes = EditKeyframe.validate(keyframes)
        self.transitions = transitions
        self.transform = transform.validated
        self.adjust = adjust.validated
        self.blendMode = blendMode
        self.voiceover = voiceover
        self.overlays = overlays
        self.mediaSources = mediaSources
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clips = try container.decodeIfPresent([EditClip].self, forKey: .clips) ?? []
        mediaSources = try container.decodeIfPresent(
            [EditMediaSource].self, forKey: .mediaSources) ?? []
        zoomSegments = try container.decodeIfPresent([ZoomSegment].self, forKey: .zoomSegments) ?? []
        sourceVolume = try container.decodeIfPresent(Double.self, forKey: .sourceVolume) ?? 1
        backgroundMusic = try container.decodeIfPresent(EditMusicTrack.self, forKey: .backgroundMusic)
        keyframes = EditKeyframe.validate(
            try container.decodeIfPresent([EditKeyframe].self, forKey: .keyframes) ?? [])
        // Int 键字典走 [String: EditTransition] 落地（JSON 对象形态更稳）
        let decodedTransitions = try container.decodeIfPresent(
            [String: EditTransition].self, forKey: .transitions) ?? [:]
        var parsed: [Int: EditTransition] = [:]
        for (key, value) in decodedTransitions {
            if let index = Int(key) { parsed[index] = value }
        }
        transitions = parsed
        transform = (try container.decodeIfPresent(EditTransform.self, forKey: .transform)
                     ?? .identity).validated
        adjust = (try container.decodeIfPresent(EditAdjust.self, forKey: .adjust)
                  ?? .identity).validated
        blendMode = try container.decodeIfPresent(EditBlendMode.self, forKey: .blendMode) ?? .normal
        voiceover = try container.decodeIfPresent(EditVoiceover.self, forKey: .voiceover)
        // 覆盖轨：未知 kind / 坏元素逐项跳过（前向兼容——新版草稿在旧版 App 打开不弃稿、
        // 不整文档拒读）。unkeyed 容器在 decode 失败时不推进下标（经验实证），失败元素
        // 以通用 JSON 值显式消费推进；非推进兜底 break 防死循环。缺键/载荷非数组 → 空。
        if var array = try? container.nestedUnkeyedContainer(forKey: .overlays) {
            var decodedOverlays: [EditOverlay] = []
            while !array.isAtEnd {
                let before = array.currentIndex
                if let overlay = try? array.decode(EditOverlay.self) {
                    decodedOverlays.append(overlay)
                } else if (try? array.decode(OverlaySkipValue.self)) == nil {
                    break // 连通用 JSON 值都消费失败（容器损坏）→ 终止，保留已解码部分
                }
                if array.currentIndex == before { break } // 双保险：未推进即终止
            }
            overlays = decodedOverlays
        } else {
            overlays = []
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(clips, forKey: .clips)
        try container.encode(mediaSources, forKey: .mediaSources)
        try container.encode(zoomSegments, forKey: .zoomSegments)
        try container.encode(sourceVolume, forKey: .sourceVolume)
        try container.encodeIfPresent(backgroundMusic, forKey: .backgroundMusic)
        try container.encode(keyframes, forKey: .keyframes)
        let stringKeys = Dictionary(uniqueKeysWithValues: transitions.map { (String($0.key), $0.value) })
        try container.encode(stringKeys, forKey: .transitions)
        try container.encode(transform, forKey: .transform)
        try container.encode(adjust, forKey: .adjust)
        try container.encode(blendMode, forKey: .blendMode)
        try container.encodeIfPresent(voiceover, forKey: .voiceover)
        try container.encode(overlays, forKey: .overlays)
    }

    /// 最短片段源长（秒；validate 硬约束——交互闸另设更宽裕的手感下限）。
    static let minimumClipSourceDuration: TimeInterval = 0.05
    /// 速度合法区间（钳制用；UI 档位子集）。
    static let speedRange: ClosedRange<Double> = 0.25...4

    /// 初始文档：单 clip 全程原速（新建编辑的起点）。
    static func initial(duration: TimeInterval, keyframes: [EditKeyframe] = []) -> EditDocument {
        guard duration.isFinite, duration > 0 else { return empty }
        return EditDocument(clips: [EditClip(sourceStart: 0, sourceEnd: duration)], zoomSegments: [],
                            keyframes: keyframes)
    }

    /// 校验 + 规整：clips 非法丢弃/钳制/去重叠保留先者——**保留作者顺序**（时间线顺序 =
    /// 数组顺序，不按 sourceStart 排序：v2 编辑器的分割/波纹删除/插入/接缝移动/裁剪本就
    /// 保序，而排序会把倒放片段分割后的两半对调——前半的源区间是 [切点, sourceEnd)、后半
    /// 是 [sourceStart, 切点)，排序即对调，画面在接缝处跳变；Task 10a）；zoom 段过既有闸。
    /// 定格段豁免源长下限闸（源区间退化），改验 frozenDuration 有限 ≥ 最短约束
    ///（否则整段丢弃）、强制 speed = 1；倒放段源长闸照旧。
    /// 多源（Phase A-1）：**引用悬空 sourceID 的片段先丢弃**（mediaSources 中无该 id；
    /// 主源 nil 永不悬空），再做源长/重叠/转场过滤；重叠仅在**同一来源**内判定
    ///（不同来源各自从源 0 起，源区间重叠是正常的——跨源拼接的核心前提）。
    static func validate(_ document: EditDocument) -> EditDocument {
        let poolIDs = Set(document.mediaSources.map(\.id))
        var clips: [EditClip] = []
        for var clip in document.clips {
            // 悬空引用先丢（先于源长/重叠/转场闸）：池中不存在该 id = 素材已不可达。
            if let sourceID = clip.sourceID, !poolIDs.contains(sourceID) { continue }
            guard clip.sourceStart.isFinite, clip.sourceEnd.isFinite, clip.speed.isFinite else { continue }
            clip.sourceStart = max(0, clip.sourceStart)
            if let frozen = clip.frozenDuration {
                guard frozen.isFinite, frozen >= Self.minimumClipSourceDuration else { continue }
                clip.speed = 1
                clip.sourceEnd = clip.sourceStart // 归一退化区间（防御手改草稿 frozen+非退化与 sourceOwner 口径矛盾）
            } else {
                clip.speed = min(max(clip.speed, Self.speedRange.lowerBound), Self.speedRange.upperBound)
                guard clip.sourceEnd - clip.sourceStart >= Self.minimumClipSourceDuration else { continue }
            }
            // 同源重叠判定已退役（2026-12-20 媒体池平权）：剪映允许同一素材在时间线出现
            // 任意次（每次独立读源）——合成预览/导出逐 placement 独立 reader 支撑重叠源
            // 区间；拖放插入/重复插入不再静默丢弃既有片段（数据丢失隐患实证）。片段按
            // **作者顺序**保序即铺排真源，源区间是否重叠不再是合法性口径。
            clips.append(clip)
        }
        // 转场过滤：接缝下标须 ∈ 1..<clips.count（首缝之前/末缝之后无转场）；时长钳制。
        // 与定格/倒放段相邻的接缝不挂转场（Task 7 评审裁定）：合成帧经独立 generator
        // 取帧写入，不参与黑场/溶解的窗口合成——窗口若与合成段重叠会产出错误帧（黑场
        // 硬切出黑、溶解后半段丢失）。渲染侧不补合成，在 validate 收口丢弃该 seam 的
        // 转场（UI 尚未开放定格/倒放按钮，零迁移成本；日后让定格段参与转场再单独立项）。
        var transitions: [Int: EditTransition] = [:]
        for (seam, transition) in document.transitions
        where seam >= 1 && seam < clips.count && !Self.isSeamAdjacentToSynthesized(seam, clips: clips) {
            transitions[seam] = EditTransition(kind: transition.kind, duration: transition.duration)
        }
        var validated = EditDocument(clips: clips, zoomSegments: ZoomSegment.validate(document.zoomSegments),
                                     sourceVolume: document.sourceVolume, backgroundMusic: document.backgroundMusic,
                                     keyframes: document.keyframes, transitions: transitions,
                                     transform: document.transform.validated, adjust: document.adjust.validated,
                                     blendMode: document.blendMode, voiceover: document.voiceover,
                                     mediaSources: document.mediaSources)
        // 覆盖轨收口（C-1）：钳到**验证后**成品时长内——clips 过闸后可能缩短（无效段
        // 丢弃），以 document.outputDuration（验证前）钳制会让越界叠层悬在成片之外；
        // 退化 / 重复 id 元素一并丢弃。波纹不平移叠层（已知限制，见 EditOverlay 注）。
        validated.overlays = EditOverlay.validate(document.overlays, duration: validated.outputDuration)
        return validated
    }

    /// 接缝 seam 是否与定格/倒放段相邻（seam 左侧 clips[seam−1] 或右侧 clips[seam] 任一为
    /// frozen/reversed → true；越界 seam → false，由调用方的界检查丢弃）。validate 转场
    /// 过滤用（Task 7 评审裁定：合成帧不参与转场合成，相邻接缝不挂转场）。纯函数。
    static func isSeamAdjacentToSynthesized(_ seam: Int, clips: [EditClip]) -> Bool {
        func isSynthesized(_ index: Int) -> Bool {
            guard clips.indices.contains(index) else { return false }
            return clips[index].frozenDuration != nil || clips[index].reversed
        }
        return isSynthesized(seam - 1) || isSynthesized(seam)
    }

    // MARK: 多源拼接（Phase A-1：媒体池 + 文档级纯函数；A-2 渲染消费）

    /// 合成时间线时序计划（纯函数，无 AVFoundation）：按 clips **作者顺序**逐段累加
    /// `displayDuration` 求合成落位；与 `outputDuration` 同一真源，故末段终点恒等于
    /// `outputDuration`。定格段 `isFrozen = true`、占长 = frozenDuration；倒放段
    /// `isReversed = true`；变速段携带 `speed`（A-2 以 `scaleTimeRange` 重定时间戳）。
    static func compositionPlacements(_ document: EditDocument) -> [CompositionPlacement] {
        var placements: [CompositionPlacement] = []
        var outputCursor: TimeInterval = 0
        for (index, clip) in document.clips.enumerated() {
            let duration = clip.displayDuration
            placements.append(CompositionPlacement(
                clipIndex: index,
                sourceID: clip.sourceID,
                outputStart: outputCursor,
                outputDuration: duration,
                sourceStart: clip.sourceStart,
                sourceEnd: clip.sourceEnd,
                speed: clip.speed,
                isFrozen: clip.frozenDuration != nil,
                isReversed: clip.reversed))
            outputCursor += duration
        }
        return placements
    }

    /// 时间线末尾追加一个普通片段（设计决定 3：**只追加末尾**，不移动既有帧与接缝）。
    /// 源入出点钳 ≥ 0；源长 < `minimumClipSourceDuration` → 原文档；非 nil `sourceID`
    /// 须已在媒体池中（防悬空）→ 否则原文档；`speed` 非有限或 ≤ 0 → 原文档（不做
    /// 静默钳制）。新片段过 `validate` 收口；末尾追加不触碰既有关键帧与转场，原样透传。
    /// 纯函数（返回新文档，不改入参）。
    func appendingClip(sourceID: String?, sourceStart: TimeInterval, sourceEnd: TimeInterval,
                       speed: Double = 1) -> EditDocument {
        guard sourceStart.isFinite, sourceEnd.isFinite, speed.isFinite, speed > 0 else { return self }
        if let sourceID, !mediaSources.contains(where: { $0.id == sourceID }) { return self }
        let start = max(0, sourceStart)
        let end = max(0, sourceEnd)
        guard end - start >= Self.minimumClipSourceDuration else { return self }
        var newClips = clips
        newClips.append(EditClip(sourceStart: start, sourceEnd: end, speed: speed,
                                 sourceID: sourceID))
        return EditDocument.validate(EditDocument(
            clips: newClips, zoomSegments: zoomSegments,
            sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
            keyframes: keyframes, transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, voiceover: voiceover, overlays: overlays, mediaSources: mediaSources))
    }

    /// 主源升格（2026-12-19 媒体池平权设计：模型边界迁移）：含 nil 引用片段 → 全部
    /// 改写为 `id`、主源条目插 `mediaSources` **首位**、过 `validate` 收口；无 nil 引用
    /// → `self` 原样返回（幂等）。书签/名称由调用方供给（升格点 = item.url 派生）。
    func promotingImplicitMainSource(id: String, name: String, bookmark: Data) -> EditDocument {
        guard clips.contains(where: { $0.sourceID == nil }) else { return self }
        var promoted = self
        promoted.clips = clips.map { clip in
            var rewritten = clip
            if rewritten.sourceID == nil { rewritten.sourceID = id }
            return rewritten
        }
        promoted.mediaSources.insert(
            EditMediaSource(id: id, bookmark: bookmark, name: name), at: 0)
        return EditDocument.validate(promoted)
    }

    /// 媒体池追加条目（同 id 已存在 → 原文档；不覆盖既有条目的 bookmark/name）。
    /// 纯函数（返回新文档，不改入参）。
    func addingMediaSource(_ source: EditMediaSource) -> EditDocument {
        guard !mediaSources.contains(where: { $0.id == source.id }) else { return self }
        var document = self
        document.mediaSources.append(source)
        return document
    }

    /// 池来源删除 + 相关片段涟漪移除（2026-12-19 媒体池平权 Task 3，纯函数）：引用
    /// 该来源的片段按成品落位**倒序**逐段 `removingOutputRange`（倒序保证未删片段的
    /// 输出坐标仍有效；转场重定位/关键帧平移/validate 收敛全复用既有波纹删除钉测
    /// 语义），随后移除池条目。id 不在池 → 原样返回（幂等）。
    func removingSourceWithClips(id: String) -> EditDocument {
        guard mediaSources.contains(where: { $0.id == id }) else { return self }
        var document = self
        for placement in Self.compositionPlacements(document).reversed()
        where placement.sourceID == id {
            document = document.removingOutputRange(
                lower: placement.outputStart,
                upper: placement.outputStart + placement.outputDuration)
        }
        document.mediaSources.removeAll { $0.id == id }
        return EditDocument.validate(document)
    }

    /// 片段换位（2026-12-19 媒体池平权 Part 2 Task 6，纯函数）：移除下标 `from` 后
    /// 按插入位 `to`（移除后坐标系）重排——`to` 即移动片段的**最终下标**。接缝转场按
    /// 两端片段的**原下标身份**重映射：换位后仍相邻 → 新缝 `max(newX, newY)`；断裂
    /// → 丢弃（两个旧缝不会映射到同一新缝——新缝 (j-1, j) 对应唯一原下标对）。缩放段
    /// 锚源时间自动跟随，不在此处理。越界 / `to == from` → 原文档。末过 `validate`。
    func movingClip(from: Int, to: Int) -> EditDocument {
        guard clips.indices.contains(from), to >= 0, to < clips.count, to != from else {
            return self
        }
        var indices = Array(clips.indices)
        let moved = indices.remove(at: from)
        indices.insert(moved, at: to)
        var newIndexByOld = [Int: Int]()
        for (newIdx, oldIdx) in indices.enumerated() { newIndexByOld[oldIdx] = newIdx }
        var remapped: [Int: EditTransition] = [:]
        for (seam, transition) in transitions {
            let x = seam - 1, y = seam
            guard clips.indices.contains(x), clips.indices.contains(y) else { continue }
            let nx = newIndexByOld[x] ?? -1, ny = newIndexByOld[y] ?? -1
            guard abs(nx - ny) == 1 else { continue } // 断裂 → 丢弃
            remapped[max(nx, ny)] = transition
        }
        var result = self
        result.clips = indices.map { clips[$0] }
        result.transitions = remapped
        return EditDocument.validate(result)
    }

    /// 媒体池移除条目：**仍被任何片段引用 → 拒绝**（原文档；避免悬空引用）。纯函数。
    func removingMediaSource(id: String) -> EditDocument {
        guard !isSourceInUse(id: id) else { return self }
        var document = self
        document.mediaSources.removeAll { $0.id == id }
        return document
    }

    /// 媒体池条目是否被任何片段引用（池 UI 用；纯函数）。
    func isSourceInUse(id: String) -> Bool {
        clips.contains { $0.sourceID == id }
    }

    /// 引用某池条目的片段数（池 UI 用；纯函数）。主源（nil）不在此列。
    func clipsReferencing(sourceID: String) -> Int {
        clips.reduce(0) { $0 + ($1.sourceID == sourceID ? 1 : 0) }
    }

    // MARK: 源↔成品双向映射（折叠真源——渲染 PTS、预览 seek、UI 铺排共用）

    /// 成片总时长（Σ 显示时长）。
    var outputDuration: TimeInterval {
        clips.reduce(0) { $0 + $1.displayDuration }
    }

    /// 成品时间 → 源时间（二分定位 clip；t ∈ [0, outputDuration] 之外 → nil）。
    /// 映射：s = clip.sourceStart + (t − clip 输出起点) × clip.speed；倒放段镜像
    ///（s = sourceEnd − (t − 输出起点) × speed）；定格段恒返回 clip.sourceStart。
    /// 定格段占输出**半开区间** [起点, 起点+时长)——右边界（解冻瞬间）归属下一段
    /// 的恢复播放帧。
    func sourceTime(forOutputTime t: TimeInterval) -> TimeInterval? {
        guard t.isFinite, t >= 0 else { return nil }
        var outputCursor: TimeInterval = 0
        for clip in clips {
            let span = clip.displayDuration
            if clip.frozenDuration != nil {
                if t >= outputCursor, t < outputCursor + span { return clip.sourceStart }
            } else if t <= outputCursor + span {
                return clip.reversed
                    ? clip.sourceEnd - (t - outputCursor) * clip.speed
                    : clip.sourceStart + (t - outputCursor) * clip.speed
            }
            outputCursor += span
        }
        return nil
    }

    /// 源时间 → 成品时间（s 落在裁掉区间 / 任何 clip 之外 → nil——该帧不进成品）。
    /// 映射：t = clip 输出起点 + (s − clip.sourceStart) / clip.speed；倒放段反演镜像
    ///（t = 输出起点 + (sourceEnd − s) / speed）。
    func outputTime(forSourceTime s: TimeInterval) -> TimeInterval? {
        guard s.isFinite, s >= 0 else { return nil }
        var outputCursor: TimeInterval = 0
        for clip in clips {
            if s >= clip.sourceStart, s < clip.sourceEnd {
                return clip.reversed
                    ? outputCursor + (clip.sourceEnd - s) / clip.speed
                    : outputCursor + (s - clip.sourceStart) / clip.speed
            }
            outputCursor += clip.displayDuration
        }
        return nil
    }

    /// 成品时间所属 clip 及该 clip 的输出起点（边界口径同 `sourceTime(forOutputTime:)`：
    /// 普通段闭右端归前段；定格段半开）。t 在成品之外 → nil。内容锚定重映射判定用。
    private func outputOwner(_ t: TimeInterval) -> (clip: EditClip, outputStart: TimeInterval)? {
        var outputCursor: TimeInterval = 0
        for clip in clips {
            let span = clip.displayDuration
            if clip.frozenDuration != nil {
                if t >= outputCursor, t < outputCursor + span { return (clip, outputCursor) }
            } else if t <= outputCursor + span {
                return (clip, outputCursor)
            }
            outputCursor += span
        }
        return nil
    }

    /// 需静音的成品区间（02.png 复刻）：定格段的输出区间（升序、相邻不合并；
    /// 音频渲染按窗口置零）。倒放段自 E 批 Task 6 起音频反转出声——**不再静音**，
    /// 故不在窗口集合内（时间线波形绘制同口径消费）。纯函数。
    func mutedOutputWindows() -> [(start: TimeInterval, end: TimeInterval)] {
        var windows: [(start: TimeInterval, end: TimeInterval)] = []
        var outputCursor: TimeInterval = 0
        for clip in clips {
            let span = clip.displayDuration
            if clip.frozenDuration != nil {
                windows.append((start: outputCursor, end: outputCursor + span))
            }
            outputCursor += span
        }
        return windows
    }

    /// 首个认领源时间 s 的 clip（定格段退化区间不认领任何源；不在任何 clip → nil）。纯函数。
    func sourceOwner(_ s: TimeInterval) -> EditClip? {
        for clip in clips where clip.frozenDuration == nil {
            if s >= clip.sourceStart, s < clip.sourceEnd { return clip }
        }
        return nil
    }

    /// 源时间 s 是否由**倒放段**认领（合成源时间——渲染循环的丢弃闸：reader 顺序样本
    /// 落进 reversed 段不得直写，否则降序 PTS 喂 writer 会失败/花屏；倒放帧改由合成帧
    /// 计划按镜像源时间经 generator 取帧写入）。定格段退化区间不认领源时间，不在此列
    ///（定格段的 reader 样本本就不存在）。纯函数。
    func isSynthesizedSourceTime(_ s: TimeInterval) -> Bool {
        sourceOwner(s)?.reversed == true
    }

    /// 原声增益（批次 4c-2）：有关键帧 → 插值；无 → 自动首尾 0.5s 淡入淡出曲线。
    /// `sourceVolume`（全局音量）由调用方另行乘积。
    func sourceGain(atOutputTime t: TimeInterval, fadeSeconds: TimeInterval) -> Double {
        if let keyframed = EditKeyframe.volume(atOutputTime: t, keyframes: keyframes) {
            return keyframed
        }
        var gain = 1.0
        if fadeSeconds > 0, t < fadeSeconds { gain *= t / fadeSeconds }
        let fromEnd = outputDuration - t
        if fadeSeconds > 0, fromEnd < fadeSeconds { gain *= max(fromEnd, 0) / fadeSeconds }
        return gain
    }

    /// s 所在 clip 的速度（不在任何 clip → nil）。
    func speed(atSourceTime s: TimeInterval) -> Double? {
        for clip in clips where s >= clip.sourceStart && s < clip.sourceEnd {
            return clip.speed
        }
        return nil
    }

    // MARK: 画面变换插值（02.png Task 6：导出渲染逐属性关键帧覆盖）

    /// 渲染帧的生效变换（纯函数）：静态 transform **逐属性**被关键帧插值覆盖——设有
    /// 该属性帧的插值优先（三态口径同 `EditKeyframe.value(of:atOutputTime:keyframes:)`：
    /// 首帧前取首帧、末帧后取末帧）；某属性无任何帧 → 保持静态值。scale 与 scaleY
    /// 独立寻址：等比文档（scaleY 静态 nil）一旦出现 scaleY 帧，覆盖后即为非等比；
    /// flipH 无关键帧属性（不可插值），恒透传静态值。输出过 `validated` 收口
    ///（关键帧值经 validate 已钳制，此处为防御性兜底——手改草稿直塞未验值的最后闸）。
    /// 无关键帧时返回值恰等于静态 transform（渲染直通路径逐位不变的基座）。
    func effectiveTransform(atOutputTime t: TimeInterval) -> EditTransform {
        EditTransform(
            scale: EditKeyframe.value(of: .scale, atOutputTime: t, keyframes: keyframes)
                ?? transform.scale,
            scaleY: EditKeyframe.value(of: .scaleY, atOutputTime: t, keyframes: keyframes)
                ?? transform.scaleY,
            offsetX: EditKeyframe.value(of: .offsetX, atOutputTime: t, keyframes: keyframes)
                ?? transform.offsetX,
            offsetY: EditKeyframe.value(of: .offsetY, atOutputTime: t, keyframes: keyframes)
                ?? transform.offsetY,
            rotationDegrees: EditKeyframe.value(of: .rotationDegrees, atOutputTime: t, keyframes: keyframes)
                ?? transform.rotationDegrees,
            cornerRadius: EditKeyframe.value(of: .cornerRadius, atOutputTime: t, keyframes: keyframes)
                ?? transform.cornerRadius,
            flipH: transform.flipH)
            .validated
    }

    // MARK: 剪映式编辑操作（纯函数——模型统一闸 + 钉测共用）

    /// 波纹删除（输出坐标 [lower, upper)）：跨接处的 clip 拆分/收缩/消亡，其余平移
    /// 接合——时间线无空洞。lower/upper 钳进 [0, outputDuration]；空集/退化 → 原文档。
    func removingOutputRange(lower: TimeInterval, upper: TimeInterval) -> EditDocument {
        let lo = min(max(min(lower, upper), 0), outputDuration)
        let hi = min(max(max(lower, upper), 0), outputDuration)
        guard hi - lo >= 1e-9 else { return self }
        var result: [EditClip] = []
        var outputCursor: TimeInterval = 0
        // 被丢弃的定格残段（< 最短约束，validate 同口径）的输出窗——其内关键帧随内容
        // 一起不可见，由下方 frozenOutputRemap 显式丢弃（round 4），否则会按「窗左保留/
        // 窗右平移」落到相邻片段上。
        var droppedFrozenRanges: [(lower: TimeInterval, upper: TimeInterval)] = []
        for clip in clips {
            let clipStart = outputCursor
            let clipEnd = outputCursor + clip.displayDuration
            outputCursor = clipEnd
            // clip 与删除区间的输出交集
            let a = max(lo, clipStart)
            let b = min(hi, clipEnd)
            guard b > a else {
                result.append(clip) // 不相交 → 原样保留
                continue
            }
            // 定格段：按窗口外保留切成前/后两段（各自缩短 frozenDuration）。曾整段丢弃
            //（2026-11-22 评审 C1：部分覆盖定格块会静默多删内容并让右侧关键帧错位）。
            if clip.frozenDuration != nil {
                let front = a - clipStart
                let back = clipEnd - b
                if front > Self.minimumClipSourceDuration {
                    result.append(EditClip(sourceStart: clip.sourceStart, sourceEnd: clip.sourceStart,
                                           speed: 1, frozenDuration: front, reversed: clip.reversed,
                                           sourceID: clip.sourceID))
                } else if front > 1e-9 {
                    droppedFrozenRanges.append((clipStart, a))
                }
                if back > Self.minimumClipSourceDuration {
                    result.append(EditClip(sourceStart: clip.sourceStart, sourceEnd: clip.sourceStart,
                                           speed: 1, frozenDuration: back, reversed: clip.reversed,
                                           sourceID: clip.sourceID))
                } else if back > 1e-9 {
                    droppedFrozenRanges.append((b, clipEnd))
                }
                continue
            }
            // 保留前段 [clipStart, a) 与后段 [b, clipEnd)（输出→源换算；倒放段镜像反解，
            // 继承 reversed——倒放的「前段」播源尾部 [E−Δ, E]，映射为 [S, E) 段的低位截断）
            if a - clipStart > Self.minimumClipSourceDuration {
                let kept = clip.reversed
                    ? EditClip(sourceStart: clip.sourceEnd - (a - clipStart) * clip.speed,
                               sourceEnd: clip.sourceEnd, speed: clip.speed, reversed: true,
                               sourceID: clip.sourceID)
                    : EditClip(sourceStart: clip.sourceStart,
                               sourceEnd: clip.sourceStart + (a - clipStart) * clip.speed,
                               speed: clip.speed, sourceID: clip.sourceID)
                result.append(kept)
            }
            if clipEnd - b > Self.minimumClipSourceDuration {
                let kept = clip.reversed
                    ? EditClip(sourceStart: clip.sourceStart,
                               sourceEnd: clip.sourceEnd - (b - clipStart) * clip.speed,
                               speed: clip.speed, reversed: true, sourceID: clip.sourceID)
                    : EditClip(sourceStart: clip.sourceStart + (b - clipStart) * clip.speed,
                               sourceEnd: clip.sourceEnd, speed: clip.speed,
                               sourceID: clip.sourceID)
                result.append(kept)
            }
        }
        // 关键帧按**内容锚定**重映射（评审 C2 统一助手）：删除区内的帧因源内容消失而
        // 丢弃，右侧帧落到同一源画面的新位置（等速时即实际缩短量；定格段部分覆盖时输出
        // 缩短量可能 ≠ hi−lo，经验平移会错位甚至落到成片之外）。整帧保留只改 outputTime。
        var document = EditDocument.validate(EditDocument(
            clips: result, zoomSegments: zoomSegments,
            sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
            keyframes: [], transform: transform, adjust: adjust,
            blendMode: blendMode, voiceover: voiceover, overlays: overlays, mediaSources: mediaSources))
        // 定格段帧的成品时间波纹：窗内删除、右侧按**实际**缩短量左移（C）；被丢弃的定格
        // 残段窗内帧一并丢弃（round 4）。删除窗半开 [lo, hi)：恰在 hi 的帧保留并平移
        //（曾 `t > hi` 误丢——hi 是删除后仍可见的第一帧）。
        let actualShift = outputDuration - document.outputDuration
        document.keyframes = Self.reanchoredKeyframes(
            keyframes, from: self, to: document,
            frozenOutputRemap: { t in
                for range in droppedFrozenRanges where t >= range.lower && t < range.upper {
                    return nil
                }
                if t < lo { return t }
                if t >= hi { return t - actualShift }
                return nil
            })
        // 转场随波纹删除重定位：与删除区间相交的窗口丢弃；其余接缝按新边界重算下标
        var repositioned: [Int: EditTransition] = [:]
        let oldBoundaries = seamBoundaries(of: clips)
        let newBoundaries = seamBoundaries(of: document.clips)
        for (seam, transition) in transitions {
            guard seam >= 1, seam <= oldBoundaries.count else { continue }
            let boundary = oldBoundaries[seam - 1]
            let half = transition.duration / 2
            if boundary + half > lo && boundary - half < hi { continue } // 相交 → 丢弃
            let newBoundary = boundary - min(max(boundary - lo, 0), hi - lo)
            if let newIndex = newBoundaries.firstIndex(where: { abs($0 - newBoundary) < 1e-6 }) {
                let newSeam = newIndex + 1
                if newSeam < document.clips.count { repositioned[newSeam] = transition }
            }
        }
        document.transitions = repositioned
        return document
    }

    /// 接缝边界（成品时间，第 i 项 = 剪掉后第 i+1 个 clip 的起点，含末边界）。
    func seamBoundaries(of clips: [EditClip]) -> [TimeInterval] {
        var cursor: TimeInterval = 0
        return clips.map { clip in
            cursor += clip.displayDuration
            return cursor
        }
    }

    // MARK: 波纹统一（Task 5：插入/裁剪/接缝移动共用关键帧平移助手）

    /// 关键帧平移核心（波纹统一助手）：`outputTime >= anchor` 的帧**整帧保留**只改
    /// outputTime（2026-11-22 波纹删除同口径——曾用 `EditKeyframe(outputTime:volume:)`
    /// 重建丢帧上 scale/offset 等其它属性），其余原样；经 EditKeyframe.validate 收口
    /// （排序/去重/钳制，平移落负的帧丢弃）。纯函数。
    static func shiftedKeyframes(_ keyframes: [EditKeyframe], after anchor: TimeInterval,
                                 by delta: TimeInterval) -> [EditKeyframe] {
        EditKeyframe.validate(keyframes.map { keyframe -> EditKeyframe in
            guard keyframe.outputTime >= anchor else { return keyframe }
            var shifted = keyframe
            shifted.outputTime += delta
            return shifted
        })
    }

    /// 本文档关键帧平移（插入波纹用；算法同上）。纯函数。
    func keyframesShifted(after anchor: TimeInterval, by delta: TimeInterval) -> [EditKeyframe] {
        Self.shiftedKeyframes(keyframes, after: anchor, by: delta)
    }

    /// 内容锚定重映射（波纹统一核心，2026-11-22 评审 C2；round 3 修 A/B/C）：每帧取
    /// **旧文档** `sourceTime(forOutputTime:)` 的源时间，再用**新文档**
    /// `outputTime(forSourceTime:)` 求新位置；源内容在新文档中已不可见（被删/被裁）→
    /// 丢弃。这消除了「按被裁窗长/经验 Δ 平移」的错位：等速相接内缝移动（⌘B 分割后
    /// 画面逐帧不变）、部分覆盖定格段、以及倒放段前的内容编辑。
    /// - **倒放段帧**（round 3 A）：同样走内容锚定。唯一特判是段首（源恰为 `sourceEnd`，
    ///   而 `outputTime(forSourceTime:)` 用半开 `s < sourceEnd` 不认领）——把边界源钳到
    ///   `sourceEnd.nextDown` 再映射（误差仅 1 ulp）。此前「保持原位」会在倒放段前删除/
    ///   插入/裁剪后让帧停原位、控制的内容已变。
    /// - **成品末尾帧**（round 3 B / round 4 条件化）：`frame.t == 旧 outputDuration` 且旧
    ///   末尾源画面在新文档中已不可见 → 新 outputDuration。双击/拖动会把帧钳在
    ///   `outputDuration`，半开源区间反查会失败，此前四类操作都会把它静默丢掉（可达）。
    ///   末尾源仍可见（尾端追加片段）→ 不走捷径，按内容锚定留在原内容处。
    /// - **定格段帧**（round 3 C）：源时间是常量，`outputTime(forSourceTime:)` 无法寻址
    ///   定格段 → 由调用方传入 `frozenOutputRemap`（该操作对**成品时间**的真实波纹映射：
    ///   窗内 → nil、右侧按实际位移、左侧不变）。多次部分删除时逐窗精确，不再用
    ///   first/last 区间从前后时长反推（两次删除后推断会失真）。
    /// 空/异常帧经 `EditKeyframe.validate` 收口（排序/去重/钳制）。纯函数。
    static func reanchoredKeyframes(
        _ keyframes: [EditKeyframe], from old: EditDocument, to new: EditDocument,
        frozenOutputRemap: ((TimeInterval) -> TimeInterval?)? = nil
    ) -> [EditKeyframe] {
        let newDuration = new.outputDuration
        let remapped = keyframes.compactMap { frame -> EditKeyframe? in
            // 旧成品末尾（含 validate 不钳上界的越界帧）（B / round 4 条件化）：仅当旧末尾
            // 的源画面在新文档中**已不可见**（sourceOwner 为 nil——删尾 / 末尾定格：冻结段
            // 退化区间不认领源）→ 映射到新末尾；仍可见（尾端追加片段等）→ 交给下方内容
            // 锚定（其内容仍在原处，无条件捷径会把帧「传送」到新 outputDuration）。
            if frame.outputTime >= old.outputDuration - 1e-9 {
                let endSourceVisible = old.sourceTime(forOutputTime: old.outputDuration)
                    .map { new.sourceOwner($0) != nil } ?? false
                if !endSourceVisible {
                    var kept = frame
                    kept.outputTime = newDuration
                    return kept
                }
                // 仍可见：继续走下方通用路径（owner/sourceTime 对 t == outputDuration 同样
                // 成立——非定格段闭右端归末段）。
            }
            guard let owner = old.outputOwner(frame.outputTime) else {
                // 理论上不会到此（非末尾的旧成品时间必有 owner）；防御性钳制
                var kept = frame
                kept.outputTime = min(frame.outputTime, newDuration)
                return kept
            }
            if owner.clip.frozenDuration != nil {
                guard let remap = frozenOutputRemap else {
                    var kept = frame
                    kept.outputTime = min(frame.outputTime, newDuration)
                    return kept
                }
                guard let mapped = remap(frame.outputTime) else { return nil }
                var kept = frame
                kept.outputTime = min(max(mapped, 0), newDuration)
                return kept
            }
            guard let source = old.sourceTime(forOutputTime: frame.outputTime) else { return nil }
            // 半开源区间边界：帧在正向段输出终点 / 倒放段输出起点 → source == sourceEnd，
            // `outputTime(forSourceTime:)` 不认领该值（半开 `s < sourceEnd`）。
            // - 倒放段起点：该源帧属于**本段**（镜像首帧）→ nextDown 落回本段再映射。
            // - 正向段终点：源边界通常与下一段首帧相接（连续内容）→ **精确源映射**
            //   （落到下一段起点；若是插入/删除后的新位置，如定格分割插入，必须如此）。
            //   round 4 收紧：仅当**新文档中认领该源时间的片段非倒放**才采用——倒放段的
            //   sourceStart 是它的成品**末端**（镜像寻址），半开区间恰好认领边界值，会把
            //   接缝帧「传送」到倒放段末端（跳过整段且顺序颠倒）——认领者是倒放段或无认领
            //  （被裁/末尾）→ 退 nextDown 落回本段末端（帧跟随本段内容）。
            var anchor = source
            if source >= owner.clip.sourceEnd, owner.clip.sourceEnd > owner.clip.sourceStart {
                if !owner.clip.reversed, let claimant = new.sourceOwner(source), !claimant.reversed,
                   let exactOutput = new.outputTime(forSourceTime: source) {
                    var reanchored = frame
                    reanchored.outputTime = exactOutput
                    return reanchored
                }
                anchor = owner.clip.sourceEnd.nextDown
            } else if source < owner.clip.sourceStart {
                anchor = owner.clip.sourceStart
            }
            guard let output = new.outputTime(forSourceTime: anchor) else { return nil }
            var reanchored = frame
            reanchored.outputTime = output
            return reanchored
        }
        return EditKeyframe.validate(remapped)
    }

    /// 插入片段（波纹统一——定格/复制片段铺路）：新 clip 挂下标 index；插入点右侧的
    /// 关键帧按内容锚定重映射（同一源画面的成品时间后移 clip.displayDuration）；接缝转场
    /// 下标 ≥ index → +1（validate 收口越界）。纯函数。
    func insertingClip(_ clip: EditClip, at index: Int) -> EditDocument {
        let clamped = max(0, min(index, clips.count))
        let insertionOutput = clips.prefix(clamped).reduce(0) { $0 + $1.displayDuration }
        var newClips = clips
        newClips.insert(clip, at: clamped)
        let reindexed = Dictionary(uniqueKeysWithValues: transitions.map { seam, transition in
            (seam >= clamped ? seam + 1 : seam, transition)
        })
        var document = EditDocument.validate(EditDocument(
            clips: newClips, zoomSegments: zoomSegments,
            sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
            keyframes: [], transitions: reindexed, transform: transform, adjust: adjust,
            blendMode: blendMode, voiceover: voiceover, overlays: overlays, mediaSources: mediaSources))
        // 定格段帧：插入点右侧按实际新增时长右移（插入被 validate 丢弃时实际增量为 0）。
        let actualGrowth = document.outputDuration - outputDuration
        document.keyframes = Self.reanchoredKeyframes(
            keyframes, from: self, to: document,
            frozenOutputRemap: { t in t >= insertionOutput ? t + actualGrowth : t })
        return document
    }

    /// 裁剪统一面（模型 trimLeft/trimRight 共用；剪映 trim 语义）：改第 index 个 clip
    /// 的源区间，被裁掉的源内容上的关键帧按内容锚定丢弃/重定位；transitions 下标不变
    /// （clip 数不变）。倒放段源↔输出镜像由映射函数承担。定格段不参与（时长归
    /// frozenDuration，源窗裁剪无意义）→ 原样返回。纯函数。
    func trimmedClip(at index: Int, sourceStart newStart: TimeInterval,
                     sourceEnd newEnd: TimeInterval) -> EditDocument {
        guard clips.indices.contains(index), clips[index].frozenDuration == nil else { return self }
        var newClips = clips
        let old = newClips[index]
        let outStart = clips.prefix(index).reduce(0) { $0 + $1.displayDuration }
        let oldDuration = old.displayDuration
        let headCut = max(newStart - old.sourceStart, 0) / old.speed
        let tailCut = max(old.sourceEnd - newEnd, 0) / old.speed
        // 被裁输出窗（倒放段镜像：头裁窗在输出尾、尾裁窗在输出头）——定格段帧的
        // 成品时间映射用（C：逐窗精确，不从前后的时长反推）。
        var windows: [(lower: TimeInterval, upper: TimeInterval)] = []
        if headCut > 1e-9 {
            windows.append(old.reversed
                ? (outStart + oldDuration - headCut, outStart + oldDuration)
                : (outStart, outStart + headCut))
        }
        if tailCut > 1e-9 {
            windows.append(old.reversed
                ? (outStart, outStart + tailCut)
                : (outStart + oldDuration - tailCut, outStart + oldDuration))
        }
        newClips[index] = EditClip(sourceStart: newStart, sourceEnd: newEnd, speed: old.speed,
                                   frozenDuration: old.frozenDuration, reversed: old.reversed,
                                   sourceID: old.sourceID)
        var document = EditDocument.validate(EditDocument(
            clips: newClips, zoomSegments: zoomSegments,
            sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
            keyframes: [], transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, voiceover: voiceover, overlays: overlays, mediaSources: mediaSources))
        let sortedWindows = windows.sorted { $0.lower > $1.lower }
        // clip 右侧（含右侧定格帧）按**实际**时长变化平移（round 4）：加长片段（负裁剪被
        // 钳 0 → 无窗）与整段被 validate 丢弃（残段 < 最短约束）两种边界下窗总长 ≠ 实际
        // 变化——曾出现「加长片段右侧定格帧不平移」「丢残段后右侧少平移」。纯收缩时实际
        // 变化 == 窗总长，结果与逐窗口径一致。定格帧不会落在被裁 clip 自身输出区间内
        //（该 clip 非定格），故右侧判定 `t >= outStart + 旧片段时长` 干净二分。
        let actualDelta = document.outputDuration - outputDuration
        document.keyframes = Self.reanchoredKeyframes(
            keyframes, from: self, to: document,
            frozenOutputRemap: { t in
                if t >= outStart + oldDuration { return t + actualDelta }
                var x = t
                for window in sortedWindows {
                    if x < window.lower { continue }
                    if x < window.upper { return nil }
                    x -= (window.upper - window.lower)
                }
                return x
            })
        return document
    }

    // MARK: 定格 / 倒放 / 子文档（Task 10b：文档级纯函数，工具栏接线归 Task 14、导出片段归 10c）

    /// 定格时长合法区间（秒；冻结与改时长同一区间）。
    static let frozenDurationRange: ClosedRange<TimeInterval> = 0.5...10

    /// 片段一分为二（`splitAtPlayhead` / `freezing` 的拆分步共用）：第 index 个片段在刀口源时间
    /// sourceCut 处切成 before/after（倒放 before = [切点, sourceEnd)、after = [sourceStart, 切点)，
    /// 两半继承其余属性），后半插在 index + 1；**接缝 ≥ index + 1 的转场下标 +1**——被分割片段
    /// 右侧接缝上的转场随右半段右移一位（不重排则该键会指向两半之间的新接缝 = 分割点，转场
    /// 跳位；Task 10b 评审修复），左侧接缝（键 index）不受影响。输出布局不变，关键帧不动。
    /// 下标越界 / 定格段 / 刀口距两端源长不足最短约束 → nil。纯函数。
    func splittingClip(at index: Int, sourceTime sourceCut: TimeInterval) -> EditDocument? {
        guard clips.indices.contains(index) else { return nil }
        let clip = clips[index]
        guard clip.frozenDuration == nil,
              sourceCut - clip.sourceStart >= Self.minimumClipSourceDuration,
              clip.sourceEnd - sourceCut >= Self.minimumClipSourceDuration else { return nil }
        var before = clip
        var after = clip
        if clip.reversed {
            before.sourceStart = sourceCut // 前半播源尾部 [切点, sourceEnd)
            after.sourceEnd = sourceCut   // 后半播 [sourceStart, 切点)
        } else {
            before.sourceEnd = sourceCut
            after.sourceStart = sourceCut
        }
        var newClips = clips
        newClips[index] = before
        newClips.insert(after, at: index + 1)
        let reindexed = Dictionary(uniqueKeysWithValues: transitions.map { seam, transition in
            (seam >= index + 1 ? seam + 1 : seam, transition)
        })
        return EditDocument.validate(EditDocument(
            clips: newClips, zoomSegments: zoomSegments,
            sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
            keyframes: keyframes, transitions: reindexed, transform: transform, adjust: adjust,
            blendMode: blendMode, voiceover: voiceover, overlays: overlays, mediaSources: mediaSources))
    }

    /// 来源片段插入成品轴任意位置（2026-12-20 媒体池拖放，纯函数）：镜像 `freezing`
    /// 的三路落位——缝/片段边界 0.05s 内免分割直接贴缝插、片段内部经 `splittingClip`
    /// 断开再插两半之间（倒放刀口镜像）、`t ≥ outputDuration` 追加末尾；插入经
    /// `insertingClip` 波纹（转场下标重排 + 关键帧右移内建）。分割失败（刀口距源端
    /// 不足最短约束，speed≠1 时输出边界分支盖不住）→ 贴缝兜底；落点在定格段内 →
    /// 插到定格块前（splittingClip 拒绝定格，v1 不拆定格）。
    func insertingSourceWithSplit(_ clip: EditClip, atOutputTime t: TimeInterval) -> EditDocument {
        let target = min(max(t.isFinite ? t : 0, 0), outputDuration)
        if clips.isEmpty { return insertingClip(clip, at: 0) }
        if target >= outputDuration - 1e-9 { return insertingClip(clip, at: clips.count) }
        var outputCursor: TimeInterval = 0
        for (index, existing) in clips.enumerated() {
            let start = outputCursor
            let end = outputCursor + existing.displayDuration
            outputCursor = end
            guard target >= start, target < end else { continue } // 半开 [start, end)
            if existing.frozenDuration != nil {
                return insertingClip(clip, at: index) // v1：定格段不拆 → 插定格块前
            }
            if target - start < 0.05 { return insertingClip(clip, at: index) }
            if end - target < 0.05 { return insertingClip(clip, at: index + 1) }
            let sourceCut = existing.reversed
                ? existing.sourceEnd - (target - start) * existing.speed
                : existing.sourceStart + (target - start) * existing.speed
            if let split = splittingClip(at: index, sourceTime: sourceCut) {
                return split.insertingClip(clip, at: index + 1)
            }
            return insertingClip(clip, at: index + 1) // 刀口距源端不足最短约束 → 贴缝兜底
        }
        return insertingClip(clip, at: clips.count) // 防御：钳制后不应到达
    }

    /// 播放头处定格（剪映「定格」）：在成品时间 t 冻结该处源画面 `duration` 秒，波纹插入成品轴
    ///（插入经 `insertingClip`：插入点右侧关键帧右移 + 转场下标重排）。落位三种：
    /// - 成片末尾边界（t == outputDuration）→ 不拆分，追加到末尾，冻结点 = 末片段**输出终点**
    ///   对应的源时间；
    /// - 片段首/尾 0.05s 内 → 不拆分，插在片段前/后，冻结点 = 片段**输出起点 / 终点**对应的
    ///   源时间（正向 sourceStart / sourceEnd，倒放相反）。⚠️ 必须恰为片段边界值、不能用播放头处
    ///   源时间：validate 对落在已保留片段**内部**的零长区间判重叠——插在后面会被静默丢弃，
    ///   插在前面会让原片段（保留先者）被丢掉；
    /// - 其余 → 经 `splittingClip`（与 `splitAtPlayhead` 同口径：倒放 before = [切点, sourceEnd)、
    ///   after = [sourceStart, 切点)，两半都继承 reversed；转场下标重排）把片段一分为二，定格插在
    ///   两半之间，冻结点 = 播放头处源时间（倒放取镜像）；两半源长不足最短约束 → nil（同分割闸）。
    /// 拆分与插入在**同一次文档变换**里完成（模型层一次写入 = 一条撤销记录）。时长钳 0.5…10。
    /// 空文档 / t 越界或非有限 / 时长非有限 / 播放头落在定格段内 → nil。纯函数。
    func freezing(atOutputTime t: TimeInterval, duration: TimeInterval) -> (document: EditDocument, frozenIndex: Int)? {
        guard !clips.isEmpty, t.isFinite, t >= 0, t <= outputDuration, duration.isFinite else { return nil }
        let frozen = min(max(duration, Self.frozenDurationRange.lowerBound), Self.frozenDurationRange.upperBound)
        // 成片末尾边界：追加到末尾，冻结点 = 末片段输出终点对应的源时间（定格段恒 sourceStart）
        if t == outputDuration, let last = clips.last {
            return insertingFrozen(last.reversed ? last.sourceStart : last.sourceEnd,
                                   duration: frozen, sourceID: last.sourceID, at: clips.count)
        }
        var outputCursor: TimeInterval = 0
        for (index, clip) in clips.enumerated() {
            let start = outputCursor
            let end = outputCursor + clip.displayDuration
            outputCursor = end
            guard t >= start, t < end else { continue } // 半开输出区间 [start, end)
            guard clip.frozenDuration == nil else { return nil } // 该处已是定格
            if t - start < 0.05 { // 含 t == start：插在片段前，冻结点 = 输出起点对应的源时间
                return insertingFrozen(clip.reversed ? clip.sourceEnd : clip.sourceStart,
                                       duration: frozen, sourceID: clip.sourceID, at: index)
            }
            if end - t < 0.05 { // 插在片段后，冻结点 = 输出终点对应的源时间
                return insertingFrozen(clip.reversed ? clip.sourceStart : clip.sourceEnd,
                                       duration: frozen, sourceID: clip.sourceID, at: index + 1)
            }
            // 中间：刀口 = 播放头处源时间（倒放镜像），拆分步走 splittingClip（转场下标已在其中重排）
            let sourceCut = clip.reversed
                ? clip.sourceEnd - (t - start) * clip.speed
                : clip.sourceStart + (t - start) * clip.speed
            guard let split = splittingClip(at: index, sourceTime: sourceCut) else { return nil }
            return split.insertingFrozen(sourceCut, duration: frozen, sourceID: clip.sourceID,
                                         at: index + 1)
        }
        return nil
    }

    /// 定格段插入（`freezing` 内部）：冻结点 s、时长 d、来源 sourceID（nil = 主源；
    /// 定格段必须继承其所在片段的来源，否则会被静默重绑到主源），挂下标 index，经
    /// `insertingClip` 波纹。返回前确认定格段存活在预期下标（构造上不会落进其它片段内部；
    /// 防御性兜底——被 validate 丢弃时返回 nil 而非错位下标）。纯函数。
    private func insertingFrozen(_ s: TimeInterval, duration: TimeInterval, sourceID: String?,
                                 at index: Int) -> (document: EditDocument, frozenIndex: Int)? {
        let document = insertingClip(
            EditClip(sourceStart: s, sourceEnd: s, frozenDuration: duration,
                     sourceID: sourceID), at: index)
        guard document.clips.indices.contains(index), document.clips[index].frozenDuration != nil else { return nil }
        return (document, index)
    }

    /// 改定格时长（剪映定格段时长面板）：下标越界 / 非定格段 / 时长非有限 → 原文档；时长钳 0.5…10。
    /// 关键帧（Task 5 成品轴波纹口径）：定格窗口 [start, oldEnd) 内的帧保持相对 start 的偏移
    ///（起点不动 → 时间不动）并钳到不超过 newEnd；窗口之后（outputTime >= oldEnd）的帧平移
    /// Δ = new − old（`keyframesShifted(after:by:)` 的静态核心——只对窗后帧生效：窗内帧钳后
    /// ≤ newEnd < oldEnd、窗前帧 < start，均低于 anchor）。纯函数。
    func settingFrozenDuration(at index: Int, duration: TimeInterval) -> EditDocument {
        guard clips.indices.contains(index), let old = clips[index].frozenDuration,
              duration.isFinite else { return self }
        let new = min(max(duration, Self.frozenDurationRange.lowerBound), Self.frozenDurationRange.upperBound)
        var newClips = clips
        newClips[index].frozenDuration = new
        let start = clips.prefix(index).reduce(0) { $0 + $1.displayDuration }
        let oldEnd = start + old
        let newEnd = start + new
        let clamped = keyframes.map { frame -> EditKeyframe in
            guard frame.outputTime >= start, frame.outputTime < oldEnd else { return frame }
            var kept = frame
            kept.outputTime = min(kept.outputTime, newEnd)
            return kept
        }
        return EditDocument.validate(EditDocument(
            clips: newClips, zoomSegments: zoomSegments,
            sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
            keyframes: Self.shiftedKeyframes(clamped, after: oldEnd, by: new - old),
            transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, voiceover: voiceover, overlays: overlays, mediaSources: mediaSources))
    }

    /// 倒放开关（剪映「倒放」）：翻转第 index 个片段的 reversed；下标越界 / 定格段 → 原文档。
    /// 与定格/倒放相邻的转场由 validate 剔除（Task 7 裁定，不另处理）。纯函数。
    func togglingReversed(at index: Int) -> EditDocument {
        guard clips.indices.contains(index), clips[index].frozenDuration == nil else { return self }
        var newClips = clips
        newClips[index].reversed.toggle()
        return EditDocument.validate(EditDocument(
            clips: newClips, zoomSegments: zoomSegments,
            sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
            keyframes: keyframes, transitions: transitions, transform: transform, adjust: adjust,
            blendMode: blendMode, voiceover: voiceover, overlays: overlays, mediaSources: mediaSources))
    }

    /// 导出片段子文档（Task 10c 消费）：clips = [该片段]（**源区间不变**）；关键帧取该片段输出
    /// 窗口 [start, end) 内的帧并重锚为 outputTime − start（窗口终点上的帧不取）；zoomSegments
    /// **原样保留、不平移**（zoom 段恒定义在源时间轴，渲染逐源帧查找——不相交的段不会触发；
    /// 平移 −sourceStart 反而让导出片段里的缩放段错位）；transitions 清空；其余文档级字段
    ///（sourceVolume / backgroundMusic / voiceover / overlays / transform / adjust / blendMode）
    /// 原样带过去（overlays 锚在全文档成品轴，片段导出的叠层重映射归后续任务）。
    /// 下标越界 → `EditDocument.empty`。纯函数。
    func subDocument(forClipAt index: Int) -> EditDocument {
        guard clips.indices.contains(index) else { return .empty }
        let start = clips.prefix(index).reduce(0) { $0 + $1.displayDuration }
        let end = start + clips[index].displayDuration
        let reanchored = keyframes.compactMap { frame -> EditKeyframe? in
            guard frame.outputTime >= start, frame.outputTime < end else { return nil }
            var reanchored = frame
            reanchored.outputTime -= start
            return reanchored
        }
        return EditDocument.validate(EditDocument(
            clips: [clips[index]], zoomSegments: zoomSegments,
            sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
            keyframes: reanchored, transform: transform, adjust: adjust,
            blendMode: blendMode, voiceover: voiceover, overlays: overlays, mediaSources: mediaSources))
    }

    /// 成品时间的转场状态（纯函数）：命中窗口 → (kind, progress 0…1)；否则 nil。
    func transitionState(atOutputTime t: TimeInterval) -> (kind: EditTransition.Kind, progress: Double)? {
        guard !transitions.isEmpty else { return nil }
        let boundaries = seamBoundaries(of: clips)
        for (seam, transition) in transitions {
            guard seam >= 1, seam <= boundaries.count else { continue }
            let boundary = boundaries[seam - 1]
            let half = transition.duration / 2
            let start = boundary - half
            let end = boundary + half
            guard t >= start, t < end else { continue }
            return (transition.kind, (t - start) / max(transition.duration, 1e-9))
        }
        return nil
    }

    /// 黑场转场增益（纯函数）：窗口内 |progress − 0.5| × 2 后过 **0.2 平台 + smoothstep**
    /// ——中点附近 20% 窗口持续全黑（线性三角的「全黑」仅一帧，观感一闪而过——
    /// 2026-11-22 用户反馈），两端平滑回到 1。溶解转场音频不处理（返回 1）。
    func blackTransitionGain(atOutputTime t: TimeInterval) -> Double {
        guard let state = transitionState(atOutputTime: t), state.kind == .black else { return 1 }
        let linear = min(max(abs(state.progress - 0.5) * 2, 0), 1)
        let plateau = 0.2
        guard linear > plateau else { return 0 }
        let x = min((linear - plateau) / (1 - plateau), 1)
        return x * x * (3 - 2 * x) // smoothstep
    }

    /// 接缝移动（剪映 trim 语义）：seamIndex ∈ 0...clips.count——0 = 片头裁切
    ///（clips[0].sourceStart）、count = 片尾裁切（last.sourceEnd）、i = 内接缝
    ///（clips[i-1].sourceEnd 与 clips[i].sourceStart 共享移动到 s：右移 = 找回删除
    /// 区间、左移 = 扩大删除）。越界/越邻界/源长不足 → nil；seam 两侧任一 clip 为
    /// 定格段 → nil（定格时长不经接缝拖拽改，归时长面板）；**任一 clip 为倒放段 → nil**
    ///（Task 10a 修复 round 1：保序后倒放分割/波纹删除的两半源区间不再首尾相接——
    /// `[3,4)rev | [0,3)rev`——内缝的「共享源切点」假设不成立，上下界塌缩后一次拖拽可把
    /// 右半段改成负长遭丢弃并波纹掉输出与窗内关键帧；头/尾缝直接改 sourceStart/sourceEnd
    /// 不镜像，裁掉的是画面上相反的一头。倒放接缝的镜像拖拽延后，倒放片段首尾改用
    /// 工具栏向左/向右裁剪；UI 侧经 `?? $0` + 写入口去重成为无操作）。
    /// **内接缝两侧来源不同（sourceID 不等）→ nil**（Phase A-1 多源：共享源切点同样不成立）。
    /// 关键帧按**内容锚定**重映射（评审 C2）：共享切点的移动若只是把同一段连续源内容在
    /// 左右片段间重新分配（⌘B 分割后的常态：画面逐帧不变、总时长不变），关键帧**不动**；
    /// 真正裁掉/找回源内容时，帧落到同一源画面的新成品位置；源内容消失 → 丢弃。
    /// 此前按「被裁窗长」丢弃/平移，导致拖接缝在画面完全不变时丢帧，且来回拖动持续左漂。
    func movingSeam(at seamIndex: Int, toSourceTime s: TimeInterval) -> EditDocument? {
        guard s.isFinite, s >= 0 else { return nil }
        var clips = self.clips
        // 旧成品轴上的接缝边界（定格段帧的成品时间波纹基准：边界左侧不变、右侧按
        // 总时长变化平移；接缝移动否决相邻定格段，故不存在窗内定格帧）。
        let seamBoundary: TimeInterval
        if seamIndex == 0 {
            seamBoundary = 0
        } else if seamIndex >= self.clips.count {
            seamBoundary = outputDuration
        } else {
            seamBoundary = self.clips.prefix(seamIndex).reduce(0) { $0 + $1.displayDuration }
        }
        switch seamIndex {
        case 0:
            guard let first = clips.first, first.frozenDuration == nil else { return nil }
            guard !first.reversed else { return nil }
            guard s < first.sourceEnd - Self.minimumClipSourceDuration else { return nil }
            clips[0].sourceStart = s
        case clips.count:
            guard let last = clips.last, last.frozenDuration == nil else { return nil }
            guard !last.reversed else { return nil }
            guard s > last.sourceStart + Self.minimumClipSourceDuration else { return nil }
            clips[clips.count - 1].sourceEnd = s
        default:
            guard clips.indices.contains(seamIndex), seamIndex < clips.count else { return nil }
            guard clips[seamIndex - 1].frozenDuration == nil,
                  clips[seamIndex].frozenDuration == nil else { return nil }
            guard !clips[seamIndex - 1].reversed, !clips[seamIndex].reversed else { return nil }
            // 跨源接缝：两侧来自不同来源（含主源 ↔ 池源）时，内缝的「共享源切点」
            // 假设不成立——把 s 写进两条互不相干的源时间轴会同时损坏两段。拒绝
            //（Phase A-1 模型 API 先行正确守卫；Phase B 接缝把手到不了此路径）。
            guard clips[seamIndex - 1].sourceID == clips[seamIndex].sourceID else { return nil }
            let left = clips[seamIndex - 1]
            let right = clips[seamIndex]
            let lowerBound = max(left.sourceStart, 0) + Self.minimumClipSourceDuration
            let upperBound = min(right.sourceEnd - Self.minimumClipSourceDuration,
                                 left.sourceEnd + (Self.speedRange.upperBound) * 1) // 右移找回上限 = 右 clip 允许的源延伸由 validate 收口
            guard s >= lowerBound, s <= max(upperBound, lowerBound) else { return nil }
            clips[seamIndex - 1].sourceEnd = s
            clips[seamIndex].sourceStart = s
        }
        var document = EditDocument.validate(EditDocument(clips: clips, zoomSegments: zoomSegments,
                                                          sourceVolume: sourceVolume, backgroundMusic: backgroundMusic,
                                                          keyframes: [], transitions: transitions,
                                                          transform: transform, adjust: adjust,
                                                          blendMode: blendMode, voiceover: voiceover, overlays: overlays, mediaSources: mediaSources))
        let delta = document.outputDuration - outputDuration
        document.keyframes = Self.reanchoredKeyframes(
            keyframes, from: self, to: document,
            frozenOutputRemap: { t in t >= seamBoundary ? t + delta : t })
        return document
    }

    /// 源区间 → 成品区间铺排（纯函数，快赢批 Q4）：逐落位（`compositionPlacements`）
    /// 与 clip 源区间求交 → 截断 → 平移到输出起点 ÷ 速度（拆成多段）；**倒放段镜像**——
    /// 源 a 落输出末端、源 b 落输出起点，与 `outputTime(forSourceTime:)` 的镜像口径
    /// 同一公式（源区间端点的输出位置 == 映射区间端点）。
    /// **定格窗认领**（快赢批 Task 3）：定格段源区间退化（[s, s)）无交集可言，但窗内
    /// 画面恒为冻结帧 s——zoom 段源区间（半开 [start, end)）覆盖 s 时整窗按该缩放绘制，
    /// 认领其**输出窗**整段铺块（与画面实际缩放形态一致）；s == 段出点不认领（该帧
    /// 已出缩放，铺块会谎报形态）。纯定格无 zoom 段覆盖自然不产出。
    /// `mappedZoomSegments()`（段级映射）与时间线缩放块铺排共用——块画在成品轴
    /// 不再另算一套坐标。
    func mappedOutputRanges(start sourceStart: TimeInterval, end sourceEnd: TimeInterval)
        -> [(start: TimeInterval, end: TimeInterval)] {
        var ranges: [(start: TimeInterval, end: TimeInterval)] = []
        for placement in Self.compositionPlacements(self) {
            let a = max(sourceStart, placement.sourceStart)
            let b = min(sourceEnd, placement.sourceEnd)
            if b > a {
                if placement.isReversed {
                    ranges.append((
                        start: placement.outputStart + (placement.sourceEnd - b) / placement.speed,
                        end: placement.outputStart + (placement.sourceEnd - a) / placement.speed))
                } else {
                    ranges.append((
                        start: placement.outputStart + (a - placement.sourceStart) / placement.speed,
                        end: placement.outputStart + (b - placement.sourceStart) / placement.speed))
                }
            } else if placement.isFrozen,
                      sourceStart <= placement.sourceStart,
                      placement.sourceStart < sourceEnd {
                ranges.append((
                    start: placement.outputStart,
                    end: placement.outputStart + placement.outputDuration))
            }
        }
        return ranges
    }

    /// 缩放段映射到成品时间轴（UI 铺排用；渲染按源时间查找不走此函数）：
    /// 逐段经 `mappedOutputRanges(start:end:)`（含倒放镜像，快赢批 Q4）铺到成品轴，
    /// 再过 ZoomSegment.validate。
    func mappedZoomSegments() -> [ZoomSegment] {
        let mapped = zoomSegments.flatMap { segment in
            mappedOutputRanges(start: segment.start, end: segment.end).map {
                ZoomSegment(start: $0.start, end: $0.end, level: segment.level,
                            center: segment.center)
            }
        }
        return ZoomSegment.validate(mapped)
    }

    /// 是否含剪辑痕迹（命名分流：有 → `_剪辑.mp4`；纯单 clip 原速全覆盖 → `_缩放.mp4`）。
    /// `sourceDuration` 供首尾裁切判断。任一片段倒放/定格 → 剪辑痕迹（Task 10a：此前只看
    /// 段数/速度/首尾裁切，单段全程倒放被误判为「纯缩放」→ 导出命名分流错误）。
    /// overlays **有意不计入**（C-1 裁定：叠层元素不改剪辑痕迹判定——导出命名/行为不变；
    /// 后续批如需按叠层分流再单独立项）。
    func hasEdits(sourceDuration: TimeInterval) -> Bool {
        if clips.contains(where: { $0.reversed || $0.frozenDuration != nil }) { return true }
        if clips.count > 1 { return true }
        if let first = clips.first {
            if first.speed != 1 { return true }
            if first.sourceStart > 0.01 { return true }
            if sourceDuration.isFinite, sourceDuration > 0, first.sourceEnd < sourceDuration - 0.01 { return true }
        }
        return false
    }

    // MARK: v1 迁移（剪除段标记 → 片段流）

    /// 从 v1 剪除段列表迁移：保留区间（[0, duration) − cuts）→ 逐段 clip（原速）。
    /// `duration` 为源时长（迁移必需——保留区间的右边界）。
    static func migrating(cuts: [(start: TimeInterval, end: TimeInterval)],
                          duration: TimeInterval) -> EditDocument {
        let kept = EditDocument.keptRanges(cuts: cuts, duration: duration)
        let clips = kept.map { EditClip(sourceStart: $0.start, sourceEnd: $0.end) }
        return EditDocument.validate(EditDocument(clips: clips, zoomSegments: []))
    }

    /// 保留区间 = [0, duration) − cuts（v1 迁移内部用；升序不重叠闭开区间）。
    private static func keptRanges(cuts: [(start: TimeInterval, end: TimeInterval)],
                                   duration: TimeInterval) -> [(start: TimeInterval, end: TimeInterval)] {
        guard duration.isFinite, duration > 0 else { return [] }
        let sorted = cuts.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        var ranges: [(start: TimeInterval, end: TimeInterval)] = []
        var cursor: TimeInterval = 0
        for cut in sorted {
            let start = min(max(cut.start, 0), duration)
            let end = min(max(cut.end, 0), duration)
            guard end > cursor else { continue }
            if start > cursor { ranges.append((cursor, min(start, duration))) }
            cursor = max(cursor, end)
            if cursor >= duration { break }
        }
        if cursor < duration { ranges.append((cursor, duration)) }
        return ranges.filter { $0.end > $0.start }
    }
}

/// v1 剪除段（仅作旧草稿迁移解码面；运行时模型已裁撤）。
struct CutSegment: Codable, Equatable {
    var start: TimeInterval
    var end: TimeInterval
}
