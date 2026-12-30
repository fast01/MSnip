import AppKit
import Carbon
import CoreGraphics
import Foundation
import MSnipCore

/// 三种系统回调只交付动作，监听器及其可变状态不跨队列。下一轮主线程才执行，避免重入按键处理。
@MainActor
final class HotKeyDelivery {
    var onTrigger: ((GlobalHotKeyAction) -> Void)?

    nonisolated init() {}

    nonisolated func enqueue(_ action: GlobalHotKeyAction) {
        DispatchQueue.onMain { [weak self] in
            guard !InputEventAccess.shared.applicationReplaced else { return }
            self?.onTrigger?(action)
        }
    }
}

/// 双模全局快捷键管理器（同时原生支持单次快捷键、双击修饰键 `⌘⌘ / ⌥⌥` 与双击组合键 `⌘C ×2`）：
/// - 单次常规模式：零权限、零开销的 Carbon `RegisterEventHotKey`；
/// - 强制优先接管模式 / 双击组合键：`CGEventTap` 监听（双击组合键放行首击不干扰正常复制，仅在连按第二击时触发动作）；
/// - 只有双击修饰键需要监听时使用只读 `CGEventTap`，不可用时回退到 `NSEvent`。
final class HotKeyManager {
    private static let signature: OSType = 0x4D53_4E50 // 'MSNP'

    let delivery = HotKeyDelivery()
    private(set) var isPriorityTapActive: Bool = false
    private(set) var failedActions: [GlobalHotKeyAction] = []
    /// 绑定了双击组合键（如 `⌘C ×2`）但尚未授予辅助功能权限时记录，供设置页精准提示
    private(set) var needsAccessibilityActions: [GlobalHotKeyAction] = []

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    typealias RegisterHotKey = (KeyCombo, EventHotKeyID) -> (OSStatus, EventHotKeyRef?)
    private let register: RegisterHotKey
    private let priorityTap: HotKeyEventTapEngine
    private var lastPriority = false
    var isTapSuspended: Bool { priorityTap.tap.isSuspended }
    var onTapFallback: (@MainActor () -> Void)?
    private let fallbackDoubleMonitor = HotKeyFallbackDoubleTapMonitor()

    init(tap: InputEventTap = InputEventTap(.hotKey), register: RegisterHotKey? = nil) {
        priorityTap = HotKeyEventTapEngine(tap: tap)
        self.register = register ?? Self.registerCarbon
        if register == nil { installCarbonHandler() }
        priorityTap.onTrigger = delivery.enqueue
        priorityTap.onFreshCopyBeforeDoubleTap = { beforeCount in
            runOnMain { SelectionTextGrabber.noteFreshUserCopy(beforeChangeCount: beforeCount) }
        }
        fallbackDoubleMonitor.onTrigger = delivery.enqueue
    }

    deinit {
        unregisterAll()
        if let ref = eventHandlerRef {
            RemoveEventHandler(ref)
        }
    }

    /// 权限刷新只能收窄可用范围。实际安装时由 InputEventTap 再核对相应权限。
    enum TapPolicy { case automatic, listenOnly, disabled }

