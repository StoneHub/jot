import AppKit
import ApplicationServices
import Carbon
import JotCore

/// Owns explicitly requested suggestion lifetimes. It never starts capture or speech models.
/// Shared request, target, card, field-monitor, and checked-write guards live in `FieldAssist`.
@MainActor
final class SuggestionCoordinator {
    let assist: FieldAssist
    private let store: () -> TranscriptStore?
    private let history: () -> SuggestionHistory?
    private let countUsage: ([UsageCounter]) -> Void
    private let agentContext: AgentContext
    private let allowed: () -> Bool
    private let readsScreen: () -> Bool
    private let matchesHeardSpeech: () -> Bool
    /// The learned user voice, so speech in the user's voice takes the user role even with no hold in that session.
    private let userVoice: () -> UserVoice?
    /// Seconds of speech and agent messages a request may use.
    private let window: () -> TimeInterval
    private let notice: (String) -> Void
    /// Apple Intelligence unless suggestions use the custom model.
    private let model: ChosenModel
    private var sourceObserver: NSObjectProtocol?
    private var field: DictationInput.SuggestionField?
    private var rows: [Transcript] = []
    private var agentSnapshot: [SuggestionSource] = []
    private var agentLatestID: String?
    private var candidate: String?
    private var receipt: Receipt?
    /// A draft replaces exactly these notes on Tab; a reply inserts at the cursor.
    private var seed: SuggestionSeed?
    private(set) var keyboardAllowsSuggestions = false
    private var requests = 0
    private var insertions = 0
    private var outcome = "idle" { didSet { ControlEvents.signal() } }
    /// Why the last request showed no suggestion, as a code: never field, screen, prompt or output text.
    private var reason = "none"
    private var lastMode = "none"
    private var usedScreen = false
    private var usedHeard = false
    private var usedSpeech = false
    private var usedAgent = false
    /// Counts and outcomes only; never field, screen, prompt or output text.
    var diagnostics: [String: Any] { ["requests": requests, "insertions": insertions, "outcome": outcome, "reason": reason, "visible": assist.isCardVisible,
                                    "keyboardEligible": keyboardAllowsSuggestions,
                                    "mode": lastMode, "screenContext": usedScreen, "speechContext": usedSpeech,
                                    "heardContext": usedHeard, "agentContext": usedAgent, "agentMessagesHeld": agentContext.count] }

    static let needsNotes = SuggestionPresentation.needsNotes

    convenience init(input: DictationInput, store: @escaping () -> TranscriptStore?,
                     history: @escaping () -> SuggestionHistory? = { nil }, countUsage: @escaping ([UsageCounter]) -> Void = { _ in },
                     agentContext: AgentContext = AgentContext(),
                     allowed: @escaping () -> Bool, readsScreen: @escaping () -> Bool = { true },
                     window: @escaping () -> TimeInterval = { 600 }, matchesHeardSpeech: @escaping () -> Bool = { true },
                     userVoice: @escaping () -> UserVoice? = { nil }, model: ChosenModel = ChosenModel(.suggestions),
                     notice: @escaping (String) -> Void) {
        self.init(
            assist: FieldAssist(input: input, role: .suggestion, gateDeadline: .seconds(3)),
            store: store, history: history, countUsage: countUsage, agentContext: agentContext,
            allowed: allowed, readsScreen: readsScreen, window: window,
            matchesHeardSpeech: matchesHeardSpeech, userVoice: userVoice, model: model,
            keyboardEligible: nil, observeKeyboardSource: true, notice: notice
        )
    }

