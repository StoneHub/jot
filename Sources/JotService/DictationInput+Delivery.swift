import AppKit
import ApplicationServices
import JotCore

/// Delivering text into the captured field: the accessibility write first, then typed text, each checked
/// against a fresh read of the field before and after.
extension DictationInput {
    private static let pasteEventMarker: Int64 = 0x50534F524348

    /// Never equates a successful AX call or dispatched shortcut with verified insertion.
    /// Field contents are used transiently for verification and never included in diagnostics.
    func insert(_ text: String, expected: SuggestionField? = nil) async throws -> DeliveryResult {
        // A quick recognition result can beat the asynchronous AX lookup. Wait only
        // for this press's bounded lookup, then keep the usual fail-closed behavior.
        if target == nil {
            for _ in 0..<14 where targetAcquisition != nil {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        guard let target else {
            // A dictation giving up here also ends its lookup still confirming the field, so it cannot set a target
            // nobody will use. A suggestion leaves a dictation press's lookup alone.
            if expected == nil { clearTarget() }
            throw InputError.targetChanged
        }
        let generation = targetGeneration
        let keepTarget = expected == nil && (isLiveTap || pendingLiveSubmit)
        var path = "accessibility"
        var dispatchedWrite = false
        defer { if !keepTarget && targetGeneration == generation { clearTarget() } }
        do {
            try await validateTransaction(target, generation: generation)
            guard !text.isEmpty else { return delivery(target, path: "none", outcome: "empty", verified: false) }
            if let expected, !(await suggestionFieldIsCurrent(expected)) { throw InputError.targetChanged }
            let before = await snapshot(target, forSuggestion: expected != nil)
            try await validateTransaction(target, generation: generation)
            if let expected, !(await matches(before, expected: expected)) { throw InputError.targetChanged }
            try await validateTransaction(target, generation: generation)
            var writable = DarwinBoolean(false)
            var accessibilityResult: AXError?
            let selectionAttribute = kAXSelectedTextAttribute as CFString
            if AXUIElementIsAttributeSettable(target.field, selectionAttribute, &writable) == .success,
               writable.boolValue {
                let result = AXUIElementSetAttributeValue(target.field, selectionAttribute, text as CFString)
                accessibilityResult = result
                dispatchedWrite = result == .success
                // Native AppKit/Cocoa fields apply AXSelectedText synchronously; check right away
                // before paying the async settle delay needed by Electron/web trees. A transient
                // focus miss right after the write falls through to the settle delay instead of failing early.
                var immediateReadback: FieldInsertionReadback?
                if (try? await validateTransaction(target, generation: generation)) != nil {
                    let immediateAfter = await snapshot(target, forSuggestion: expected != nil)
                    if (try? await validateTransaction(target, generation: generation)) != nil {
                        let readback = await compare(before, immediateAfter, inserted: text, requireValue: expected != nil)
                        if (try? await validateTransaction(target, generation: generation)) != nil {
                            if readback == .verified {
                                return delivery(target, path: path, outcome: "verified", verified: true)
                            }
                            immediateReadback = readback
                        }
                    }
                }
                if result == .success || immediateReadback == nil || !(immediateReadback?.allowsAccessibilityRetry(after: result) ?? false) {
                    // Electron may report AX success while updating asynchronously or ignoring the setter.
                    // Give its accessibility tree a turn, then inspect what actually changed.
                    try await Task.sleep(for: Self.accessibilitySettleDelay)
                    try await validateTransaction(target, generation: generation)
                    let after = await snapshot(target, forSuggestion: expected != nil)
                    try await validateTransaction(target, generation: generation)
                    let readback = await compare(before, after, inserted: text, requireValue: expected != nil)
                    try await validateTransaction(target, generation: generation)
                    if readback == .verified { return delivery(target, path: path, outcome: "verified", verified: true) }
                    if !readback.allowsAccessibilityRetry(after: result) {
                        return delivery(target, path: path, outcome: "ambiguous_ax_write_no_retry", verified: false)
                    }
                }
                dispatchedWrite = false
            }
            path = "unicode_hid"
            // Use a fresh snapshot; do not overwrite a user's edit made while AX settled.
            try await validateTransaction(target, generation: generation)
            if let expected, !(await suggestionFieldIsCurrent(expected)) { throw InputError.targetChanged }
            let pasteBefore = await snapshot(target, forSuggestion: expected != nil)
            try await validateTransaction(target, generation: generation)
            if let expected, !(await matches(pasteBefore, expected: expected)) { throw InputError.targetChanged }
            try await validateTransaction(target, generation: generation)
            if let accessibilityResult {
                let readback = await compare(before, pasteBefore, inserted: text, requireValue: expected != nil)
                try await validateTransaction(target, generation: generation)
                if readback == .verified { return delivery(target, path: "accessibility", outcome: "verified", verified: true) }
                if !readback.allowsAccessibilityRetry(after: accessibilityResult) {
                    return delivery(target, path: "accessibility", outcome: "ambiguous_ax_write_no_retry", verified: false)
                }
            }
            try await typeUnicode(text, into: target, generation: generation, onPost: { dispatchedWrite = true })
            // Electron editors such as VS Code take typed text in turns and update their Accessibility value after it, so
            // an early read can hold part of the text: a changed value is final only once two reads in a row agree.
            // The text has been sent, so focus leaving or cancellation now ends the read-back as unverified, never as not inserted.
            // Nothing is sent again either way.
            let vsCodeTyping = expected == nil && NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier == "com.microsoft.VSCode"
            var readback = FieldInsertionReadback.unknown
            var previous: FieldInsertionSnapshot?
            for (index, delay) in Self.readbackDelays.enumerated() {
                do { try await Task.sleep(for: delay) } catch { break }
                do { try await validateTransaction(target, generation: generation) } catch { break }
                let after = await snapshot(target, forSuggestion: expected != nil)
                let result = await compare(pasteBefore, after, inserted: text, requireValue: expected != nil, vsCodeTyping: vsCodeTyping)
                if result == .verified { return delivery(target, path: path, outcome: "verified", verified: true) }
                if result != .unknown { readback = result }
                // From the fourth read (450 ms elapsed) on, so a briefly stalled editor still gets its later reads.
                if result == .changed, index >= Self.readbackStabilityIndex, let previous, previous.value == after.value,
                   previous.selection == after.selection { break }
                previous = after
            }
            return delivery(target, path: path, outcome: readback == .changed ? "changed_unverified_no_retry" : "dispatched_not_verified",
                            verified: false)
        } catch {
            if dispatchedWrite, isCancellationOrTargetLoss(error) {
                return delivery(target, path: path, outcome: "cancelled_after_write", verified: false)
            }
            _ = delivery(target, path: path, outcome: "cancelled_or_failed", verified: false)
            throw error
        }
    }

    /// Copies field text off the main actor. Each worker configures a fresh AX
    /// reference, and the caller revalidates focus/generation before any write. The reads run on a worker, so they can
    /// wait longer than the main actor's 5 ms: a web page still laying out text Jot just wrote answers late, and a
    /// read that times out leaves the delivery unverified.
    private func snapshot(_ target: Target, forSuggestion: Bool = false) async -> FieldInsertionSnapshot {
        if forSuggestion {
            guard let draft = await readSuggestionField()?.draft else {
                return FieldInsertionSnapshot(value: nil, selection: nil)
            }
            return FieldInsertionSnapshot(value: draft.value, selection: NSRange(location: draft.location, length: draft.length))
        }
        let pid = target.pid
        let isNonActivating = target.isNonActivating
        let identity = AccessibilityElement(value: target.field)
        return await Task.detached(priority: .userInitiated) {
            let field: AXUIElement?
            if isNonActivating {
                field = Self.systemWideFocusedField(timeout: Self.snapshotReadTimeout)?.field
            } else {
                let application = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(application, Self.snapshotReadTimeout)
                field = Self.focusedField(application)
            }
            guard let field, CFEqual(field, identity.value) else {
                return FieldInsertionSnapshot(value: nil, selection: nil)
            }
            AXUIElementSetMessagingTimeout(field, Self.snapshotReadTimeout)
            let selection = Self.selectedRange(of: field).map { NSRange(location: $0.location, length: $0.length) }
            return FieldInsertionSnapshot(value: Self.stringAttribute(field, kAXValueAttribute), selection: selection)
        }.value
    }

    private func matches(_ snapshot: FieldInsertionSnapshot, expected: SuggestionField) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            snapshot.value == expected.draft.value
                && snapshot.selection?.location == expected.draft.location
                && snapshot.selection?.length == expected.draft.length
        }.value
    }