    @MainActor
    func apply(config: AppConfig, tapPolicy: TapPolicy = .automatic) {
        unregisterAll()
        if !config.hotKeysEnabled || (config.forcePriorityHotKeys && !lastPriority) {
            priorityTap.tap.resetSuspension()
        }
        lastPriority = config.forcePriorityHotKeys
        guard config.hotKeysEnabled, !InputEventAccess.shared.applicationReplaced else { return }

        var singleBindings: [(index: Int, action: GlobalHotKeyAction, combo: KeyCombo)] = []
        var prioritySingleMap: [KeyCombo: GlobalHotKeyAction] = [:]
        var doubleModifierMap: [KeyCombo: GlobalHotKeyAction] = [:]
        var doubleComboMap: [KeyCombo: GlobalHotKeyAction] = [:]

        for (index, action) in GlobalHotKeyAction.allCases.enumerated() {
            guard let combo = config.activeCombo(for: action) else { continue }
            if combo.isModifierOnly {
                doubleModifierMap[combo] = action
            } else if combo.isDoubleTap {
                doubleComboMap[combo] = action
            } else {
                singleBindings.append((index, action, combo))
                if config.forcePriorityHotKeys { prioritySingleMap[combo] = action }
            }
        }

        let wantsTap = !prioritySingleMap.isEmpty || !doubleModifierMap.isEmpty || !doubleComboMap.isEmpty
        var tapStarted = false
        if wantsTap {
            tapStarted = tapPolicy != .disabled && priorityTap.start(
                prioritySingles: prioritySingleMap,
                doubleModifiers: doubleModifierMap,
                doubleCombos: doubleComboMap,
                allowInterception: tapPolicy == .automatic
            ) { [weak self] in
                // 仅当前这次注册能收到回退。重新应用时显式跳过 Tap，避免刚停用就尝试重建。
                self?.apply(config: config, tapPolicy: .disabled)
                self?.onTapFallback?()
            }
            if tapStarted && config.forcePriorityHotKeys && !priorityTap.modifiersOnly {
                isPriorityTapActive = true
            } else if !tapStarted && !isTapSuspended && config.forcePriorityHotKeys && !prioritySingleMap.isEmpty {
                MSnipLog.warning(.hotkey, "Priority event tap unavailable; using Carbon hotkeys")
            }
        } else if config.forcePriorityHotKeys {
            isPriorityTapActive = InputEventAccess.shared.canPost
        }

        if !tapStarted {
            if !doubleModifierMap.isEmpty || !doubleComboMap.isEmpty {
                fallbackDoubleMonitor.start(doubleModifiers: doubleModifierMap, localDoubleCombos: doubleComboMap)
            }
            if !doubleComboMap.isEmpty && !AXIsProcessTrusted() {
                needsAccessibilityActions = Array(doubleComboMap.values)
            }
        }

        // 未启用强制优先接管（或 Tap 因未授辅助功能回退）时，所有常规单次热键走 Carbon 注册
        if !isPriorityTapActive {
            for entry in singleBindings {
                let hotKeyID = UInt32(entry.index + 1)
                let eventID = EventHotKeyID(signature: Self.signature, id: hotKeyID)
                let (status, ref) = register(entry.combo, eventID)
                if status == noErr, let ref {
                    hotKeyRefs[hotKeyID] = ref
                } else {
                    if !failedActions.contains(entry.action) { failedActions.append(entry.action) }
                    MSnipLog.warning(.hotkey, "RegisterEventHotKey failed action=\(entry.action.rawValue) status=\(status)")
                }
            }
        }
    }

    func unregisterAll() {
        priorityTap.stop()
        fallbackDoubleMonitor.stop()
        isPriorityTapActive = false
        failedActions.removeAll()
        needsAccessibilityActions.removeAll()
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
    }

    private static func registerCarbon(_ combo: KeyCombo, _ id: EventHotKeyID) -> (OSStatus, EventHotKeyRef?) {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(combo.keyCode, combo.carbonModifiers, id, GetApplicationEventTarget(), 0, &ref)
        return (status, ref)
    }

    private func installCarbonHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, hotKeyID.signature == HotKeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let idx = Int(hotKeyID.id) - 1
                let actions = GlobalHotKeyAction.allCases
                guard actions.indices.contains(idx) else {
                    return OSStatus(eventNotHandledErr)
                }
                let action = actions[idx]
                let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                manager.delivery.enqueue(action)
                return noErr
            },
            1,
            &eventType,
            userData,
            &eventHandlerRef
        )
    }
}

// MARK: - CGEventTap 全局键盘拦截引擎

/// 基于 macOS 公开 `CGEventTap`（`.cgSessionEventTap` + `.headInsertEventTap`）的头部优先热键拦截器：
/// - 优先级高于常规 Carbon 全局热键（其他截图/聊天/翻译软件）与系统符号热键；
/// - 仅对 MSnip 已绑定的少数键码做 O(1) 内存查表并消费事件，绝不记录或存储任何其他按键；
/// - `stop()` 会彻底停用、作废 `CFMachPort` 并从主 RunLoop 移除，关闭即零钩子、零副作用。
private final class HotKeyEventTapEngine {
    var onTrigger: ((GlobalHotKeyAction) -> Void)?
    var onFreshCopyBeforeDoubleTap: ((Int) -> Void)?

