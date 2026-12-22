import AppKit
import Carbon

/// 一个全局快捷键组合。
struct HotKey: Codable, Equatable {
    let keyCode: UInt32
    /// Carbon 的修饰键位。
    let modifiers: UInt32
    /// 录制时的按键名，例如“P”“↩”；认不出的键为空。
    let keyName: String

    static let standard = HotKey(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey), keyName: "P")

    /// 显示用的组合。键帽符号不翻译，只有空格和认不出的键要写成文字。
    var title: LocalizedMessage {
        let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        let pressed = symbols.filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined()
        if keyCode == UInt32(kVK_Space) { return LocalizedMessage("hotkey.space", ["modifiers": pressed]) }
        // 0.1.0 把认不出的键存成了中文名。
        if keyName.isEmpty || keyName == "键 \(keyCode)" { // i18n:allow
            return LocalizedMessage("hotkey.unknownKey", ["modifiers": pressed, "code": Int(keyCode)])
        }
        return .verbatim(pressed + keyName)
    }

    /// 用户录制的按键；不能当全局快捷键的抛错。
    init(recording event: NSEvent) throws {
        let flags = event.modifierFlags
        var modifiers = 0
        if flags.contains(.control) { modifiers |= controlKey }
        if flags.contains(.option) { modifiers |= optionKey }
        if flags.contains(.shift) { modifiers |= shiftKey }
        if flags.contains(.command) { modifiers |= cmdKey }
        let code = Int(event.keyCode)
        // 只带 ⌥ 或 ⇧ 的组合是用来打字的，占用后别处就输不进去了。F 键可以单独用。
        guard Self.functionKeys[code] != nil || modifiers & (controlKey | cmdKey) != 0 else { throw HotKeyError.needsModifier }
        let name = Self.functionKeys[code] ?? Self.namedKeys[code] ?? event.characters(byApplyingModifiers: [])?.uppercased() ?? ""
        self.init(keyCode: UInt32(code), modifiers: UInt32(modifiers), keyName: name)
    }

    init(keyCode: UInt32, modifiers: UInt32, keyName: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyName = keyName
    }

    private static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
        kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]
    private static let namedKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_ANSI_KeypadEnter: "⌤",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
    ]
}

enum HotKeyError: LocalizedMessageError, Equatable {
    case needsModifier
    case usedBySystem(HotKey)
    case usedByOtherApp(HotKey)
    case failed(Int32)

    var message: LocalizedMessage {
        switch self {
        case .needsModifier: return LocalizedMessage("hotkey.error.needsModifier")
        case let .usedBySystem(hotKey): return LocalizedMessage("hotkey.error.usedBySystem", ["shortcut": hotKey.title])
        case let .usedByOtherApp(hotKey): return LocalizedMessage("hotkey.error.usedByOtherApp", ["shortcut": hotKey.title])
        case let .failed(code): return LocalizedMessage("hotkey.error.failed", ["code": Int(code)])
        }
    }
}

/// 向系统注册全局快捷键；系统按进程分发按键事件，所以全程序只有一个。用 Carbon 接口：不需要“辅助功能”权限，也读不到其他按键。
@MainActor
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    var onPress: () -> Void = {}
    private var registered: EventHotKeyRef?
    private var handler: EventHandlerRef?

    private init() {}

    /// 换成新的组合；nil 表示不用快捷键。失败时没有任何快捷键生效。
    func register(_ hotKey: HotKey?) throws {
        if let registered { UnregisterEventHotKey(registered) }
        registered = nil
        guard let hotKey else { return }
        guard !Self.systemUses(hotKey) else { throw HotKeyError.usedBySystem(hotKey) }
        try installHandler()
        // 不用独占方式：独占会让别的应用注册不了同样的组合。
        let status = RegisterEventHotKey(
            hotKey.keyCode, hotKey.modifiers, EventHotKeyID(signature: 0x5042_4152, id: 1), GetApplicationEventTarget(), 0, &registered
        )
        switch Int(status) {
        case Int(noErr): return
        case eventHotKeyExistsErr: throw HotKeyError.usedByOtherApp(hotKey)
        default: throw HotKeyError.failed(status)
        }
    }

    private func installHandler() throws {
        guard handler == nil else { return }
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, center in
            MainActor.assumeIsolated { Unmanaged<HotKeyCenter>.fromOpaque(center!).takeUnretainedValue().onPress() }
            return noErr
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { throw HotKeyError.failed(status) }
    }

    /// 系统设置里已打开的快捷键，例如 ⌘空格。注册接口不报这类冲突，要自己查。
    private static func systemUses(_ hotKey: HotKey) -> Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let keys = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        let mask = controlKey | optionKey | shiftKey | cmdKey
        return keys.contains { key in
            key[kHISymbolicHotKeyEnabled as String] as? Bool == true
                && key[kHISymbolicHotKeyCode as String] as? Int == Int(hotKey.keyCode)
                && (key[kHISymbolicHotKeyModifiers as String] as? Int).map { $0 & mask } == Int(hotKey.modifiers)
        }
    }
}
