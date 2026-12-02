import AppKit
import Carbon.HIToolbox
import os.log

// Frozen public contract for the Quick Quota shortcut (unit u2).
// Signatures below are consumed by the StatusBarController integration and must
// stay stable; the bodies are the u2 implementation.

private let logger = Logger(subsystem: "com.opencodeproviders", category: "GlobalHotKeyManager")

// MARK: - Carbon constants

// Carbon modifier flags as published by HIToolbox. They are kept as UInt32 so
// they can be stored in `GlobalHotKeyBinding.modifiers` without repeated casts.
private let carbonCommandKey: UInt32 = UInt32(cmdKey)
private let carbonShiftKey: UInt32 = UInt32(shiftKey)
private let carbonOptionKey: UInt32 = UInt32(optionKey)
private let carbonControlKey: UInt32 = UInt32(controlKey)

private let carbonKeyCodeQ: UInt32 = UInt32(kVK_ANSI_Q)
private let carbonKeyCodeO: UInt32 = UInt32(kVK_ANSI_O)

/// Builds a Carbon four-character code (OSType) from a short string, e.g. "OBAR".
private func carbonFourCharCode(_ text: String) -> UInt32 {
    text.unicodeScalars.reduce(0) { ($0 << 8) + UInt32($1.value) }
}

/// A Carbon global hot key binding: virtual key code plus Carbon modifier flags.
struct GlobalHotKeyBinding: Codable, Equatable, Hashable {
    /// Carbon virtual key code (for example `kVK_ANSI_Q`).
    let keyCode: UInt32
    /// Carbon modifier flags (`cmdKey`, `shiftKey`, `optionKey`, `controlKey`).
    let modifiers: UInt32
}

/// User-selectable shortcut choices offered in the menu.
enum HotKeyPreset: String, CaseIterable {
    case disabled
    case optionCommandQ
    case controlOptionQ
    case optionCommandShiftQ
    case optionCommandO

    /// nil when the preset turns the shortcut off.
    var binding: GlobalHotKeyBinding? {
        switch self {
        case .disabled:
            return nil
        case .optionCommandQ:
            return GlobalHotKeyBinding(keyCode: carbonKeyCodeQ, modifiers: carbonCommandKey | carbonOptionKey)
        case .controlOptionQ:
            return GlobalHotKeyBinding(keyCode: carbonKeyCodeQ, modifiers: carbonControlKey | carbonOptionKey)
        case .optionCommandShiftQ:
            return GlobalHotKeyBinding(
                keyCode: carbonKeyCodeQ,
                modifiers: carbonCommandKey | carbonOptionKey | carbonShiftKey
            )
        case .optionCommandO:
            return GlobalHotKeyBinding(keyCode: carbonKeyCodeO, modifiers: carbonCommandKey | carbonOptionKey)
        }
    }

    /// Modifier names in Apple's menu order: Control, Option, Shift, Command.
    private var modifierWords: [String] {
        guard let modifiers = binding?.modifiers else { return [] }
        var words: [String] = []
        if modifiers & carbonControlKey != 0 { words.append("Control") }
        if modifiers & carbonOptionKey != 0 { words.append("Option") }
        if modifiers & carbonShiftKey != 0 { words.append("Shift") }
        if modifiers & carbonCommandKey != 0 { words.append("Command") }
        return words
    }

    /// Uppercase key letter, nil for `disabled` or an unmapped key code.
    private var keyLetter: String? {
        guard let keyCode = binding?.keyCode else { return nil }
        return GlobalHotKeyManager.keyName(for: keyCode)
    }

    /// Menu label, for example "Option-Command-Q".
    var menuTitle: String {
        guard let keyLetter else { return "Off" }
        return (modifierWords + [keyLetter]).joined(separator: "-")
    }

    /// Glyph form used by the HUD footer, for example "⌥⌘Q".
    var glyphTitle: String {
        guard let binding else { return "" }
        return GlobalHotKeyManager.describe(keyCode: binding.keyCode, modifiers: binding.modifiers)
    }

    /// Lowercase character for `NSMenuItem.keyEquivalent`; empty when disabled so
    /// the menu item renders no shortcut.
    var keyEquivalent: String {
        keyLetter?.lowercased() ?? ""
    }

    /// Cocoa modifier mask for `NSMenuItem.keyEquivalentModifierMask`, derived
    /// from the same binding as `keyEquivalent` so the menu item shows the
    /// shortcut natively instead of hand-drawn glyphs.
    var modifierFlags: NSEvent.ModifierFlags {
        guard let binding else { return [] }
        return GlobalHotKeyManager.cocoaModifiers(binding.modifiers)
    }
}

/// Registers one system-wide hot key that toggles the Quick Quota HUD.
///
/// Uses Carbon `RegisterEventHotKey` so no Accessibility permission is needed.
/// Carbon hot keys are dispatched on the run loop of the thread that registers
/// them, so `apply(_:)` is expected to run on the main thread.
final class GlobalHotKeyManager {
    static let shared = GlobalHotKeyManager()

    /// UserDefaults key holding the selected preset rawValue.
    static let defaultsKey = "quickQuota.hotkeyPreset"

    /// Invoked on the main thread when the hot key fires.
    var onPress: (() -> Void)?

