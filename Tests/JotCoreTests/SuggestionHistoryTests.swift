import XCTest
@testable import JotCore

final class SuggestionHistoryTests: XCTestCase {
    private func entry(id: UUID = UUID(), revision: Int = 0, date: Date = Date(),
                       outcome: SuggestionHistoryEntry.Outcome = .requested,
                       complete: Bool = false) -> SuggestionHistoryEntry {
        SuggestionHistoryEntry(id: id, revision: revision, startedAt: date,
                               appBundleID: "com.openai.codex", fieldRole: .textArea,
                               purpose: .agentPrompt, plan: .reply, mode: .reply,
                               beforeEndsSentence: true, draftCharacters: 7,
                               selectionCharacters: 0,
                               selected: [.init(kind: .agentMessage, count: 1, bytes: 42)],
                               excluded: [.init(reason: .otherConversation, count: 2)],
                               deadlineMilliseconds: 2_000, generationMilliseconds: 34,
                               outcome: outcome, complete: complete)
    }

    func testUpsertAdvancesOnlyOnHigherRevision() async throws {
        let history = SuggestionHistory()
        let id = UUID()
        try await history.save(entry(id: id))
        try await history.save(entry(id: id, revision: 1, outcome: .ready))
        try await history.save(entry(id: id, outcome: .failed, complete: true)) // Stale update loses.
        let current = try await history.recent()
        XCTAssertEqual(current.first?.entry.outcome, .ready)
    }

    func testRingBufferEvictsOldestOverCapacity() async throws {
        let history = SuggestionHistory()
        let now = Date()
        for index in 0..<(SuggestionHistory.maximumRows + 5) {
            try await history.save(entry(date: now.addingTimeInterval(Double(index))))
        }
        let rows = try await history.recent(limit: SuggestionHistory.maximumRows)
        XCTAssertEqual(rows.count, SuggestionHistory.maximumRows)
        // The oldest 5 entries should have been evicted; the newest should still be present.
        let newest = now.addingTimeInterval(Double(SuggestionHistory.maximumRows + 4))
        XCTAssertTrue(rows.contains(where: { $0.entry.startedAt == newest }))
    }

    func testRecentRespectsLimitAndOrdering() async throws {
        let history = SuggestionHistory()
        let now = Date()
        for index in 0..<10 {
            try await history.save(entry(date: now.addingTimeInterval(Double(index))))
        }
        let rows = try await history.recent(limit: 3)
        XCTAssertEqual(rows.count, 3)
        // Should be sorted newest first.
        XCTAssertGreaterThan(rows[0].entry.startedAt, rows[1].entry.startedAt)
        XCTAssertGreaterThan(rows[1].entry.startedAt, rows[2].entry.startedAt)
        do { _ = try await history.recent(limit: 201); XCTFail("invalid limit accepted") } catch { }
    }

    func testInterruptedIsAlwaysFalseInMemory() async throws {
        let history = SuggestionHistory()
        try await history.save(entry(complete: false))
        let rows = try await history.recent()
        XCTAssertEqual(rows.count, 1)
        XCTAssertFalse(rows[0].interrupted)
        try await history.markInterruptedIfNeeded()
        let afterMark = try await history.recent()
        XCTAssertFalse(afterMark[0].interrupted) // No-op in memory.
    }

