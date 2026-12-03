import AppKit
import SwiftUI

/// 剪映式检查器控件（02.png 右栏「画面 › 基础」复刻，Task 12）：三个纯视图组件——
/// `CapcutNumberField` 步进数值域 / `PropertyRow` 属性行 / `AlignmentButtonRow` 六向对齐条。
/// 只吃值与回调，不持有模型；模型接线全部留给 Task 13。
///
/// 交互通道约束（与 ZoomEditorWindow / OmiStyle 头注同源）：编辑器窗口族为手建
/// `NSWindow + NSHostingView`，SwiftUI 手势层（onTapGesture / onHover / contextMenu / DragGesture）
/// 整层不响应；`Button` / `Slider` / `Picker` / `Toggle` 有先例。因此本文件一切必要功能只依赖
/// `Button`，悬停高亮之类可有可无的效果直接不做。
///
/// 唯一的增强路径：`CapcutNumberField` 点数值进入编辑态后放一个 `TextField`（`onSubmit` +
/// `@FocusState` 失焦提交）。主面板里的 `TextField` 能否拿到键盘焦点**尚无先例、未经真机验证**
/// （现有唯一 TextField 在列表窗的 `.sheet` 里——系统管理的独立窗口）。步进按钮与外部滑杆才是
/// 主输入，键入失败只是少一条路，不影响其余功能。

// MARK: - 符号表

/// 检查器符号名（Ruling P）：SF Symbol 名在运行时取第一个可实例化的——部署下限 macOS 13
/// （SF Symbols 4）不一定有新版才加的名字，开发机能实例化 ≠ 用户机器能。
enum ZoomInspectorSymbols {
    /// 候选按优先级排列；第一个 `NSImage(systemSymbolName:)` 能实例化的胜出，都没有则 `fallback`。
    static func symbol(_ candidates: [String], fallback: String) -> String {
        for name in candidates where NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil {
            return name
        }
        return fallback
    }

    /// 关键帧菱形：实心 = 播放头处有关键帧（+ 强调色），空心 = 无。
    static let keyframeFill = symbol(["rhombus.fill", "suit.diamond.fill"], fallback: "circle.fill")
    static let keyframeOutline = symbol(["rhombus", "suit.diamond"], fallback: "circle")

    /// 水平 / 垂直居中图标：`alignmentSymbol(for:)` 按 `InspectorAlignment` 单参区分
    ///（旧 `(Int, Int)` 口径下二者都是 (0, 0)，分不开——Ruling Z）。
    static let alignHorizontalCenter = symbol(["align.horizontal.center", "arrow.left.and.right"],
                                              fallback: "dot.squareshape.split.2x2")
    static let alignVerticalCenter = symbol(["align.vertical.center", "arrow.up.and.down"],
                                            fallback: "dot.squareshape.split.2x2")

    /// 右端两颗「分布」占位钮（02.png 置灰）。
    static let distributeHorizontal = symbol(["distribute.horizontal.center", "arrow.left.and.right"],
                                             fallback: "square.grid.2x2")
    static let distributeVertical = symbol(["distribute.vertical.center", "arrow.up.and.down"],
                                           fallback: "square.grid.2x2")

    /// 六向对齐图标，与 `ZoomEditorModel.alignTransform(_:)` 同口径（单轴：每项只动一个轴）。
    /// 字形用 `align.*` 家族（SF Symbols 2.0，macOS 11+），`arrow.*.to.line` 退为兜底——
    /// 那两枚与底部工具栏「向左 / 向右裁剪」同形，易混。
    static func alignmentSymbol(for alignment: InspectorAlignment) -> String {
        switch alignment {
        case .left: return symbol(["align.horizontal.left", "arrow.left.to.line"], fallback: "arrow.left")
        case .centerHorizontally: return alignHorizontalCenter
        case .right: return symbol(["align.horizontal.right", "arrow.right.to.line"], fallback: "arrow.right")
        case .top: return symbol(["align.vertical.top", "arrow.up.to.line"], fallback: "arrow.up")
        case .centerVertically: return alignVerticalCenter
        case .bottom: return symbol(["align.vertical.bottom", "arrow.down.to.line"], fallback: "arrow.down")
        }
    }
}

/// 六向对齐（Task 13a Ruling Z）：**单轴**语义——每项只动一个轴，另一轴不变。
/// Task 12 的 `onAlign: (Int, Int) -> Void` 里水平居中与垂直居中都发 (0, 0)，分不开；
/// 组件先算出本枚举再回调，模型 `alignTransform(_:)` 据此只写一个轴。
enum InspectorAlignment: CaseIterable {
    case left, centerHorizontally, right, top, centerVertically, bottom
}