    init(assist: FieldAssist, store: @escaping () -> TranscriptStore?,
         history: @escaping () -> SuggestionHistory? = { nil }, countUsage: @escaping ([UsageCounter]) -> Void = { _ in },
         agentContext: AgentContext = AgentContext(),
         allowed: @escaping () -> Bool, readsScreen: @escaping () -> Bool = { true },
         window: @escaping () -> TimeInterval = { 600 }, matchesHeardSpeech: @escaping () -> Bool = { true },
         userVoice: @escaping () -> UserVoice? = { nil }, model: ChosenModel = ChosenModel(.suggestions),
         keyboardEligible: Bool? = true, observeKeyboardSource: Bool = false,
         notice: @escaping (String) -> Void) {
        self.assist = assist
        self.store = store; self.history = history; self.countUsage = countUsage; self.agentContext = agentContext; self.allowed = allowed
        self.readsScreen = readsScreen
        self.window = window; self.matchesHeardSpeech = matchesHeardSpeech; self.notice = notice
        self.userVoice = userVoice; self.model = model
        if let keyboardEligible {
            keyboardAllowsSuggestions = keyboardEligible
        } else {
            refreshKeyboard()
        }
        if observeKeyboardSource {
            sourceObserver = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshKeyboard()
                    self?.assist.refreshShortcutState()
                    self?.dismiss(action: .keyboardSourceChanged)
                }
            }
        }
    }

    isolated deinit {
        if let sourceObserver { DistributedNotificationCenter.default().removeObserver(sourceObserver) }
    }

    private func refreshKeyboard() {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let type = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else {
            keyboardAllowsSuggestions = false; return
        }
        keyboardAllowsSuggestions = (Unmanaged<CFString>.fromOpaque(type).takeUnretainedValue() as String)
            == (kTISTypeKeyboardLayout as String)
    }

    private func persistReceipt() {
        guard let receipt, let history = history() else { return }
        let entry = receipt.entry()
        Task { try? await history.save(entry) }
    }

    private func beginReceipt() {
        receipt = Receipt()
        countUsage([.suggestionRequested])
        persistReceipt()
    }

    private func updateReceipt(_ update: (inout Receipt) -> Void) {
        guard var current = receipt else { return }
        update(&current)
        // The usage counters take one outcome per request, when its receipt first completes.
        if current.complete, !current.counted {
            current.counted = true
            var counters: [UsageCounter] = [.suggestionOutcome(current.outcome)]
            if let action = current.action { counters.append(.suggestionAction(action)) }
            countUsage(counters)
        }
        current.revision += 1
        receipt = current
        persistReceipt()
    }

    func dismiss(action: SuggestionHistoryEntry.Action = .focusChanged) {
        updateReceipt { $0.action = action; $0.complete = true }
        receipt = nil
        candidate = nil; seed = nil; field = nil; rows = []; agentSnapshot = []; agentLatestID = nil
        assist.reset(releaseKeys: true)
    }

    /// A selection becomes a rewrite that replaces it; other text is continued at the cursor; a blank composer gets a
    /// reply. All draw on the same window: the conversation visible above the field, what Jot heard, and what agents
    /// told it. A blank field with nothing in the window asks for notes.
    func request(allowOnDemandWake: Bool = true) {
        dismiss(action: .newRequest)
        beginReceipt()
        guard allowed(), keyboardAllowsSuggestions else {
            updateReceipt { $0.outcome = .blocked; $0.reason = .refused }
            dismiss(action: .serviceStopped)
            return
        }
        requests += 1; outcome = "loading"; reason = "none"; lastMode = "none"; usedScreen = false; usedSpeech = false; usedAgent = false; usedHeard = false
        updateReceipt { $0.outcome = .loading }
        do {
            try assist.captureTarget()
            assist.startRequest { [weak self] token in
                guard let self, self.stillWanted(token) else { return }
                await self.prepareRequest(token: token)
            }
        } catch DictationInput.InputError.noTextField where allowOnDemandWake {
            assist.showSuggestionKeys(.loading)
            assist.startRequest { [weak self] token in
                guard let self, self.stillWanted(token) else { return }
                do {
                    guard try await self.assist.captureTargetOnDemand(token: token), self.stillWanted(token) else { return }
                    await self.prepareRequest(token: token)
                } catch is CancellationError {
                    return
                } catch DictationInput.InputError.targetChanged {
                    guard self.stillWanted(token) else { return }
                    self.dismiss(action: .focusChanged)
                } catch {
                    guard self.stillWanted(token) else { return }
                    self.outcome = "unsupported-field"; self.reason = "unsupported-field"
                    self.updateReceipt { $0.outcome = .noSuggestion; $0.reason = .unsupportedField }
                    self.dismiss(action: .focusChanged)
                    self.notice("No suggestion: focus an ordinary editable text field.")
                }
            }
        } catch {
            outcome = "unsupported-field"; reason = "unsupported-field"
            updateReceipt { $0.outcome = .noSuggestion; $0.reason = .unsupportedField }
            dismiss(action: .focusChanged)
            notice("No suggestion: focus an ordinary editable text field."); return
        }
    }

    private func prepareRequest(token: Int) async {
        let readField = await assist.readField(token: token)
        guard stillWanted(token) else { return }
        guard let field = readField, let frame = assist.refreshFrame() else {
            updateReceipt { $0.outcome = .noSuggestion; $0.reason = .unreadableField }
            dismiss(); reason = "unreadable-field"; notice("No suggestion: this field cannot be read safely."); return
        }
        self.field = field
        updateReceipt { $0.describe(field) }
        let blank = field.draft.isBlank
        if blank && field.role != kAXTextAreaRole { showNotice(Self.needsNotes, reason: "needs-notes"); return }
        let store = self.store()
        let reader = readsScreen() ? assist.screenContextReader() : nil
        let heardNotes = matchesHeardSpeech() ? Self.draftNotes(in: field) : nil
        let window = self.window()
        let voice = userVoice()
        let loading: String
        switch SuggestionPlan.make(draft: field.draft, role: field.role, hasAssociatedContext: true) {
        case .draft: loading = "Rewriting your selection…"
        case .continuation: loading = "Writing what comes next…"
        case .reply, .needsNotes: loading = "Reading the conversation…"
        }
        assist.showSuggestionKeys(.loading)
        assist.showCard(.init(text: loading, loading: true), at: frame)
        monitor(field: field, token: token)
        do {
            let now = Date()
            let screenTask = Task.detached(priority: .userInitiated) { reader?.read() }
            let heardTask = Task.detached(priority: .userInitiated) { Self.heardSpeech(matching: heardNotes, in: store, now: now, window: window) }
            defer { screenTask.cancel(); heardTask.cancel() }
            let context = try await Task.detached(priority: .userInitiated) { try store?.suggestionContext(window: window, now: now, userVoice: voice) }.value
            let screen = await screenTask.value
            let heard = await heardTask.value
            guard await isCurrent(token, field: field) else { return }
            var sources: [SuggestionSource] = []
            var excerpt: String?
            if let screen, let text = ScreenContext.excerpt(screen.items, field: screen.field, visible: screen.visible) {
                excerpt = text
                sources.append(ScreenContext.source(text, at: now))
            }
            sources += context?.sources ?? []
            let agentMatch = agentContext.match(within: window, now: now,
                targetBundleID: field.bundleID, visibleText: excerpt)
            let agentSources = agentMatch.sources
            updateReceipt { $0.agentInput = agentMatch.state }
            sources += agentSources
            guard agentSources.isEmpty || agentContext.matchesSnapshot(agentSources, latestID: agentSources.last!.id,
                within: window, now: now) else {
                dismiss(action: .sourcesChanged); return
            }
            let plan = SuggestionPlan.make(draft: field.draft, role: field.role, hasAssociatedContext: !sources.isEmpty)
            let mode: SuggestionMode
            var before = field.draft.before, after = field.draft.after
            switch plan {
            case .needsNotes:
                updateReceipt { $0.plan = .needsNotes }
                showNotice(Self.needsNotes, reason: "needs-notes"); return
            case .reply:
                mode = .reply
            case .continuation:
                mode = .continuation
            case .draft(let seed):
                mode = .draft; self.seed = seed
                (before, after) = field.draft.text(around: seed)
            }
            updateReceipt { $0.record(plan: plan, mode: mode, before: before) }
            lastMode = mode.rawValue
            // The matched agent conversation is the field's own: naming it on the target puts its turns in the selector's
            // conversation tier, above the room's speech, so a busy room cannot crowd them out of the bound.
            let target = SuggestionTarget(app: field.appName, mode: mode, purpose: Self.purpose(of: field),
                                        conversation: agentSources.first?.scope.conversation,
                                        before: before, after: after,
                                        requestedAt: ISO8601DateFormatter().string(from: now),
                                        seed: seed?.text, window: screen?.window)
            let input = SuggestionRequest(target: target, sources: sources)
            let selection = SourceSelector.select(input)
            let addition = HeardSpeech.addition(heard, to: selection.selected, members: { context?.rows(for: [$0]) ?? [] })
            let selected = addition.selected
            let usage = SuggestionHistoryEntry.usage(selected: selected, excluded: selection.excluded)
            updateReceipt { $0.record(usage, addition: addition) }
            usedScreen = selected.contains { $0.kind == ScreenContext.kind }
            usedSpeech = selected.contains { $0.kind == "dictation" || $0.kind == "meeting-transcript" }
            usedHeard = selected.contains { $0.kind == HeardSpeech.kind }
            usedAgent = selected.contains { $0.kind == AgentContext.kind }
            if usedAgent {
                agentSnapshot = selected.filter { $0.kind == AgentContext.kind }
                agentLatestID = agentSources.last?.id
            }
            rows = Array(Dictionary(uniqueKeysWithValues: ((context?.rows(for: selected) ?? []) + (usedHeard ? heard?.rows ?? [] : [])).map { ($0.id, $0) }).values)
            // A reply needs something to answer, and at least one non-assistant source to ground it.
            // A continuation needs something to draw on: with only the user's text, the on-device model invents what comes next.
            if selected.isEmpty && refuseMissingContext(for: mode) { return }
            if mode == .reply && !SuggestionPrompt.hasReplyGroundingSource(selected) {
                showNotice("No suggestion from this context.", reason: "no-user-context"); return
            }
            // The conversation id ranked the sources; it is an opaque session id and says nothing to the model.
            var prompted = input; prompted.target.conversation = nil
            let deadline = Self.deadline(for: mode)
            updateReceipt {
                $0.deadlineMilliseconds = mode == .reply ? 3_000 : 8_000
                $0.generationStartedAt = Date()
            }
            let model = self.model
            let singleLine = field.role != kAXTextAreaRole
            let presentation: SuggestionPresentation
            if mode == .reply {
                let replyPrompted = prompted
                let replySelected = selected
                let replyDraft = field.draft
                let replyPlaceholder = field.placeholder
                let replyExcerpt = excerpt
                let outcome = await assist.gate.run(deadline: deadline) {
                    try await SuggestionPresentation.generateReply(
                        input: replyPrompted, sources: replySelected, singleLine: singleLine,
                        draft: replyDraft, placeholder: replyPlaceholder, context: replyExcerpt
                    ) { try await model.generate($0) }
                }
                presentation = SuggestionPresentation.from(outcome)
            } else {
                let request = SuggestionPrompt.request(for: prompted, sources: selected)
                let result = await assist.gate.call(request, deadline: deadline) { try await model.generate($0) }
                presentation = SuggestionPresentation.decide(result, mode: mode, singleLine: singleLine,
                                                             draft: field.draft, before: before, seed: seed,
                                                             placeholder: field.placeholder, context: excerpt)
            }
            guard await isCurrent(token, field: field) else { return }
            updateReceipt { receipt in
                if let began = receipt.generationStartedAt {
                    receipt.generationMilliseconds = min(60_000, max(0, Int(Date().timeIntervalSince(began) * 1_000)))
                }
            }
            let expectedRows = rows
            if !expectedRows.isEmpty, let store {
                let current = try await Task.detached { try store.suggestionRowsUnchanged(expectedRows) }.value
                guard await isCurrent(token, field: field) else { return }
                guard current else {
                    updateReceipt { $0.reason = .sourcesChanged }
                    dismiss(action: .sourcesChanged); reason = "sources-changed"; notice("Suggestion dismissed because its sources changed."); return
                }
            }
            present(presentation, plan: plan, selected: selected, sessionTitle: context?.sessionTitle)
        } catch {
            guard assist.isCurrent(token) else { return }
            showNotice("No suggestion: local context could not be read.", reason: "context-unreadable")
        }
    }

    /// Shows a model result: the card when the output survives review, otherwise the notice that says why not.
    /// `SuggestionPresentation` decides which; this applies it.
    private func present(_ presentation: SuggestionPresentation, plan: SuggestionPlan,
                         selected: [SuggestionSource], sessionTitle: String?) {
        switch presentation {
        case .card(let text, let title, let action):
            candidate = text; outcome = "ready"
            updateReceipt {
                $0.outcome = .ready
                $0.previewMilliseconds = min(60_000, max(0, Int(Date().timeIntervalSince($0.startedAt) * 1_000)))
            }
            assist.showSuggestionKeys(.ready)
            guard let frame = assist.refreshFrame() else { dismiss(action: .focusChanged); return }
            assist.showCard(.init(
                text: text.trimmingCharacters(in: .whitespaces),
                title: title,
                sources: SuggestionAttribution.line(plan: plan, selected: selected, sessionTitle: sessionTitle),
                action: action,
                ready: true
            ), at: frame)
        case .notice(let text, let reason): showNotice(text, reason: reason)
        case .dismiss: dismiss(action: .serviceStopped)
        }
    }

    /// A selection rewrite is grounded in its seed. Replies and continuations need external context. True when the notice was shown.
    private func refuseMissingContext(for mode: SuggestionMode) -> Bool {
        guard case .notice(let text, let reason) = SuggestionPresentation.missingContext(for: mode) else { return false }
        showNotice(text, reason: reason)
        return true
    }

    /// The notes a draft would rewrite; nil for a blank field, which gets a reply instead.
    private static func draftNotes(in field: DictationInput.SuggestionField) -> String? {
        guard case .draft(let seed) = SuggestionPlan.make(draft: field.draft, role: field.role, hasAssociatedContext: false) else {
            return nil
        }
        return seed.text
    }

    /// Speech Jot heard within the context window that the notes quote or paraphrase. Runs off the main thread; a store that
    /// cannot be read adds nothing rather than failing the draft.
    nonisolated private static func heardSpeech(matching notes: String?, in store: TranscriptStore?, now: Date, window: TimeInterval) -> HeardSpeech.Match? {
        guard let notes, let store, let rows = try? store.heardRows(now: now, lookback: min(window, HeardSpeech.lookback)) else { return nil }
        return HeardSpeech.match(notes: notes, rows: rows)
    }

    /// A draft or a continuation can run to several sentences; the on-device model needs longer for them than for a one-line reply.
    private static func deadline(for mode: SuggestionMode) -> Duration { mode == .draft || mode == .continuation ? .seconds(8) : .seconds(3) }

    private static func purpose(of field: DictationInput.SuggestionField) -> String {
        guard field.role == kAXTextAreaRole else { return "single-line" }
        return field.bundleID == "com.openai.codex" ? "agent-prompt" : "text-entry"
    }

    /// `stillWanted`, then the field itself, read on the main actor. The request and acceptance paths use this once each.
    private func isCurrent(_ token: Int, field: DictationInput.SuggestionField) async -> Bool {
        guard stillWanted(token) else { return false }
        let current = await assist.isFieldCurrent(field, token: token)
        guard stillWanted(token) else { return false }
        guard current else { dismiss(action: .focusChanged); return false }
        return true
    }

    /// The checks that need no Accessibility call: this request is still the latest, its agent sources are unchanged,
    /// and suggestions are still allowed on this keyboard.
    private func stillWanted(_ token: Int) -> Bool {
        guard assist.isCurrent(token) else { return false }
        if let agentLatestID, !agentContext.matchesSnapshot(agentSnapshot, latestID: agentLatestID, within: window()) {
            updateReceipt { $0.reason = .sourcesChanged }
            dismiss(action: .sourcesChanged); return false
        }
        guard allowed(), keyboardAllowsSuggestions else { dismiss(action: .focusChanged); return false }
        return true
    }

    /// While a card is up: four times a second, the field is read again off the main actor and the card follows it or
    /// goes away. The rows behind the card are checked once a second, on the store's executor; acceptance checks them
    /// again before inserting anyway.
    private func monitor(field: DictationInput.SuggestionField, token: Int) {
        assist.monitorField(
            field,
            token: token,
            stillActive: { [weak self] in self?.stillWanted(token) ?? false },
            onExpired: { [weak self] in self?.dismiss(action: .expired) },
            onLost: { [weak self] in self?.dismiss(action: .focusChanged) },
            afterObserve: { [weak self] ticks in
                guard let self, ticks % 4 == 0 else { return true }
                let expectedRows = self.rows
                guard !expectedRows.isEmpty, let store = self.store() else { return true }
                let current = await Task.detached { (try? store.suggestionRowsUnchanged(expectedRows)) == true }.value
                guard self.assist.isCurrent(token) else { return false }
                if !current {
                    self.updateReceipt { $0.reason = .sourcesChanged }
                    self.dismiss(action: .sourcesChanged)
                    return false
                }
                return true
            }
        )
    }

    /// A request Jot cannot take right now: the reason shows at the field for a moment, or in the window when there is no field.
    func refuse(_ text: String, anchorToField: Bool = true) {
        dismiss(action: .newRequest)
        beginReceipt()
        updateReceipt { $0.outcome = .blocked; $0.reason = .refused }
        // Capturing a field here would replace a dictation's target, and dismissing the notice would end its hold.
        guard anchorToField, !assist.dictationOwnsTarget else {
            updateReceipt { $0.complete = true }
            notice(text)
            return
        }
        do { try assist.captureTarget() } catch { dismiss(action: .focusChanged); notice(text); return }
        showNotice(text, reason: "refused")
        updateReceipt { $0.outcome = .blocked }
    }

    private func showNotice(_ text: String, reason: String) {
        outcome = "no-suggestion"; self.reason = reason; candidate = nil
        updateReceipt { $0.outcome = .noSuggestion; $0.reason = .init(code: reason) }
        assist.showSuggestionKeys(.notice)
        guard let frame = assist.refreshFrame() else { dismiss(action: .focusChanged); notice(text); return }
        assist.showTimedNotice(.init(text: text), at: frame, duration: .seconds(2), token: assist.generation) { [weak self] in
            self?.dismiss(action: .expired)
        }
    }

    func accept() {
        guard let field, let text = candidate, assist.suggestionKeyState == .accepting else { dismiss(action: .focusChanged); return }
        let expectedRows = rows, seed = self.seed
        let store = expectedRows.isEmpty ? nil : self.store()
        guard expectedRows.isEmpty || store != nil else {
            updateReceipt { $0.reason = .sourcesChanged }
            dismiss(action: .sourcesChanged); return
        }
        assist.stopMonitoring()
        assist.hideCard()
        assist.startRequest { [weak self] token in
            guard let self else { return }
            let current = await Task.detached { () -> Bool in
                guard !expectedRows.isEmpty else { return true }
                return (try? store?.suggestionRowsUnchanged(expectedRows)) == true
            }.value
            guard await self.isCurrent(token, field: field), current else {
                // Dismissed meanwhile (Fn, Escape, typing): that action's notice stands.
                guard self.assist.isCurrent(token) else { return }
                self.dismiss(action: current ? .focusChanged : .sourcesChanged)
                self.notice("Nothing inserted: the field or its sources changed."); return
            }
            let writeOutcome = await self.assist.write(
                text, replacing: seed, expected: field, token: token, releaseTargetOnCompletion: false
            )
            switch writeOutcome {
            case .stale(let verified):
                // Dismissed during the insert (Fn, Escape, typing): its receipt is complete, and receipt and outcome
                // now belong to whatever came next, so only the insertion itself is counted.
                if verified { self.insertions += 1 }
            case .verified:
                self.insertions += 1
                self.outcome = "inserted"
                self.updateReceipt { $0.outcome = .inserted }
                self.dismiss(action: .acceptedVerified)
            case .unverified:
                self.outcome = "insertion-unverified"
                self.updateReceipt { $0.outcome = .insertionUnverified; $0.reason = .insertionUnverified }
                self.dismiss(action: .acceptedUnverified)
                self.notice("Insertion could not be verified. Check the field before retrying.")
            case .selectionUnavailable:
                self.outcome = "selection-unavailable"
                self.updateReceipt { $0.outcome = .insertionCancelled; $0.reason = .selectionUnavailable }
                self.dismiss(action: .focusChanged)
                self.notice(DictationInput.InputError.selectionUnavailable.localizedDescription)
            case .targetChanged:
                self.outcome = "insertion-cancelled"
                self.updateReceipt { $0.outcome = .insertionCancelled; $0.reason = .insertionCancelled }
                self.dismiss(action: .focusChanged)
                self.notice("Nothing inserted: the target changed.")
            }
        }
    }
}
