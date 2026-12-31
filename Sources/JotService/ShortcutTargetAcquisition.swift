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

    /// Progressive wake-poll schedule and total wall-clock budget (250 ms) so Electron/Chromium apps
    /// that expose their accessibility tree quickly return immediately while slow AX probes cannot stretch
    /// total acquisition time past the delivery wait budget.
    static let wakePollDelays: [Duration] = [
        .milliseconds(20), .milliseconds(30), .milliseconds(50), .milliseconds(75), .milliseconds(75)
    ]
    static let wakePollBudget: Duration = .milliseconds(250)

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
            let field = try await Self.pollAfterWake {
                try self.focusedEditable(in: application)
            }
            return AcquiredTarget(pid: pid, field: AccessibilityElement(value: field), isNonActivating: false)
        }
    }

    static func pollAfterWake<T>(
        isolation: isolated (any Actor)? = #isolation,
        delays: [Duration] = wakePollDelays,
        budget: Duration = wakePollBudget,
        now: () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        probe: () throws -> T
    ) async throws -> T {
        let deadline = now().advanced(by: budget)
        var lastError: Error?
        var probed = false
        for delay in delays {
            let remaining = now().duration(to: deadline)
            if remaining <= .zero { break }
            try await sleep(min(delay, remaining))
            probed = true
            do {
                return try probe()
            } catch let error as DictationInput.InputError {
                guard case .noTextField = error else { throw error }
                lastError = error
            }
            if now() >= deadline { break }
        }
        if !probed {
            return try probe()
        }
        if let lastError { throw lastError }
        return try probe()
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
