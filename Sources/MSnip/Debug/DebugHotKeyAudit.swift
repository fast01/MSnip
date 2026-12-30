#if DEBUG
import AppKit
import Carbon
import MSnipCore

extension DebugSettingsPersistenceAudit {
    /// 排入主队列哨兵并驱动主 RunLoop 直至哨兵执行，避免本机嵌套 RunLoop 下固定等待不足导致审计偶发失败。
    private static func drainMainQueue() {
        final class Flag { var done = false }
        let flag = Flag()
        DispatchQueue.main.async { flag.done = true }
        let deadline = Date(timeIntervalSinceNow: 2.0)
        while !flag.done && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
    }

    /// 真实路由，系统端口与 Carbon 注册由内存驱动，不能影响本机热键。
    static func auditHotKeyFallback() -> [String] {
        var receive: InputEventTap.Receiver?
        var permitted = true
        var installations = 0
        let access = InputEventAccess(accessibility: { true }, postEvents: { permitted })
        let tap = InputEventTap(.hotKey, access: access) { _, _, callback in
            installations += 1
            receive = callback
            return (resume: { true }, close: { receive = nil })
        }
        var carbon: KeyCombo?
        let manager = HotKeyManager(tap: tap) { combo, _ in
            carbon = combo
            return (OSStatus(eventHotKeyExistsErr), nil)
        }
        var triggered: [GlobalHotKeyAction] = []
        manager.delivery.onTrigger = { triggered.append($0) }
        var config = AppConfig()
        config.forcePriorityHotKeys = true
        let binding = KeyCombo(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(cmdKey | shiftKey))
        for action in GlobalHotKeyAction.allCases {
            config.setGlobalCombo(action == .capture ? binding : nil, for: action)
        }
        manager.apply(config: config)
        guard manager.isPriorityTapActive, carbon == nil, let down = receive,
              let key = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true)
        else { return ["Hotkey routing setup failed"] }
        key.flags = []
        guard !down(.keyDown, key) else { return ["Unbound key was consumed"] }
        key.flags = [.maskCommand, .maskShift]
        guard down(.keyDown, key) else { return ["Bound key was not handled"] }
        permitted = false
        _ = down(.tapDisabledByTimeout, key)
        guard !down(.keyDown, key) else { return ["Disabled tap consumed a key"] }
        drainMainQueue()
        guard triggered == [.capture], !manager.isPriorityTapActive,
              carbon == binding, manager.failedActions == [.capture] else {
            return ["Hotkey must fall back to Carbon and report a conflicting binding"]
        }
        permitted = true
        manager.apply(config: config)
        guard manager.isPriorityTapActive, manager.failedActions.isEmpty, !down(.keyDown, key),
              installations == 2, let restored = receive else {
            return ["Reauthorization must restore priority hotkeys exactly once"]
        }
        _ = restored(.tapDisabledByUserInput, key)
        drainMainQueue()
        manager.apply(config: config)
        guard manager.isTapSuspended, !manager.isPriorityTapActive, installations == 2 else {
            return ["Reapplying settings restored a tap disabled by the user"]
        }
        config.forcePriorityHotKeys = false
        manager.apply(config: config)
        config.forcePriorityHotKeys = true
        manager.apply(config: config)
        guard manager.isPriorityTapActive, installations == 3 else {
            return ["Explicitly enabling priority hotkeys must start a fresh tap"]
        }
        return []
    }

    /// 只向内存端口交付事件。热键中只有修饰键需要双击时，普通快捷键仍由 Carbon 接收。
    static func auditModifierHotKeys() -> [String] {
        var canPost = false
        let access = InputEventAccess(accessibility: { true }, postEvents: { canPost })
        var port: (mask: CGEventMask, options: CGEventTapOptions, receive: InputEventTap.Receiver)?
        let tap = InputEventTap(.hotKey, access: access) { mask, options, receive in
            port = (mask, options, receive)
            return (resume: { true }, close: { port = nil })
        }
        var carbon: [KeyCombo] = [], triggered: [GlobalHotKeyAction] = []
        let manager = HotKeyManager(tap: tap) { combo, _ in
            carbon.append(combo)
            return (OSStatus(eventHotKeyExistsErr), nil)
        }
        manager.delivery.onTrigger = { triggered.append($0) }
        var config = AppConfig()
        for action in GlobalHotKeyAction.allCases { config.setGlobalCombo(nil, for: action) }
        let single = KeyCombo(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(cmdKey))
        config.setGlobalCombo(single, for: .capture)
        config.setGlobalCombo(KeyCombo.modifierDoubleTap(carbonModifier: UInt32(cmdKey)), for: .textTranslate)
        manager.apply(config: config, tapPolicy: .listenOnly)
        let interrupts: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        guard let passive = port, passive.options == .listenOnly, !manager.isPriorityTapActive, carbon == [single],
              (interrupts + [.flagsChanged]).allSatisfy({ passive.mask & (1 << $0.rawValue) != 0 }),
              let key = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true),
              let command = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Command), keyDown: true)
        else { return ["Modifier hotkeys need a read-only tap without PostEvent and Carbon for regular shortcuts"] }
        key.flags = .maskCommand
        func press(_ interrupt: CGEventType? = nil) -> Bool {
            command.flags = .maskCommand
            if passive.receive(.flagsChanged, command) { return false }
            if let interrupt, passive.receive(interrupt, key) { return false }
            command.flags = []
            return !passive.receive(.flagsChanged, command)
        }
        for event in interrupts {
            guard press(), press(event) else { return ["Modifier tap consumed an input event"] }
        }
        drainMainQueue()
        guard triggered.isEmpty, tap.isActive else { return ["Interrupted modifier taps must cancel without stopping the tap"] }
        guard press(), press() else { return ["Clean modifier taps must pass through"] }
        drainMainQueue()
        guard triggered == [.textTranslate] else { return ["A clean modifier double tap must dispatch once"] }

        canPost = true
        carbon.removeAll()
        config.forcePriorityHotKeys = true
        manager.apply(config: config)
        guard let priority = port, priority.options == .defaultTap, manager.isPriorityTapActive,
              carbon.isEmpty, priority.receive(.keyDown, key) else { return ["Priority shortcuts must consume their key"] }
        config.forcePriorityHotKeys = false
        var doubleCombo = single
        doubleCombo.isDoubleTap = true
        config.setGlobalCombo(doubleCombo, for: .capture)
        manager.apply(config: config)
        guard let combo = port, combo.options == .defaultTap, carbon.isEmpty,
              !combo.receive(.keyDown, key), combo.receive(.keyDown, key) else {
            return ["Double shortcuts must consume only the second press"]
        }
        drainMainQueue()
        guard triggered == [.textTranslate, .capture, .capture] else { return ["Missing or duplicate active hotkey"] }
        config.setGlobalCombo(single, for: .capture)
        manager.apply(config: config)
        guard port?.options == .listenOnly, carbon == [single], !priority.receive(.keyDown, key) else {
            return ["Removing the last active binding must restore read-only monitoring and Carbon"]
        }
        config.setGlobalCombo(nil, for: .textTranslate)
        config.forcePriorityHotKeys = true
        carbon.removeAll()
        manager.apply(config: config, tapPolicy: .listenOnly)
        guard port == nil, carbon == [single], !manager.isPriorityTapActive else {
            return ["A read-only permission refresh must not install an active tap"]
        }
        config.setGlobalCombo(KeyCombo.modifierDoubleTap(carbonModifier: UInt32(optionKey)), for: .capture)
        canPost = false
        manager.apply(config: config)
        guard port?.options == .listenOnly, !manager.isPriorityTapActive else {
            return ["Priority override must not intercept when only a modifier is bound"]
        }
        return []
    }
}
#endif