// MARK: - 共用小图标钮

/// 行尾图标钮（plain 样式 + 置灰透明度 + 悬停说明）。置灰用显式 opacity：plain 样式下
/// `.disabled` 的默认淡化不可靠，且须与 OmiTileLabel 的 0.35 一致。
private struct InspectorIconButton: View {
    let symbol: String
    let help: String
    var tint: Color? = nil
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tint ?? OmiStyle.faintText)
                .frame(width: 18, height: 18)
                .opacity(isEnabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(LocalizedStringKey(help))
    }
}

// MARK: - 步进数值域

/// 02.png 式步进数值域：深底圆角小域（数值文本，等宽字体、居中）+ 右缘独立小步进器
/// （上 / 下双箭头，各一颗 `Button`）。无状态展示组件——值由调用方传入，键入与步进都只经
/// `onCommit` 回传。
///
/// - 显示：`String(format: format, value)`（如 `"%.0f%%"` / `"%.1f°"`）。
/// - 步进：`value ± step`，越界钳到 `range`；不做按住连发。
/// - 键入（增强）：点数值文本进入编辑态 → `TextField`（预填去掉单位后的数字），回车 / 失焦提交，
///   Esc 取消；解析不出的输入静默丢弃。能否在主面板拿到键盘焦点待 Task 13 真机验证。
/// - 编辑态的两条不依赖焦点的出口（手建窗族里 `onAppear { isFocused = true }` 可能被静默丢弃——
///   回车 / Esc / 失焦三条路都到不了，显示数值的 `Button` 又已被 if/else 拆掉）：「确定」钮用草稿提交
///   并退出；步进钮丢弃草稿、退出，再按已提交的值步进。两条都只是 `Button`。
struct CapcutNumberField: View {
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: String
    let onCommit: (Double) -> Void

    /// 编辑态（点数值文本进入；回车 / 失焦提交，Esc 取消）。
    @State private var isEditing = false
    @State private var draft = ""
    @FocusState private var isFocused: Bool

    /// 定宽（数值域不随位数跳动；右栏约 350–400pt 时两颗并排放得平）。
    static let valueWidth: CGFloat = 52
    static let stepperWidth: CGFloat = 14
    static let height: CGFloat = 18
    private static let gap: CGFloat = 2
    private static let cornerRadius: CGFloat = 5
    private static let valueFont = Font.system(.caption2, design: .monospaced)
    /// 面板底色（`OmiStyle.cardBackground` = controlBackgroundColor）与窗口底在深浅两色下同值，
    /// 当不了「深底」；改用 primary 半透明铺底——浅色下比白面板略深、深色下比 #1E1E1E 略浅，
    /// 两色下都读成「输入域」（与 `OmiStyle.subtleText` 的 primary.opacity 同一手法）。
    static let fieldBackground = Color.primary.opacity(0.06)
    static let stepperBackground = Color.primary.opacity(0.12)

    init(value: Double, range: ClosedRange<Double>, step: Double, format: String,
         onCommit: @escaping (Double) -> Void) {
        self.value = value
        self.range = range
        self.step = step
        self.format = format
        self.onCommit = onCommit
    }

    var body: some View {
        HStack(spacing: Self.gap) {
            if isEditing {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .font(Self.valueFont)
                    .multilineTextAlignment(.center)
                    .focused($isFocused)
                    .onAppear { isFocused = true }
                    .onSubmit { commitDraft() }
                    .onExitCommand { cancelEditing() }
                    .onChange(of: isFocused) { focused in if !focused { commitDraft() } }
                    .frame(width: Self.valueWidth, height: Self.height)
                    .background(fieldShape.fill(Self.fieldBackground))
                confirmButton
            } else {
                Button(action: beginEditing) {
                    Text(displayString)
                        .font(Self.valueFont)
                        .lineLimit(1)
                        .frame(width: Self.valueWidth, height: Self.height)
                        .background(fieldShape.fill(Self.fieldBackground))
                }
                .buttonStyle(.plain)
                .help("键入数值")
            }
            VStack(spacing: 0) {
                stepperButton("chevron.up", help: "增加") { stepperStep(+1) }
                stepperButton("chevron.down", help: "减少") { stepperStep(-1) }
            }
            .frame(width: Self.stepperWidth, height: Self.height)
            .background(fieldShape.fill(Self.stepperBackground))
        }
    }