    let tap: InputEventTap
    private var prioritySingles: [KeyCombo: GlobalHotKeyAction] = [:]
    private var doubleModifiers: [KeyCombo: GlobalHotKeyAction] = [:]
    private var doubleCombos: [KeyCombo: GlobalHotKeyAction] = [:]
    private var detector = HotKeyDoubleTapDetector()
    var modifiersOnly: Bool { prioritySingles.isEmpty && doubleCombos.isEmpty }

    init(tap: InputEventTap) { self.tap = tap }

    /// 尝试启动事件拦截/双击监听；若未授予「辅助功能」权限则返回 `false`（不留任何残留句柄）
    @MainActor @discardableResult
    func start(
        prioritySingles: [KeyCombo: GlobalHotKeyAction],
        doubleModifiers: [KeyCombo: GlobalHotKeyAction],
        doubleCombos: [KeyCombo: GlobalHotKeyAction],
        allowInterception: Bool,
        onFallback: @escaping @MainActor () -> Void
    ) -> Bool {
        stop()
        // 安全红线：永不接管系统强制退出 (⌥⌘Esc)
        let forceQuitCombo = KeyCombo(keyCode: UInt32(kVK_Escape), carbonModifiers: UInt32(optionKey | cmdKey))
        self.prioritySingles = prioritySingles
        self.prioritySingles.removeValue(forKey: forceQuitCombo)
        self.doubleModifiers = doubleModifiers
        self.doubleCombos = doubleCombos
        guard modifiersOnly ? !doubleModifiers.isEmpty : allowInterception else {
            stop()
            return false
        }

        let hasDouble = !doubleModifiers.isEmpty || !doubleCombos.isEmpty
        var mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
        if hasDouble {
            mask |= (1 << CGEventType.flagsChanged.rawValue)
            mask |= (1 << CGEventType.leftMouseDown.rawValue)
            mask |= (1 << CGEventType.rightMouseDown.rawValue)
            mask |= (1 << CGEventType.otherMouseDown.rawValue)
        }
        guard tap.start(mask: mask, listenOnly: modifiersOnly, beforeResume: { [weak self] in
            self?.detector.cancelPending()
        }, onFallback: onFallback, handle: { [weak self] type, event in
            self?.handle(type, event) ?? false
        }) else {
            stop()
            return false
        }
        return true
    }

    func stop() {
        tap.stop()
        prioritySingles.removeAll()
        doubleModifiers.removeAll()
        doubleCombos.removeAll()
        detector.cancelPending()
    }

    private static func carbonModifiers(from flags: CGEventFlags) -> UInt32 {
        var carbonMods: UInt32 = 0
        if flags.contains(.maskControl)   { carbonMods |= UInt32(controlKey) }
        if flags.contains(.maskAlternate) { carbonMods |= UInt32(optionKey) }
        if flags.contains(.maskShift)     { carbonMods |= UInt32(shiftKey) }
        if flags.contains(.maskCommand)   { carbonMods |= UInt32(cmdKey) }
        return carbonMods
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            detector.cancelPending()
            return false
        }

        // 跳过本应用合成的取词/粘贴按键，防止合成 ⌘C 与用户真实按键拼接触发双击
        if event.getIntegerValueField(.eventSourceUserData) == EditorPasteMonitor.syntheticPasteTag {
            return false
        }

        // ⌘ 松开后再按 ⌘Space 不能算双击。只需知道有其他键按下，不解析键码或读取剪贴板。
        if type == .keyDown && modifiersOnly {
            detector.cancelPending()
            return false
        }

        let now = ProcessInfo.processInfo.systemUptime
        let rawCode = event.getIntegerValueField(.keyboardEventKeycode)
        let carbonMods = Self.carbonModifiers(from: event.flags)