    private func compare(_ before: FieldInsertionSnapshot, _ after: FieldInsertionSnapshot,
                         inserted text: String, requireValue: Bool, vsCodeTyping: Bool = false) async -> FieldInsertionReadback {
        await Task.detached(priority: .userInitiated) {
            FieldInsertionReadback.compare(before, after, inserted: text, requireValue: requireValue, vsCodeTyping: vsCodeTyping)
        }.value
    }

    /// Timeout for each read-back on its worker, in seconds.
    nonisolated static let snapshotReadTimeout: Float = 0.1

    /// Settle wait when an accessibility write did not verify synchronously (e.g. Electron/web editors).
    static let accessibilitySettleDelay: Duration = .milliseconds(70)

    /// Waits after typed text before each read-back, 750 ms in all. Starts with a quick 20 ms check so
    /// fast native/terminal fields verify promptly while slow Electron editors keep the full 750 ms window.
    static let readbackDelays: [Duration] = [
        .milliseconds(20), .milliseconds(50), .milliseconds(130), .milliseconds(250), .milliseconds(300)
    ]

    /// Index in `readbackDelays` corresponding to 450 ms elapsed, after which two agreeing `.changed` reads stop early.
    static let readbackStabilityIndex = 3

    /// Before and after every step of a delivery: still this press's field, still focused. A busy app gets a moment to
    /// answer the focus read (`confirmCurrent`), and the field is checked again for a release that came in meanwhile.
    private func validateTransaction(_ target: Target, generation: Int) async throws {
        try Task.checkCancellation()
        guard targetGeneration == generation else { throw released() }
        try await confirmCurrent(target, generation: generation)
        try Task.checkCancellation()
        guard targetGeneration == generation else { throw released() }
    }

