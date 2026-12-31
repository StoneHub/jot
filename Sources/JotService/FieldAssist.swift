import AppKit
import ApplicationServices
import Foundation
import JotCore

/// Shared request, target-ownership, card, field-monitoring, and checked-write lifecycle for field-assist features
/// (`SuggestionCoordinator` and `TypoFixCoordinator`). Each coordinator keeps its own domain logic, prompts, receipts,
/// and UX copy while delegating shared concurrency/cancellation/target guards here so neither can perform late writes,
/// steal a dictation target, leak observers/timers, or automatically retry ambiguous insertions.
@MainActor
final class FieldAssist {
    enum TargetRole {
        case suggestion
        case typoFix
    }

    enum TargetIdentity: Equatable, Sendable {
        case accessibility(pid: pid_t, element: AccessibilityElement)
        case synthetic(pid: pid_t, id: String)

        static func == (lhs: TargetIdentity, rhs: TargetIdentity) -> Bool {
            switch (lhs, rhs) {
            case let (.accessibility(lPid, lElement), .accessibility(rPid, rElement)):
                return lPid == rPid && CFEqual(lElement.value, rElement.value)
            case let (.synthetic(lPid, lID), .synthetic(rPid, rID)):
                return lPid == rPid && lID == rID
            default:
                return false
            }
        }
    }

    struct CardContent: Equatable, Sendable {
        var text: String
        var title: String = "Jot suggestion"
        var sources: String = ""
        var action: String = "Tab to insert"
        var loading: Bool = false
        var ready: Bool = false
        var footer: String? = nil
    }

    enum MonitorDecision {
        case observe
        case skip
        case stop
    }

    enum WriteOutcome: Equatable, Sendable {
        case verified
        case unverified
        case selectionUnavailable
        case targetChanged
        /// The request generation changed or was cancelled while the write was in flight.
        /// `verified` preserves whether the underlying write verified before dismissal.
        case stale(verified: Bool)
    }

    /// Adapter boundary to `DictationInput` and `SuggestionCard`, injectable for deterministic headless checks.
    @MainActor
    struct Driver {
        var setOwnsTarget: @MainActor (Bool) -> Void
        var setTypoFixNeedsTypingEvents: @MainActor (Bool) -> Void
        var dictationOwnsTarget: @MainActor () -> Bool
        var captureTarget: @MainActor () throws -> Void
        var captureTargetOnDemand: (@MainActor () async throws -> Void)? = nil
        var clearTarget: @MainActor () -> Void
        var targetIdentity: @MainActor () -> TargetIdentity?
        var targetFrame: @MainActor (Float) -> CGRect?
        var readSuggestionField: @MainActor () async -> DictationInput.SuggestionField?
        var observeSuggestionField: @MainActor (DictationInput.SuggestionField) async -> CGRect?
        var suggestionFieldIsCurrent: @MainActor (DictationInput.SuggestionField) async -> Bool
        var screenContextReader: @MainActor () -> ScreenContextReader?
        var insert: @MainActor (String, DictationInput.SuggestionField) async throws -> DictationInput.DeliveryResult
        var replace: @MainActor (SuggestionSeed, String, DictationInput.SuggestionField) async throws -> DictationInput.DeliveryResult
        var suggestionState: @MainActor () -> SuggestionKeyTracker.State
        var showSuggestionKeys: @MainActor (SuggestionKeyTracker.State) -> Void
        var dismissSuggestionKeys: @MainActor () -> Void
        var refreshShortcutState: @MainActor () -> Void
        var isCardVisible: @MainActor () -> Bool
        var showCard: @MainActor (CardContent, CGRect) -> Void
        var placeCard: @MainActor (CGRect) -> Void
        var hideCard: @MainActor () -> Void

