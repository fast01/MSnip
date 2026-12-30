import AppKit
import MSnipCore

/// 打码组共用的模式和纯色色板。用可聚焦的按钮，让旁白和键盘也能选色。
@MainActor
final class RedactionControls {
    private let tools: [ToolKind] = [.mosaic, .gaussianBlur, .solidRedaction]
    private let colors = [RGBAColor(0, 0, 0), RGBAColor(255, 255, 255)]
    private var modes: [GeekCustomDrawView] = []
    private var swatches: [GeekCustomDrawView] = []
    private var customColor: RGBAColor?
    private var current = RGBAColor(0, 0, 0)
    private(set) var picker: CollageColorPickerPopover?

    init(in bar: ToolbarSubbarView) {
        func button(_ label: String) -> GeekCustomDrawView {
            let view = GeekCustomDrawView(allowWindowDrag: false, tracksHover: true, pointingHandCursor: true)
            view.exposeButton(label)
            view.onHoverChanged = { [weak view] hovered in
                guard let view else { return }
                if hovered { FloatingTooltipHUD.show(label, anchorRectInView: view.bounds, of: view) }
                else { FloatingTooltipHUD.hide(for: view) }
            }
            bar.addSubview(view)
            return view
        }
        for tool in tools {
            let tip: String
            switch tool {
            case .mosaic: tip = L("像素马赛克 (M)")
            case .gaussianBlur: tip = L("高斯毛玻璃 (⇧M)")
            default: tip = tool.title
            }
            let view = button(tip)
            view.onDraw = { view, ctx, rect in
                ToolbarView.drawButtonBg(ctx: ctx, rect: rect, active: view.isToggledOn, hovered: view.isHovered)
                ToolbarView.drawToolbarIcon(tool.sfSymbolName, in: rect, baseSize: 13, alpha: 0.96,
                                            tint: view.isToggledOn ? ToolbarView.accentBlue : ToolbarView.inkDark)
            }
            view.onClick = { [weak bar] in bar?.onAction?(.selectTool(tool)) }
            modes.append(view)
        }
        for color in colors {
            let view = button(color.r == 0 ? L("纯黑") : L("纯白"))
            view.onDraw = { view, ctx, rect in
                ToolbarSubbarView.drawSwatch(color, selected: view.isToggledOn, hovered: view.isHovered, rect: rect, in: ctx)
            }
            view.onClick = { [weak bar] in bar?.onAction?(.selectColor(color)) }
            swatches.append(view)
        }
        let custom = button(L("自定义遮挡颜色"))
        custom.onDraw = { [weak self] view, ctx, rect in
            let selected = self?.customColor.map { CollageColorPickerPopover.Selection.solid($0) }
            ctx.saveGState()
            ctx.translateBy(x: 3, y: 3)
            ctx.scaleBy(x: 0.75, y: 0.75)
            CollageQuickFillRow.drawCustomFillButton(custom: selected, hovered: view.isHovered, ctx: ctx,
                                                    bounds: CGRect(x: 0, y: 0, width: 24, height: 24))
            ctx.restoreGState()
            GeekTheme.drawText(L("自定义"), in: CGRect(x: 24, y: 0, width: rect.width - 24, height: rect.height),
                               font: Self.font, color: view.isHovered ? ToolbarView.accentBlue : ToolbarView.inkDark)
        }
        custom.onClick = { [weak self, weak custom, weak bar] in
            guard let self, let custom else { return }
            FloatingTooltipHUD.hide(for: custom)
            let picker = CollageColorPickerPopover()
            self.closePicker()
            self.picker = picker
            picker.showSolid(anchoredTo: custom, color: self.current) { [weak bar] color in
                guard bar?.activeTool == .solidRedaction else { return }
                bar?.onAction?(.selectColor(color))
            }
        }
        swatches.append(custom)
    }

    private static let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)

    func closePicker() {
        picker?.closeIfShown()
        picker = nil
    }

    func hide() {
        closePicker()
        for view in modes + swatches { view.isHidden = true }
    }

    func layoutModes(_ tool: ToolKind, x: inout CGFloat) {
        for (index, view) in modes.enumerated() {
            view.isHidden = false
            view.frame = CGRect(x: x, y: 4, width: 25, height: 24)
            view.isToggledOn = tool == tools[index]
            view.setAccessibilityValue(view.isToggledOn ? L("已选择") : nil)
            x += 26
        }
        if tool != .solidRedaction {
            closePicker()
            for view in swatches { view.isHidden = true }
        }
    }

    func layoutColors(_ color: RGBAColor, x: inout CGFloat) {
        current = color
        customColor = colors.contains(color) ? nil : color
        for (index, view) in swatches.enumerated() {
            let custom = index == colors.count
            let width = custom ? ceil(GeekTheme.measureTextWidth(L("自定义"), font: Self.font)) + 29 : 23
            view.isHidden = false
            view.frame = CGRect(x: x, y: 4, width: width, height: 24)
            view.isToggledOn = custom ? customColor != nil : colors[index] == color
            view.setAccessibilityValue(view.isToggledOn ? color.formatted(as: .hex) : nil)
            view.needsDisplay = true
            x += width
        }
    }
}