    private func released() -> InputError {
        if lastTargetLoss == nil { lastTargetLoss = "the field was let go during delivery" }
        return InputError.targetChanged
    }

    private func isCancellationOrTargetLoss(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case InputError.targetChanged = error { return true }
        return false
    }

    private func typeUnicode(_ text: String, into target: Target, generation: Int, onPost: () -> Void = {}) async throws {
        let marker = Self.pasteEventMarker
        let events = try await Task.detached(priority: .userInitiated) {
            try KeyboardTextEvents.make(text, marker: marker)
        }.value
        try await events.dispatch(validating: { try await self.validateTransaction(target, generation: generation) }, onPost: onPost)
    }

    /// Replays a consumed Return / Command-Return into the captured field once live-tap tail delivery finishes.
    /// Does nothing if focus left the field while trailing speech was finishing.
    public func postSubmitKey(keyCode: UInt16, modifiers: ShortcutModifiers) async {
        if target == nil {
            for _ in 0..<14 where targetAcquisition != nil {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        guard let target else { return }
        let generation = targetGeneration
        let marker = Self.pasteEventMarker
        do {
            try await validateTransaction(target, generation: generation)
            let events = try await Task.detached(priority: .userInitiated) {
                try KeyboardTextEvents.makeKey(keyCode: keyCode, modifiers: modifiers, marker: marker)
            }.value
            try await events.dispatch { try await self.validateTransaction(target, generation: generation) }
        } catch {
            // Focus moved before submit could be replayed; do not send Return to another window.
        }
    }
}