    private var fieldShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    }

    private var displayString: String { String(format: format, value) }

    private func beginEditing() {
        draft = Self.numericOnly(displayString)
        isEditing = true
    }

    /// 提交草稿；`isEditing` 守门保证回车后视图拆掉时的失焦回调不会二次提交。
    private func commitDraft() {
        guard isEditing else { return }
        isFocused = false
        isEditing = false
        guard let parsed = Self.parse(draft) else { return }
        commit(parsed)
    }

    private func cancelEditing() {
        isFocused = false
        isEditing = false
    }

    private func commit(_ proposed: Double) {
        onCommit(min(max(proposed, range.lowerBound), range.upperBound))
    }

    private func stepped(_ direction: Int) -> Double {
        Self.snap(value + Double(direction) * step)
    }

    /// 编辑态下点步进：先退出编辑态（丢弃草稿），再按**已提交的** `value` 步进。焦点请求落空时
    /// （`isFocused` 恒 false，回车 / 失焦提交都到不了）这是数值域的出口；也免得留下「真实值已变、
    /// 输入框还显示旧草稿、回车又覆盖回去」的状态。
    private func stepperStep(_ direction: Int) {
        cancelEditing()
        commit(stepped(direction))
    }

    /// 「确定」钮（仅编辑态，输入框与步进器之间）：用草稿提交并退出——不依赖键盘焦点的提交路径。
    private var confirmButton: some View {
        Button(action: commitDraft) {
            Image(systemName: "checkmark")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(OmiStyle.accent)
                .frame(width: Self.stepperWidth, height: Self.height)
        }
        .buttonStyle(.plain)
        .background(fieldShape.fill(Self.stepperBackground))
        .help("确定")
    }

    private func stepperButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 7, weight: .semibold))
                .foregroundStyle(OmiStyle.subtleText)
                .frame(width: Self.stepperWidth, height: Self.height / 2)
        }
        .buttonStyle(.plain)
        .help(LocalizedStringKey(help))
    }

    /// 宽松解析：剔掉单位等非数字字符（"100%" → 100；"0.0°" → 0.0），剩余不是数则 nil。
    private static func parse(_ text: String) -> Double? {
        Double(numericOnly(text))
    }

    private static func numericOnly(_ text: String) -> String {
        text.filter { "0123456789+-.eE".contains($0) }
    }

    /// 吸掉浮点步进噪声（0.1 + 0.1 + 0.1 ≠ 0.3）：免得「上一步再下一步」回不到原点，
    /// 让 isDefault / 重置置灰判断失真。
    private static func snap(_ x: Double) -> Double {
        (x * 1e9).rounded() / 1e9
    }
}

// MARK: - 属性行

/// 02.png 属性行：定宽标签 + content（占满余宽、左对齐）+ 行尾四颗钮（Ruling Q 顺序）：
/// `↺ 重置`（isDefault 时置灰）· `‹ 前一帧`（该方向无帧则置灰）· `◇ 关键帧开关`（播放头处有帧
/// → 实心 + 强调色）· `› 后一帧`（无则置灰）。纯视图：只吃回调与值。
struct PropertyRow<Content: View>: View {
    let label: String
    let isDefault: Bool
    let keyframeAtPlayhead: Bool
    let hasPrevious: Bool
    let hasNext: Bool
    let onReset: () -> Void
    let onToggleKeyframe: () -> Void
    let onPreviousKeyframe: () -> Void
    let onNextKeyframe: () -> Void
    let content: Content

    /// 标签列定宽（02.png 约 4 个汉字宽；「等比缩放」刚好放平）。
    // 泛型类型不许有静态存储属性——用计算属性承载常量。
    static var labelWidth: CGFloat { 52 }
    private static var spacing: CGFloat { 8 }

    init(label: String, isDefault: Bool, keyframeAtPlayhead: Bool,
         hasPrevious: Bool = false, hasNext: Bool = false,
         onReset: @escaping () -> Void, onToggleKeyframe: @escaping () -> Void,
         onPreviousKeyframe: @escaping () -> Void, onNextKeyframe: @escaping () -> Void,
         @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.isDefault = isDefault
        self.keyframeAtPlayhead = keyframeAtPlayhead
        self.hasPrevious = hasPrevious
        self.hasNext = hasNext
        self.onReset = onReset
        self.onToggleKeyframe = onToggleKeyframe
        self.onPreviousKeyframe = onPreviousKeyframe
        self.onNextKeyframe = onNextKeyframe
        self.content = content()
    }

