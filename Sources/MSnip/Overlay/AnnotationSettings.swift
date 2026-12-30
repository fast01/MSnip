import AppKit
import MSnipCore

/// 仅用于普通截图的新选区。空白画布没有可擦除的标注。
enum CaptureToolPreference: Equatable {
    case none, lastUsed, fixed(ToolKind)

    static let choices: [Self] = [.none, .lastUsed] + ToolKind.allCases.filter { $0 != .eraser }.map(Self.fixed)

    // 固定工具与 lastTool 共用稳定编号，不能保存菜单下标（文字的编号为 0）。
    var storedValue: Int {
        switch self {
        case .none: -1
        case .lastUsed: -2
        case .fixed(let tool): tool.rawValue
        }
    }

    var title: String {
        switch self {
        case .none: L("无（默认）")
        case .lastUsed: L("上次使用的工具")
        case .fixed(.step): L("步骤序号 (7)")
        case .fixed(let tool): tool.title
        }
    }

    func resolved(lastTool: ToolKind?) -> ToolKind? {
        switch self {
        case .none: nil
        case .lastUsed: lastTool == .eraser ? nil : lastTool
        case .fixed(let tool): tool
        }
    }
}

/// 同组图标恢复最后一次明确选择的工具，不从选中的旧图形推断。
struct AnnotationToolChoices: Equatable {
    var shape: ToolKind = .rect
    var brush: ToolKind = .pen
    var redaction: ToolKind = .mosaic

    mutating func remember(_ tool: ToolKind) {
        switch tool {
        case .rect, .ellipse, .spotlight: shape = tool
        case .pen, .highlighter, .line: brush = tool
        case .mosaic, .gaussianBlur, .solidRedaction: redaction = tool
        default: break
        }
    }
}

struct AnnotationDefaults: Equatable {
    var style = AnnotationStyle(fontSize: 19, mosaicBlockSize: 9)
    var tools = AnnotationToolChoices()
    var lastTool: ToolKind?
}

/// 每个应用控制器持有一份。画布只在用户操作时提交相应字段，避免多个编辑窗口互相覆盖。
@MainActor
final class AnnotationSettings {
    private(set) var value: AnnotationDefaults
    var onChange: ((AnnotationDefaults) -> Void)?

    init(_ initial: AnnotationDefaults = AnnotationDefaults()) { value = initial }

    func restore(_ saved: AnnotationDefaults) { value = saved }

    func select(_ tool: ToolKind?) {
        guard let tool, tool != value.lastTool else { return }
        value.lastTool = tool
        value.tools.remember(tool)
        onChange?(value)
    }

    func apply(_ action: ToolbarView.Action, for tool: ToolKind?, style: inout AnnotationStyle,
               document: inout AnnotationDocument, selected: Int?) {
        var saved = value.style
        var editObject = true
        switch action {
        case .selectStroke(let step):
            guard tool != .solidRedaction else { return }
            style.setSize(step, for: tool)
            saved.setSize(step, for: tool)
        case .selectColor(let color):
            if tool == .solidRedaction {
                style.redactionColor = color
                saved.redactionColor = style.redactionColor
            } else {
                style.color = color
                saved.color = color
            }
        case .toggleTextCapsule:
            style.textCapsule.toggle()
            saved.textCapsule = style.textCapsule
            editObject = tool == .text
        case .selectArrowStyle(let arrow):
            style.arrowStyle = arrow
            saved.arrowStyle = arrow
            editObject = tool == .arrow
        case .selectShapeStyle(let shape):
            style.shapeStyle = shape
            saved.shapeStyle = shape
            editObject = tool == .rect || tool == .ellipse
        case .toggleDashed:
            style.dashed.toggle()
            saved.dashed = style.dashed
            editObject = tool == .line || tool == .arrow
        case .togglePolyline:
            style.polyline.toggle()
            saved.polyline = style.polyline
            editObject = tool == .line || tool == .arrow
        default: return
        }
        if saved != value.style {
            value.style = saved
            onChange?(value)
        }
        guard editObject, let selected, document.objects.indices.contains(selected) else { return }
        document.modifyWithHistory(at: selected) { item in
            switch action {
            case .selectStroke: item.resize(like: style)
            case .selectColor:
                if tool == .solidRedaction { item.style.redactionColor = style.redactionColor }
                else { item.style.color = style.color }
            case .toggleTextCapsule:
                item.style.textCapsule = style.textCapsule
                item.resize(like: style)
            case .selectArrowStyle: item.style.arrowStyle = style.arrowStyle
            case .selectShapeStyle: item.style.shapeStyle = style.shapeStyle
            case .toggleDashed: item.style.dashed = style.dashed
            case .togglePolyline: item.style.polyline = style.polyline
            default: break
            }
        }
    }
}