        static func live(input: DictationInput, role: TargetRole, card: SuggestionCard = SuggestionCard()) -> Driver {
            Driver(
                setOwnsTarget: { owns in
                    switch role {
                    case .suggestion: input.suggestionOwnsTarget = owns
                    case .typoFix: input.typoFixOwnsTarget = owns
                    }
                },
                setTypoFixNeedsTypingEvents: { input.typoFixNeedsTypingEvents = $0 },
                dictationOwnsTarget: { input.dictationOwnsTarget },
                captureTarget: { try input.captureTarget() },
                captureTargetOnDemand: { try await input.captureTargetOnDemand() },
                clearTarget: { input.clearTarget() },
                targetIdentity: {
                    guard let target = input.target else { return nil }
                    return .accessibility(pid: target.pid, element: AccessibilityElement(value: target.field))
                },
                targetFrame: { input.targetFrame(timeout: $0) },
                readSuggestionField: { await input.readSuggestionField() },
                observeSuggestionField: { await input.observeSuggestionField($0) },
                suggestionFieldIsCurrent: { await input.suggestionFieldIsCurrent($0) },
                screenContextReader: { input.screenContextReader() },
                insert: { try await input.insert($0, expected: $1) },
                replace: { try await input.replace($0, with: $1, expected: $2) },
                suggestionState: { input.suggestionState },
                showSuggestionKeys: { input.showSuggestionKeys($0) },
                dismissSuggestionKeys: { input.dismissSuggestionKeys() },
                refreshShortcutState: { input.refreshShortcutState() },
                isCardVisible: { card.isVisible },
                showCard: { content, frame in
                    card.show(text: content.text, title: content.title, sources: content.sources,
                              action: content.action, loading: content.loading, ready: content.ready,
                              footer: content.footer, at: frame)
                },
                placeCard: { card.place(at: $0) },
                hideCard: { card.hide() }
            )
        }
    }

    let gate: ModelCallGate
    private let driver: Driver
    private(set) var generation = 0
    private(set) var ownsTarget = false {
        didSet { driver.setOwnsTarget(ownsTarget) }
    }
    private(set) var currentFrame: CGRect?
    private var requestID = 0
    private var requestTask: Task<Void, Never>? {
        didSet {
            if (oldValue != nil) != (requestTask != nil) {
                onRequestActivityChanged?()
            }
        }
    }
    private var monitorTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    var onRequestActivityChanged: (() -> Void)?

    init(input: DictationInput, role: TargetRole, gateDeadline: Duration) {
        self.driver = .live(input: input, role: role)
        self.gate = ModelCallGate(deadline: gateDeadline)
    }

    init(driver: Driver, gateDeadline: Duration) {
        self.driver = driver
        self.gate = ModelCallGate(deadline: gateDeadline)
    }

    isolated deinit {
        requestTask?.cancel()
        monitorTask?.cancel()
        hideTask?.cancel()
        gate.cancel()
    }

    var hasActiveRequest: Bool { requestTask != nil }
    var isCardVisible: Bool { driver.isCardVisible() }
    var dictationOwnsTarget: Bool { driver.dictationOwnsTarget() }
    var targetIdentity: TargetIdentity? { driver.targetIdentity() }
    var suggestionKeyState: SuggestionKeyTracker.State { driver.suggestionState() }

    func isCurrent(_ token: Int) -> Bool {
        token == generation && !Task.isCancelled
    }

    func captureTarget() throws {
        try driver.captureTarget()
        ownsTarget = true
    }

    func captureTargetOnDemand(token: Int) async throws -> Bool {
        guard isCurrent(token) else { return false }
        if let asyncCapture = driver.captureTargetOnDemand {
            try await asyncCapture()
        } else {
            try driver.captureTarget()
        }
        guard isCurrent(token) else { return false }
        ownsTarget = true
        return true
    }

    func releaseTarget() {
        if ownsTarget {
            ownsTarget = false
            driver.clearTarget()
        }
    }

    /// Reads a fresh screen rectangle for the captured field and updates `currentFrame`.
    @discardableResult
    func refreshFrame(timeout: Float = 0.005) -> CGRect? {
        let frame = driver.targetFrame(timeout)
        currentFrame = frame
        return frame
    }

    /// Returns the last known field frame or reads a fresh one for a terminal notice card.
    func noticeFrame(timeout: Float = 0.005) -> CGRect? {
        if let currentFrame { return currentFrame }
        let frame = driver.targetFrame(timeout)
        currentFrame = frame
        return frame
    }

    /// Launches a generation-bound async request, automatically clearing `requestTask` on completion
    /// only while this generation and request remain active.
    func startRequest(_ operation: @escaping @MainActor (Int) async -> Void) {
        let token = generation
        requestID &+= 1
        let id = requestID
        requestTask?.cancel()
        requestTask = Task { [weak self] in
            await operation(token)
            if let self, token == self.generation, id == self.requestID {
                self.requestTask = nil
            }
        }
    }

    /// Reads the captured field and drops the result if the request was cancelled or superseded while reading.
    func readField(token: Int) async -> DictationInput.SuggestionField? {
        let field = await driver.readSuggestionField()
        guard isCurrent(token) else { return nil }
        return field
    }

