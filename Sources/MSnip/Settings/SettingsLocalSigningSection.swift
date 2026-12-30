import AppKit
import Foundation
import MSnipCore

/// 设置「通用」页「系统权限」卡片与本机固定证书（升级免重授权限）入口
extension TranslationSettingsWindow {
    enum SigningRowState {
        case available
        case enabled(canRemove: Bool)
        case removed(canEnable: Bool)

        static var current: Self? {
            guard LocalCertificateSigner.isLocalCertificateSigned else {
                return LocalCertificateSigner.canOfferOneClickEnable ? .available : nil
            }
            guard LocalCertificateSigner.isUsingManagedLocalSigner else { return .enabled(canRemove: false) }
            if LocalCertificateSigner.hasInstalledLocalSignerInKeychain() { return .enabled(canRemove: true) }
            return .removed(canEnable: LocalCertificateSigner.canReplaceCurrentBundle)
        }
    }

    @inline(never)
    func buildPermissionsCard(y: CGFloat, cardX: CGFloat, cardW: CGFloat, in content: NSView,
                              signing: SigningRowState? = SigningRowState.current) -> GeekCardView {
        let permCard = makeSettingsCard(title: L("系统权限"), rows: signing == nil ? 2 : 3, y: y, cardX: cardX, cardW: cardW, in: content)

        screenPermRow = addPermissionStatusRow(0, cardW: cardW, tip: nil, in: permCard)
        screenPermBtn = addPermissionActionBtn(0, cardW: cardW, title: L("前往开启"), style: .accent, in: permCard) { [weak self] in
            self?.onOpenPermissionGuide?(.screenRecording)
        }
        axPermRow = addPermissionStatusRow(1, cardW: cardW, tip: L("用于窗口与控件自动吸附、选区读取与划词工具条、译文一键回填，以及编辑器内置终端粘贴适配"), in: permCard)
        axPermBtn = addPermissionActionBtn(1, cardW: cardW, title: L("前往开启"), style: .subtle, in: permCard) { [weak self] in
            self?.onOpenPermissionGuide?(.accessibility)
        }

        if let signing {
            let row = addPermissionStatusRow(2, cardW: cardW, tip: L("配置本机固定证书，后续应用内更新自动保留系统权限"), in: permCard)
            let action = GeekButton(title: "")
            action.wantsLayer = true
            action.autoresizingMask = [.minXMargin]
            permCard.addSubview(action)
            updateSigningRow(row, action: action, state: signing)
        }
        return permCard
    }

    /// 首次显示和移除证书后走同一套布局，避免旧的移除操作或分隔线留在行内。
    @inline(never)
    func updateSigningRow(_ row: GeekCustomDrawView, action: GeekButton, state: SigningRowState) {
        let detail: String
        let color: NSColor
        let canAct: Bool
        switch state {
        case .available:
            detail = ""
            color = GeekTheme.amber
            canAct = true
        case .enabled(let canRemove):
            detail = L("已开启")
            color = GeekTheme.emerald
            canAct = canRemove
        case .removed(let canEnable):
            detail = L("证书已移除")
            color = canEnable ? GeekTheme.amber : GeekTheme.inkMuted
            canAct = canEnable
        }
        action.isEnabled = canAct
        action.isHidden = !canAct
        if !canAct {
            action.onClick = nil
        } else if case .enabled = state {
            action.title = L("移除证书")
            action.style = .dangerGhost
            action.onClick = { [weak self, weak row, weak action] in
                guard let self, let row, let action else { return }
                self.confirmSigningRemoval(row, action: action)
            }
        } else {
            action.title = L("一键开启")
            action.style = .subtle
            bindOneClickEnable(action)
        }
        GeekDotLabel.update(row, dotColor: color, text: L("升级免重授权限"), detail: detail, action: canAct ? action : nil)
    }

    private func confirmSigningRemoval(_ row: GeekCustomDrawView, action: GeekButton) {
        autoClose.cancel(); autoCloseGraceToken &+= 1; isSuppressingAutoClose = true
        let started = LocalCertificateSigner.confirmAndRemoveLocalSigner { [weak self, weak row, weak action] removed in
            guard let self else { return }
            if removed, let row, let action {
                self.updateSigningRow(row, action: action, state: .removed(canEnable: LocalCertificateSigner.canReplaceCurrentBundle))
            } else {
                action?.isEnabled = true
            }
            self.beginShowingAutoCloseGrace(duration: 0.18)
        }
        if started {
            action.isEnabled = false
        } else {
            beginShowingAutoCloseGrace(duration: 0.18)
        }
    }

    @inline(never)
    private func bindOneClickEnable(_ btn: GeekButton) {
        btn.onClick = { [weak self, weak btn] in
            guard let self, let btn else { return }
            self.autoClose.cancel(); self.autoCloseGraceToken &+= 1; self.isSuppressingAutoClose = true
            let started = LocalCertificateSigner.confirmAndStartOneClickEnable { [weak self, weak btn] busy in
                guard let self, let btn else { return }
                btn.isEnabled = !busy
                btn.title = busy ? L("配置中…") : L("一键开启")
                // 标题宽度变化时固定右缘，保留证书状态的空间。
                let w = btn.widthFitting(atLeast: 84)
                btn.frame = NSRect(x: btn.frame.maxX - w, y: btn.frame.minY, width: w, height: 28)
                if !busy { self.beginShowingAutoCloseGrace(duration: 0.18) }
            }
            if !started {
                self.beginShowingAutoCloseGrace(duration: 0.18)
            }
        }
    }

    @inline(never)
    private func addPermissionStatusRow(_ idx: Int, cardW: CGFloat, tip: String?, in card: GeekCardView) -> GeekCustomDrawView {
        let rowY = 44 * CGFloat(idx)
        if idx > 0 { card.addHairline(atY: rowY) }
        let v = GeekCustomDrawView(frame: NSRect(x: 16, y: rowY, width: cardW - 32, height: 44), flipped: true)
        v.autoresizingMask = [.width]
        v.toolTip = tip
        card.addSubview(v)
        return v
    }

    @inline(never)
    private func addPermissionActionBtn(
        _ idx: Int,
        cardW: CGFloat,
        title: String,
        style: GeekButton.Style,
        in card: GeekCardView,
        action: @escaping () -> Void
    ) -> GeekButton {
        let b = GeekButton(title: title, style: style)
        let w: CGFloat = 84
        b.frame = NSRect(x: cardW - 16 - w, y: 44 * CGFloat(idx) + 8, width: w, height: 28)
        b.autoresizingMask = [.minXMargin]
        b.onClick = action
        card.addSubview(b)
        return b
    }
}