    private(set) var isRegistered = false

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    /// Hot key identity: signature 'OBAR', id 1.
    private static let hotKeyIDValue: UInt32 = 1
    private static let signatureValue: UInt32 = carbonFourCharCode("OBAR")

    /// Glyph for the Control modifier. Apple's menu glyph is U+2303 rather than
    /// the ASCII caret so that it lines up with the Option, Shift and Command
    /// symbols in the same string.
    private static let controlGlyph = "\u{2303}"
    private static let optionGlyph = "\u{2325}"
    private static let shiftGlyph = "\u{21E7}"
    private static let commandGlyph = "\u{2318}"

    private init() {}

    /// The persisted preset, defaulting to `optionCommandQ`.
    func currentPreset() -> HotKeyPreset {
        guard let raw = UserDefaults.standard.string(forKey: Self.defaultsKey),
              let preset = HotKeyPreset(rawValue: raw) else {
            return .optionCommandQ
        }
        return preset
    }

    /// Registers (or unregisters when disabled) the given preset.
    @discardableResult
    func apply(_ preset: HotKeyPreset) -> Bool {
        // Drop any previous registration first: switching presets must never
        // leave two hot keys installed for the same signature.
        unregisterHotKey()

        guard let binding = preset.binding else {
            logger.info("Global hot key disabled (preset \(preset.rawValue, privacy: .public))")
            return true
        }

        guard installEventHandler() else {
            return false
        }

        let hotKeyID = EventHotKeyID(signature: Self.signatureValue, id: Self.hotKeyIDValue)
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            binding.keyCode,
            binding.modifiers,
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &newRef
        )

        guard status == noErr, let newRef else {
            logger.error(
                "RegisterEventHotKey failed for \(preset.menuTitle, privacy: .public) with status \(status, privacy: .public)"
            )
            return false
        }

        hotKeyRef = newRef
        isRegistered = true
        logger.info("Global hot key registered: \(preset.menuTitle, privacy: .public)")
        return true
    }

    /// Persists and re-registers in one step.
    @discardableResult
    func setPreset(_ preset: HotKeyPreset) -> Bool {
        UserDefaults.standard.set(preset.rawValue, forKey: Self.defaultsKey)
        logger.info("Persisted global hot key preset \(preset.rawValue, privacy: .public)")
        return apply(preset)
    }

    /// Pure glyph rendering helper, kept static so it is unit-testable.
    static func describe(keyCode: UInt32, modifiers: UInt32) -> String {
        var glyphs = ""
        if modifiers & carbonControlKey != 0 { glyphs += controlGlyph }
        if modifiers & carbonOptionKey != 0 { glyphs += optionGlyph }
        if modifiers & carbonShiftKey != 0 { glyphs += shiftGlyph }
        if modifiers & carbonCommandKey != 0 { glyphs += commandGlyph }
        glyphs += keyName(for: keyCode) ?? "?"
        return glyphs
    }

    /// Pure Carbon -> Cocoa modifier conversion, unit-testable.
    static func cocoaModifiers(_ modifiers: UInt32) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers & carbonControlKey != 0 { flags.insert(.control) }
        if modifiers & carbonOptionKey != 0 { flags.insert(.option) }
        if modifiers & carbonShiftKey != 0 { flags.insert(.shift) }
        if modifiers & carbonCommandKey != 0 { flags.insert(.command) }
        return flags
    }

    /// Uppercase key name for the Carbon virtual key codes in use. Unknown codes
    /// return nil so callers can fall back instead of guessing.
    static func keyName(for keyCode: UInt32) -> String? {
        switch keyCode {
        case carbonKeyCodeQ: return "Q"
        case carbonKeyCodeO: return "O"
        default: return nil
        }
    }

    // MARK: - Carbon plumbing

    /// Installs the `kEventHotKeyPressed` handler once per process.
    /// - Returns: false when the handler could not be installed.
    private func installEventHandler() -> Bool {
        if eventHandlerRef != nil { return true }

        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        // The callback must be a C function pointer, so the instance travels
        // through userData instead of being captured.
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            Self.handleHotKeyPressed,
            1,
            &spec,
            userData,
            &handler
        )

        guard status == noErr, let handler else {
            logger.error("InstallEventHandler failed with status \(status, privacy: .public)")
            eventHandlerRef = nil
            return false
        }

        eventHandlerRef = handler
        logger.info("Hot key event handler installed")
        return true
    }

    /// Unregisters the active hot key, if any. The event handler stays installed
    /// so repeated enable/disable cycles do not pile up handlers.
    private func unregisterHotKey() {
        guard let hotKeyRef else {
            isRegistered = false
            return
        }
        let status = UnregisterEventHotKey(hotKeyRef)
        if status != noErr {
            logger.warning("UnregisterEventHotKey returned status \(status, privacy: .public)")
        }
        self.hotKeyRef = nil
        isRegistered = false
    }

    /// Carbon callback. It cannot capture, so it is a static C function pointer
    /// that recovers the manager from `userData` and hops to the main thread.
    private static let handleHotKeyPressed: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else { return noErr }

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
        guard status == noErr, hotKeyID.id == GlobalHotKeyManager.hotKeyIDValue else {
            return noErr
        }

        let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
        DispatchQueue.main.async {
            manager.onPress?()
        }
        return noErr
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
    }
}