    /// Confirms the captured field still holds the exact expected snapshot under the active generation.
    func isFieldCurrent(_ field: DictationInput.SuggestionField, token: Int) async -> Bool {
        guard isCurrent(token) else { return false }
        let current = await driver.suggestionFieldIsCurrent(field)
        return isCurrent(token) && current
    }

    func screenContextReader() -> ScreenContextReader? {
        driver.screenContextReader()
    }

    func showSuggestionKeys(_ state: SuggestionKeyTracker.State) {
        driver.showSuggestionKeys(state)
    }

    func dismissSuggestionKeys() {
        driver.dismissSuggestionKeys()
    }

    func refreshShortcutState() {
        driver.refreshShortcutState()
    }

    func setTypoFixNeedsTypingEvents(_ needed: Bool) {
        driver.setTypoFixNeedsTypingEvents(needed)
    }

    func showCard(_ content: CardContent, at frame: CGRect) {
        currentFrame = frame
        driver.showCard(content, frame)
    }

    func placeCard(at frame: CGRect) {
        currentFrame = frame
        driver.placeCard(frame)
    }

    func hideCard(clearFrame: Bool = false) {
        driver.hideCard()
        if clearFrame { currentFrame = nil }
    }

    func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    /// Shows a transient notice card anchored at `frame` and schedules its generation-guarded expiration callback.
    func showTimedNotice(_ content: CardContent, at frame: CGRect, duration: Duration, token: Int,
                         onExpire: @escaping @MainActor () -> Void) {
        stopMonitoring()
        currentFrame = frame
        driver.showCard(content, frame)
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, self.isCurrent(token) else { return }
            onExpire()
        }
    }

    /// Tracks the captured field while a card is visible: re-reads off the main actor at `interval`, moves the card
    /// with the field, and stops when expired, lost, cancelled, or when a caller-supplied check declines.
    func monitorField(_ field: DictationInput.SuggestionField, token: Int,
                      interval: Duration = .milliseconds(250),
                      expiration: Duration = .seconds(30),
                      stillActive: @escaping @MainActor () -> Bool = { true },
                      beforeObserve: @escaping @MainActor () -> MonitorDecision = { .observe },
                      onExpired: @escaping @MainActor () -> Void,
                      onLost: @escaping @MainActor () -> Void,
                      afterObserve: @escaping @MainActor (_ tick: Int) async -> Bool = { _ in true }) {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            let expires = ContinuousClock.now.advanced(by: expiration)
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, self.isCurrent(token), stillActive() else { return }
                guard ContinuousClock.now < expires else { onExpired(); return }
                switch beforeObserve() {
                case .observe: break
                case .skip: continue
                case .stop: return
                }
                let frame = await self.driver.observeSuggestionField(field)
                guard self.isCurrent(token), stillActive() else { return }
                guard let frame else { onLost(); return }
                self.currentFrame = frame
                self.driver.placeCard(frame)
                ticks += 1
                guard await afterObserve(ticks) else { return }
            }
        }
    }

    /// Performs a single checked field write (replace or insert) with no automatic retry on unverified/ambiguous
    /// insertion and no late state mutation if the generation changed while the write ran.
    func write(_ text: String, replacing seed: SuggestionSeed? = nil,
               expected field: DictationInput.SuggestionField, token: Int,
               releaseTargetOnCompletion: Bool) async -> WriteOutcome {
        guard isCurrent(token) else { return .stale(verified: false) }
        defer {
            if releaseTargetOnCompletion && token == generation { ownsTarget = false }
        }
        do {
            let result: DictationInput.DeliveryResult
            if let seed {
                result = try await driver.replace(seed, text, field)
            } else {
                result = try await driver.insert(text, field)
            }
            guard isCurrent(token) else { return .stale(verified: result.verified) }
            return result.verified ? .verified : .unverified
        } catch DictationInput.InputError.selectionUnavailable {
            guard isCurrent(token) else { return .stale(verified: false) }
            return .selectionUnavailable
        } catch {
            guard isCurrent(token) else { return .stale(verified: false) }
            return .targetChanged
        }
    }

    /// Invalidates the current generation, cancels all tasks and in-flight model work, hides the card,
    /// optionally releases suggestion keys, and drops field target ownership.
    func reset(releaseKeys: Bool = false) {
        generation += 1
        requestTask?.cancel(); requestTask = nil
        monitorTask?.cancel(); monitorTask = nil
        hideTask?.cancel(); hideTask = nil
        gate.cancel()
        driver.hideCard()
        currentFrame = nil
        if releaseKeys { driver.dismissSuggestionKeys() }
        releaseTarget()
    }
}