    func testPersistenceRejectsUnboundedIdentityAndCountsAndStoresNoContent() async throws {
        let history = SuggestionHistory()
        let privateText = "PRIVATE FIELD AND PROMPT CONTENT"
        let bad = SuggestionHistoryEntry(id: UUID(), revision: 0, startedAt: Date(),
                                         appBundleID: privateText, fieldRole: .unknown,
                                         purpose: .textEntry, plan: .draft, mode: .draft,
                                         beforeEndsSentence: false, draftCharacters: 1,
                                         selectionCharacters: 0)
        do { try await history.save(bad); XCTFail("untrusted app text persisted") } catch { }
        let oversized = SuggestionHistoryEntry(id: UUID(), revision: 0, startedAt: Date(),
                                               appBundleID: nil, fieldRole: .unknown,
                                               purpose: .textEntry, plan: .draft, mode: .draft,
                                               beforeEndsSentence: false, draftCharacters: 1,
                                               selectionCharacters: 0,
                                               selected: [.init(kind: .screenText, count: 13, bytes: 6_001)])
        do { try await history.save(oversized); XCTFail("unbounded counts persisted") } catch { }
        let source = SuggestionSource(id: "secret-id", kind: HeardSpeech.kind, role: "unknown", origin: "jot",
                            scope: .init(conversation: privateText), timestamp: "2026-09-27T00:00:00Z",
                            revision: 1, status: .current, text: privateText)
        let usage = SuggestionHistoryEntry.usage(selected: [source], excluded: [])
        XCTAssertEqual(usage.selected, [.init(kind: .heardSpeech, count: 1, bytes: privateText.utf8.count)])
        let safe = SuggestionHistoryEntry(id: UUID(), revision: 0, startedAt: Date(),
                                          appBundleID: "com.openai.codex", fieldRole: .textArea,
                                          purpose: .agentPrompt, plan: .continuation, mode: .continuation,
                                          beforeEndsSentence: true, draftCharacters: 20,
                                          selectionCharacters: 0, selected: usage.selected,
                                          agentInput: .noVisibleMatch,
                                          outcome: .noSuggestion, reason: .init(code: privateText), complete: true)
        try await history.save(safe)
        let rows = try await history.recent()
        XCTAssertEqual(rows.count, 1)
        // The encoded entry should not contain the private text.
        let encoded = try JSONEncoder().encode(rows[0].entry)
        let raw = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(raw.contains(privateText))
        XCTAssertTrue(raw.contains("rejectedOutput"), "Unknown codes become a typed reason")
        XCTAssertFalse(raw.contains("conversation"))
        XCTAssertFalse(raw.contains("cwd"))
        XCTAssertFalse(raw.contains("screenText")) // This row used only agentMessage.
    }

    func testSelectedSourceUsageCountsActualUTF8BytesWithoutRetainingText() {
        let secret = "secret 🧪"
        let source = SuggestionSource(id: "one", kind: "agent-message", role: "user", origin: "codex",
                            scope: .init(conversation: "private-id"), timestamp: "2026-09-27T00:00:00Z",
                            revision: 1, status: .current, text: secret)
        let selection = SourceSelection(selected: [source], excluded: [.init(id: "other", reason: .otherConversation)])
        let usage = SuggestionHistoryEntry.usage(selection)
        XCTAssertEqual(usage.selected, [.init(kind: .agentMessage, count: 1, bytes: secret.utf8.count)])
        XCTAssertEqual(usage.excluded, [.init(reason: .otherConversation, count: 1)])
    }

    func testUsageCounterRawValuesStable() {
        // Verify that Outcome and Action raw values are preserved for UsageCounter compatibility.
        XCTAssertEqual(SuggestionHistoryEntry.Outcome.requested.rawValue, "requested")
        XCTAssertEqual(SuggestionHistoryEntry.Outcome.ready.rawValue, "ready")
        XCTAssertEqual(SuggestionHistoryEntry.Outcome.inserted.rawValue, "inserted")
        XCTAssertEqual(SuggestionHistoryEntry.Outcome.insertionUnverified.rawValue, "insertionUnverified")
        XCTAssertEqual(SuggestionHistoryEntry.Outcome.insertionCancelled.rawValue, "insertionCancelled")
        XCTAssertEqual(SuggestionHistoryEntry.Action.acceptedVerified.rawValue, "acceptedVerified")
        XCTAssertEqual(SuggestionHistoryEntry.Action.acceptedUnverified.rawValue, "acceptedUnverified")
        XCTAssertEqual(SuggestionHistoryEntry.Action.escape.rawValue, "escape")
        XCTAssertEqual(SuggestionHistoryEntry.Action.typedOver.rawValue, "typedOver")
        XCTAssertEqual(SuggestionHistoryEntry.Action.focusChanged.rawValue, "focusChanged")
        XCTAssertEqual(SuggestionHistoryEntry.Action.expired.rawValue, "expired")
        XCTAssertEqual(SuggestionHistoryEntry.Action.sourcesChanged.rawValue, "sourcesChanged")
        XCTAssertEqual(SuggestionHistoryEntry.Action.settingsChanged.rawValue, "settingsChanged")
        XCTAssertEqual(SuggestionHistoryEntry.Action.keyboardSourceChanged.rawValue, "keyboardSourceChanged")
        XCTAssertEqual(SuggestionHistoryEntry.Action.newRequest.rawValue, "newRequest")
        XCTAssertEqual(SuggestionHistoryEntry.Action.serviceStopped.rawValue, "serviceStopped")
        // Verify allCases count matches expected.
        XCTAssertEqual(SuggestionHistoryEntry.Outcome.allCases.count, 11)
        XCTAssertEqual(SuggestionHistoryEntry.Action.allCases.count, 11)
    }
}