        if type == .flagsChanged {
            if !doubleModifiers.isEmpty,
               case .doubleTapped(let dbl) = detector.feedFlagsChanged(
                   keyCode: UInt16(clamping: rawCode), activeCarbonModifiers: carbonMods, now: now
               ),
               let action = doubleModifiers[dbl] {
                onTrigger?(action)
            }
            return false
        }

        guard type == .keyDown else {
            return false
        }

        let keyCode = UInt32(clamping: rawCode)
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let singleCombo = KeyCombo(keyCode: keyCode, carbonModifiers: carbonMods)

        if let action = prioritySingles[singleCombo] {
            detector.cancelPending()
            // 长按连发也一并消费防止泄漏给底层冲突应用，但仅在首次按下时触发 MSnip 动作
            if !isRepeat {
                onTrigger?(action)
            }
            return true
        }

        if !doubleCombos.isEmpty || !doubleModifiers.isEmpty {
            let validCombo = KeyCombo.from(keyCode: keyCode, carbonModifiers: carbonMods)
            let isCmdC = !isRepeat && keyCode == UInt32(kVK_ANSI_C) && carbonMods == UInt32(cmdKey)
            let pbCount = isCmdC ? NSPasteboard.general.changeCount : 0
            let step = detector.feedKeyDown(combo: validCombo, isRepeat: isRepeat, now: now, pasteboardCount: pbCount)
            if let dbl = step.doubleTap, let action = doubleCombos[dbl] {
                if isCmdC, let before = step.firstTapPasteboardCount {
                    onFreshCopyBeforeDoubleTap?(before)
                }
                onTrigger?(action)
                return true
            }
        }
        return false
    }
}

/// 未授予辅助功能权限时的零权限双击修饰键监听兜底（`flagsChanged` 在 macOS 上无需辅助功能即可跨应用接收）
private final class HotKeyFallbackDoubleTapMonitor {
    var onTrigger: ((GlobalHotKeyAction) -> Void)?

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var doubleModifiers: [KeyCombo: GlobalHotKeyAction] = [:]
    private var localDoubleCombos: [KeyCombo: GlobalHotKeyAction] = [:]
    private var detector = HotKeyDoubleTapDetector()

    deinit {
        stop()
    }

    func start(
        doubleModifiers: [KeyCombo: GlobalHotKeyAction],
        localDoubleCombos: [KeyCombo: GlobalHotKeyAction]
    ) {
        stop()
        guard !doubleModifiers.isEmpty || !localDoubleCombos.isEmpty else { return }
        self.doubleModifiers = doubleModifiers
        self.localDoubleCombos = localDoubleCombos
        self.detector = HotKeyDoubleTapDetector()

        if !doubleModifiers.isEmpty {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] ev in
                self?.handleEvent(ev, allowComboTrigger: false)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] ev in
            guard let self else { return ev }
            let consumed = self.handleEvent(ev, allowComboTrigger: true)
            return consumed ? nil : ev
        }
    }

    func stop() {
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        doubleModifiers.removeAll()
        localDoubleCombos.removeAll()
        detector.cancelPending()
    }

    @discardableResult
    private func handleEvent(_ event: NSEvent, allowComboTrigger: Bool) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            detector.cancelPending()
            return false
        case .flagsChanged:
            let mods = KeyCombo.carbonModifiers(from: event.modifierFlags)
            if case .doubleTapped(let dbl) = detector.feedFlagsChanged(
                keyCode: event.keyCode, activeCarbonModifiers: mods, now: ProcessInfo.processInfo.systemUptime
            ), let action = doubleModifiers[dbl] {
                onTrigger?(action)
            }
            return false
        case .keyDown:
            let combo = KeyCombo.from(event: event)
            let step = detector.feedKeyDown(
                combo: combo, isRepeat: event.isARepeat, now: ProcessInfo.processInfo.systemUptime
            )
            if allowComboTrigger, let dbl = step.doubleTap, let action = localDoubleCombos[dbl] {
                onTrigger?(action)
                return true
            }
            return false
        default:
            return false
        }
    }
}
