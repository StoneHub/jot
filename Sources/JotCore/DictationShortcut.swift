import Foundation

public struct DictationShortcut: Codable, Equatable, Sendable {
    public let keyCode: UInt16?
    public let modifiers: ShortcutModifiers
    public let keyLabel: String
    public static let fn = Self(keyCode: nil, modifiers: [], keyLabel: "Fn")
    /// The microphone (Dictation) key, F5 on recent Apple keyboards. macOS 27.2 delivers it to a session event tap as
    /// key code 176 with the Fn flag, and consuming it there keeps macOS Dictation from starting. Measured on a
    /// MacBook Pro in December 2026. The key goes to macOS whenever it is not the shortcut or dictation is off; otherwise Jot
    /// takes every press, reporting one it cannot use now as ignored.
    public static let micKeyCode: UInt16 = 176
    public static let micKey = Self(keyCode: micKeyCode, modifiers: [], keyLabel: "Mic")
    public init(keyCode: UInt16?, modifiers: ShortcutModifiers, keyLabel: String) {
        self.keyCode = keyCode; self.modifiers = modifiers; self.keyLabel = keyLabel
    }
    public var isMicKey: Bool { self == .micKey }
    public var isValid: Bool {
        if isMicKey { return true }
        guard let keyCode else { return modifiers.isEmpty && keyLabel == "Fn" }
        let modifierKeys: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
        return keyCode <= 126 && keyCode != 53 && !modifierKeys.contains(keyCode)
            && !modifiers.intersection([.control, .option, .command]).isEmpty
            && modifiers.rawValue & ~UInt8(15) == 0
            && !keyLabel.isEmpty && keyLabel.count <= 20
            && keyLabel.rangeOfCharacter(from: .controlCharacters) == nil
    }
    public var displayName: String {
        guard keyCode != nil else { return "Fn" }
        if isMicKey { return "🎤 Mic key" }
        return (modifiers.contains(.control) ? "⌃" : "")
            + (modifiers.contains(.option) ? "⌥" : "")
            + (modifiers.contains(.shift) ? "⇧" : "")
            + (modifiers.contains(.command) ? "⌘" : "") + keyLabel
    }
}