    var body: some View {
        HStack(spacing: Self.spacing) {
            // 标签由调用方以 String 传入（非字面量）——显式走本地化表，否则英文环境恒显示中文。
            Text(LocalizedStringKey(label))
                .font(.caption)
                .foregroundStyle(OmiStyle.subtleText)
                .lineLimit(1)
                .frame(width: Self.labelWidth, alignment: .leading)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
            trailingControls
        }
        .frame(minHeight: CapcutNumberField.height)
    }

    private var trailingControls: some View {
        HStack(spacing: 2) {
            InspectorIconButton(symbol: "arrow.uturn.backward.circle", help: "重置",
                                isEnabled: !isDefault, action: onReset)
            InspectorIconButton(symbol: "chevron.left", help: "上一关键帧",
                                isEnabled: hasPrevious, action: onPreviousKeyframe)
            InspectorIconButton(
                symbol: keyframeAtPlayhead ? ZoomInspectorSymbols.keyframeFill : ZoomInspectorSymbols.keyframeOutline,
                help: "添加 / 移除关键帧",
                tint: keyframeAtPlayhead ? OmiStyle.accent : nil,
                action: onToggleKeyframe)
            InspectorIconButton(symbol: "chevron.right", help: "下一关键帧",
                                isEnabled: hasNext, action: onNextKeyframe)
        }
    }
}

// MARK: - 六向对齐条

/// 02.png 对齐条：一条圆角底上左起六向对齐（左 / 水平居中 / 右 / 顶 / 垂直居中 / 底）+ 竖分隔 +
/// 右端两颗置灰「分布」钮（保留占位，`.help` 注明未实现）。
/// `onAlign` 回调 `InspectorAlignment`（Ruling Z，单轴语义）：组件先算出枚举再回调，
/// 模型 `alignTransform(_:)` 只写一个轴。分布钮的 `alignment` 为 nil、动作留空——与 `onAlign`
/// 解耦，免得日后有人把置灰翻开后静默变成「居中」。
struct AlignmentButtonRow: View {
    let onAlign: (InspectorAlignment) -> Void

    private struct Item: Identifiable {
        let symbol: String
        let help: String
        /// 对齐方向；nil = 不接 `onAlign`（分布占位钮，动作留空）。
        var alignment: InspectorAlignment? = nil
        var isEnabled = true
        var id: String { help }
    }

    private static let items: [Item] = [
        Item(symbol: ZoomInspectorSymbols.alignmentSymbol(for: .left), help: "左对齐", alignment: .left),
        Item(symbol: ZoomInspectorSymbols.alignmentSymbol(for: .centerHorizontally),
             help: "水平居中", alignment: .centerHorizontally),
        Item(symbol: ZoomInspectorSymbols.alignmentSymbol(for: .right), help: "右对齐", alignment: .right),
        Item(symbol: ZoomInspectorSymbols.alignmentSymbol(for: .top), help: "顶对齐", alignment: .top),
        Item(symbol: ZoomInspectorSymbols.alignmentSymbol(for: .centerVertically),
             help: "垂直居中", alignment: .centerVertically),
        Item(symbol: ZoomInspectorSymbols.alignmentSymbol(for: .bottom), help: "底对齐", alignment: .bottom),
    ]

    private static let distributeItems: [Item] = [
        Item(symbol: ZoomInspectorSymbols.distributeHorizontal, help: "水平等间距分布：暂未实现",
             isEnabled: false),
        Item(symbol: ZoomInspectorSymbols.distributeVertical, help: "垂直等间距分布：暂未实现",
             isEnabled: false),
    ]

    private static let height: CGFloat = 22

    init(onAlign: @escaping (InspectorAlignment) -> Void) {
        self.onAlign = onAlign
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Self.items) { item in
                alignButton(item)
            }
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1, height: Self.height - 8)
                .padding(.horizontal, 2)
            ForEach(Self.distributeItems) { item in
                alignButton(item)
            }
        }
        .frame(height: Self.height)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.06)))
    }

    private func alignButton(_ item: Item) -> some View {
        Button {
            // 分布钮 alignment 为 nil → 动作留空（即便日后被翻开也不会误触对齐）
            guard let alignment = item.alignment else { return }
            onAlign(alignment)
        } label: {
            Image(systemName: item.symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(OmiStyle.subtleText)
                .frame(maxWidth: .infinity)
                .frame(height: Self.height)
                .opacity(item.isEnabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .help(LocalizedStringKey(item.help))
    }
}
