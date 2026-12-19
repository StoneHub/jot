import AppKit
import ApplicationServices

/// The resolved target element and owning process id from asynchronous focus acquisition.
struct AcquiredTarget: Sendable {
    let pid: pid_t
    let field: AccessibilityElement
    /// True when focus lives in a non-activating panel (e.g. Altimeter) whose app is not `frontmostApplication`.
    let isNonActivating: Bool
}

/// Accessibility work for a shortcut press. Prefers the system-wide focused element so non-activating
/// floating panels work even while another app remains frontmost, and falls back to the frontmost
/// application with an Electron wake retry.
struct ShortcutTargetAcquisition {
    let frontmostPID: pid_t?
    let frontmostAppName: String
    let ownPID: pid_t

    func acquire() async throws -> AcquiredTarget {
        if let (sysPID, sysField) = DictationInput.systemWideFocusedField(timeout: 0.05), sysPID != ownPID {
            AXUIElementSetMessagingTimeout(sysField, 0.05)
            do {
                try DictationInput.validateEditable(sysField)
                AXUIElementSetMessagingTimeout(sysField, 0.005)
                return AcquiredTarget(pid: sysPID, field: AccessibilityElement(value: sysField),
                                      isNonActivating: sysPID != frontmostPID)
            } catch DictationInput.InputError.secureField {
                throw DictationInput.InputError.secureField
            } catch DictationInput.InputError.noTextField {
                // Fall through to the frontmost app lookup (which wakes Electron/Chromium trees).
            }
        }
        guard let pid = frontmostPID else {
            throw DictationInput.InputError.noTextField(app: frontmostAppName, role: "none")
        }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.05)
        do {
            let field = try focusedEditable(in: application)
            return AcquiredTarget(pid: pid, field: AccessibilityElement(value: field), isNonActivating: false)
        } catch DictationInput.InputError.noTextField {
            DictationInput.wakeAccessibility(pid)
            try await Task.sleep(nanoseconds: 250_000_000)
            let field = try focusedEditable(in: application)
            return AcquiredTarget(pid: pid, field: AccessibilityElement(value: field), isNonActivating: false)
        }
    }

    private func focusedEditable(in application: AXUIElement) throws -> AXUIElement {
        guard let field = DictationInput.focusedField(application) else {
            throw DictationInput.InputError.noTextField(app: frontmostAppName, role: "no focused element")
        }
        AXUIElementSetMessagingTimeout(field, 0.05)
        try DictationInput.validateEditable(field)
        AXUIElementSetMessagingTimeout(field, 0.005)
        return field
    }
}
