import XCTest
@testable import JotCore

/// Pins what the suggestion card shows for each model result. The wording matches what SuggestionCoordinator showed
/// before the decision moved here.
final class SuggestionPresentationTests: XCTestCase {
    private func decide(_ result: ModelCallResult, mode: SuggestionMode, draft: SuggestionDraftSnapshot, before: String = "",
                        seed: SuggestionSeed? = nil, placeholder: String? = nil, context: String? = nil,
                        singleLine: Bool = false) -> SuggestionPresentation {
        SuggestionPresentation.decide(result, mode: mode, singleLine: singleLine, draft: draft, before: before, seed: seed,
                                      placeholder: placeholder, context: context)
    }

    private func blank() throws -> SuggestionDraftSnapshot { try XCTUnwrap(SuggestionDraftSnapshot(value: "", location: 0, length: 0)) }

    func testReplyShowsTheReplyCard() throws {
        XCTAssertEqual(decide(.output("Sounds good, see you at three."), mode: .reply, draft: try blank()),
                       .card(candidate: "Sounds good, see you at three.", title: "Suggested reply", action: "Tab to insert"))
    }

    func testContinuationCardKeepsTheLeadingSpaceItInserts() throws {
        let draft = try XCTUnwrap(SuggestionDraftSnapshot(value: "We should meet", location: 14, length: 0))
        XCTAssertEqual(decide(.output("on Friday."), mode: .continuation, draft: draft, before: draft.before),
                       .card(candidate: " on Friday.", title: "Suggested continuation", action: "Tab to insert at the cursor"))
    }

    func testContinuationThatOnlyRepeatsTheTextIsANotice() throws {
        let draft = try XCTUnwrap(SuggestionDraftSnapshot(value: "We should meet", location: 14, length: 0))
        XCTAssertEqual(decide(.output("We should meet"), mode: .continuation, draft: draft, before: draft.before),
                       .notice(text: "No suggestion: the result only repeated your text.", reason: "unchanged"))
    }

    func testDraftCardNamesSelectionOrNotes() throws {
        let draft = try XCTUnwrap(SuggestionDraftSnapshot(value: "fix teh bug", location: 0, length: 11))
        let selection = SuggestionSeed(text: "fix teh bug", location: 0, length: 11, isSelection: true)
        XCTAssertEqual(decide(.output("Fix the bug."), mode: .draft, draft: draft, seed: selection),
                       .card(candidate: "Fix the bug.", title: "Rewrite of your selection", action: "Tab to replace the selection"))
        let notes = SuggestionSeed(text: "fix teh bug", location: 0, length: 11, isSelection: false)
        XCTAssertEqual(decide(.output("Fix the bug."), mode: .draft, draft: draft, seed: notes),
                       .card(candidate: "Fix the bug.", title: "Draft from your notes", action: "Tab to replace your notes"))
    }

    func testUnchangedDraftSaysTheSelectionReadsWell() throws {
        let draft = try XCTUnwrap(SuggestionDraftSnapshot(value: "fix teh bug", location: 0, length: 11))
        let seed = SuggestionSeed(text: "fix teh bug", location: 0, length: 11, isSelection: true)
        XCTAssertEqual(decide(.output("fix teh bug."), mode: .draft, draft: draft, seed: seed),
                       .notice(text: "Your selection already reads well. No changes suggested.", reason: "unchanged"))
    }

    func testHintRestatementAsksForNotesOnlyInABlankField() throws {
        XCTAssertEqual(decide(.output("Ask Codex anything"), mode: .reply, draft: try blank(), placeholder: "Ask Codex anything"),
                       .notice(text: SuggestionPresentation.needsNotes, reason: "restates-hint"))
        let typed = try XCTUnwrap(SuggestionDraftSnapshot(value: "hi", location: 2, length: 0))
        XCTAssertEqual(decide(.output("Ask Codex anything"), mode: .reply, draft: typed, placeholder: "Ask Codex anything"),
                       .notice(text: "No suggestion: the result only repeated the field's hint.", reason: "restates-hint"))
    }

    func testCopiedScreenTextIsANotice() throws {
        XCTAssertEqual(decide(.output("Can you send me the quarterly report by Friday afternoon"), mode: .reply, draft: try blank(),
                              context: "Can you send me the quarterly report by Friday afternoon please?"),
                       .notice(text: "No suggestion: the result only repeated text on screen.", reason: "copies-context"))
    }

    func testAbstainedAndRejectedOutputKeepTheirReasonAndSpeakToTheMode() throws {
        let marker = SuggestionPrompt.abstainMarker
        let draft = try XCTUnwrap(SuggestionDraftSnapshot(value: "notes", location: 0, length: 5))
        XCTAssertEqual(decide(.output(marker), mode: .draft, draft: draft),
                       .notice(text: "No suggestion for this selection.", reason: "model-abstained"))
        XCTAssertEqual(decide(.output(marker), mode: .continuation, draft: draft),
                       .notice(text: "No suggestion: nothing to add from your text and this context.", reason: "model-abstained"))
        XCTAssertEqual(decide(.output("one\ntwo"), mode: .reply, draft: try blank(), singleLine: true),
                       .notice(text: "No suggestion from this context.", reason: "multiline-single-line-field"))
    }

    func testModelFailuresAreNoticesAndCancellationDismisses() throws {
        let draft = try blank()
        XCTAssertEqual(decide(.unavailable("not ready"), mode: .reply, draft: draft),
                       .notice(text: "No suggestion: the model is unavailable.", reason: "model-unavailable"))
        XCTAssertEqual(decide(.timedOut, mode: .reply, draft: draft),
                       .notice(text: "No suggestion: the model took too long.", reason: "timed-out"))
        XCTAssertEqual(decide(.blocked, mode: .reply, draft: draft),
                       .notice(text: "No suggestion: the previous request is still ending.", reason: "blocked"))
        XCTAssertEqual(decide(.failed, mode: .reply, draft: draft),
                       .notice(text: "No suggestion: the model could not complete the request.", reason: "model-failed"))
        XCTAssertEqual(decide(.cancelled, mode: .reply, draft: draft), .dismiss)
    }

    func testOnlyRepliesAndContinuationsNeedOutsideContext() {
        XCTAssertEqual(SuggestionPresentation.missingContext(for: .reply),
                       .notice(text: SuggestionPresentation.needsNotes, reason: "no-context"))
        XCTAssertEqual(SuggestionPresentation.missingContext(for: .continuation),
                       .notice(text: "No suggestion: Jot has nothing from the last few minutes to continue from.", reason: "no-context"))
        XCTAssertNil(SuggestionPresentation.missingContext(for: .draft))
    }

    func testCopiedAssistantQuestionIsRejectedAsCopiesContext() throws {
        let blank = try blank()
        let assistant = "The failure comes from a nil header row reaching ExportFormatter.write. Should I add a guard there?"
        XCTAssertEqual(
            SuggestionPresentation.decide(.output("Should I add a guard there?"), mode: .reply, singleLine: false,
                                          draft: blank, before: "", seed: nil, placeholder: nil, context: nil,
                                          nonUserSources: [assistant]),
            .notice(text: "No suggestion: the result only repeated text on screen.", reason: "copies-context")
        )
        XCTAssertEqual(
            SuggestionPresentation.decide(.output("Yes, add a nil guard in ExportFormatter.write."), mode: .reply, singleLine: false,
                                          draft: blank, before: "", seed: nil, placeholder: nil, context: nil,
                                          nonUserSources: [assistant]),
            .card(candidate: "Yes, add a nil guard in ExportFormatter.write.", title: "Suggested reply", action: "Tab to insert")
        )
    }

    func testSourceSelectorExcludesExplicitConflictingProject() {
        let target = SuggestionTarget(app: "Codex", mode: .reply, purpose: "agent-prompt", project: "lumen-api",
                                      conversation: "codex-c3", before: "", after: "", requestedAt: "2026-09-24T09:40:00Z")
        let s1 = SuggestionSource(id: "s1", kind: "assistant-response", role: "assistant", origin: "codex",
                                  scope: .init(project: "lumen-api", conversation: "codex-c3"),
                                  timestamp: "2026-09-24T09:38:00Z",
                                  text: "Do you prefer tabs or spaces for indentation?")
        let s2 = SuggestionSource(id: "s2", kind: "meeting-transcript", role: "user", origin: "jot",
                                  scope: .init(project: "lumen-api"),
                                  timestamp: "2026-09-24T09:00:00Z",
                                  text: "Let's keep the lumen-api config changes in one pull request.")
        let s3 = SuggestionSource(id: "s3", kind: "dictation", role: "user", origin: "jot",
                                  scope: .init(project: "harbor-app"),
                                  timestamp: "2026-09-24T09:15:00Z",
                                  text: "Harbor uses tabs everywhere, so match that in the new files.")
        let s4 = SuggestionSource(id: "s4", kind: "dictation", role: "user", origin: "jot",
                                  scope: .init(),
                                  timestamp: "2026-09-24T09:20:00Z",
                                  text: "Keep the diff focused.")
        let selection = SourceSelector.select(SuggestionRequest(target: target, sources: [s1, s2, s3, s4]))
        XCTAssertEqual(selection.selected.map(\.id), ["s2", "s4", "s1"])
        XCTAssertEqual(selection.excluded, [.init(id: "s3", reason: .unrelatedScope)])
    }

    func testGroundingPromptSeparatesIncomingMessagesFromUserEvidence() {
        let target = SuggestionTarget(app: "Codex", mode: .reply, purpose: "agent-prompt", project: "lumen-api",
                                      before: "", after: "", requestedAt: "2026-09-24T09:40:00Z")
        let assistant = SuggestionSource(id: "a1", kind: "assistant-response", role: "assistant", origin: "codex",
                                         scope: .init(project: "lumen-api"), timestamp: "2026-09-24T09:38:00Z",
                                         text: "Do you prefer tabs or spaces?")
        let user = SuggestionSource(id: "u1", kind: "meeting-transcript", role: "user", origin: "jot",
                                    scope: .init(project: "lumen-api"), timestamp: "2026-09-24T09:00:00Z",
                                    text: "Keep the config changes in one PR.")
        XCTAssertFalse(SuggestionPrompt.hasReplyGroundingSource([assistant]))
        XCTAssertTrue(SuggestionPrompt.hasReplyGroundingSource([assistant, user]))
        XCTAssertEqual(SuggestionPrompt.groundingEvidence(from: [assistant, user]), [user])

        let req = SuggestionPrompt.groundingRequest(candidate: "tabs", for: SuggestionRequest(target: target, sources: [assistant, user]),
                                                    sources: [assistant, user])
        XCTAssertEqual(req.maximumResponseTokens, SuggestionPrompt.maximumGroundingTokens)
        XCTAssertTrue(req.prompt.contains("Message being replied to"))
        XCTAssertTrue(req.prompt.contains("User and meeting statements"))
        XCTAssertTrue(SuggestionPrompt.isGroundedVerdict("YES"))
        XCTAssertTrue(SuggestionPrompt.isGroundedVerdict("yes."))
        XCTAssertTrue(SuggestionPrompt.isGroundedVerdict("GROUNDED"))
        XCTAssertFalse(SuggestionPrompt.isGroundedVerdict("NO"))
        XCTAssertFalse(SuggestionPrompt.isGroundedVerdict("UNGROUNDED"))
        XCTAssertFalse(SuggestionPrompt.isGroundedVerdict(""))
    }

    func testGenerateReplyPreChecksAssistantOnlyAndRunsBoundedGroundingCheck() async throws {
        let blank = try blank()
        let target = SuggestionTarget(app: "Codex", mode: .reply, purpose: "agent-prompt", project: "lumen-api",
                                      before: "", after: "", requestedAt: "2026-09-24T09:40:00Z")
        let assistant = SuggestionSource(id: "a1", kind: "assistant-response", role: "assistant", origin: "codex",
                                         scope: .init(project: "lumen-api"), timestamp: "2026-09-24T09:38:00Z",
                                         text: "Should I add a guard there?")
        let user = SuggestionSource(id: "u1", kind: "dictation", role: "user", origin: "jot",
                                    scope: .init(project: "lumen-api"), timestamp: "2026-09-24T09:30:00Z",
                                    text: "Once we know the cause, I want a nil guard in ExportFormatter.write.")

        final class Counter: @unchecked Sendable { var calls = 0 }

        // 1. Assistant-only sources abstain immediately without calling the model.
        let zeroCounter = Counter()
        let assistantOnly = try await SuggestionPresentation.generateReply(
            input: SuggestionRequest(target: target, sources: [assistant]), sources: [assistant],
            singleLine: false, draft: blank, placeholder: nil, context: nil
        ) { _ in zeroCounter.calls += 1; return "unexpected" }
        XCTAssertEqual(zeroCounter.calls, 0)
        XCTAssertEqual(assistantOnly, .notice(text: "No suggestion from this context.", reason: "no-user-context"))

        // 2. Echoed assistant question is rejected deterministically before calling the verifier.
        let echoCounter = Counter()
        let echoed = try await SuggestionPresentation.generateReply(
            input: SuggestionRequest(target: target, sources: [user, assistant]), sources: [user, assistant],
            singleLine: false, draft: blank, placeholder: nil, context: nil
        ) { _ in echoCounter.calls += 1; return "Should I add a guard there?" }
        XCTAssertEqual(echoCounter.calls, 1)
        XCTAssertEqual(echoed, .notice(text: "No suggestion: the result only repeated text on screen.", reason: "copies-context"))

        // 3. Ungrounded verdict abstains cleanly with `ungrounded-reply`.
        let ungroundedCounter = Counter()
        let ungrounded = try await SuggestionPresentation.generateReply(
            input: SuggestionRequest(target: target, sources: [user, assistant]), sources: [user, assistant],
            singleLine: false, draft: blank, placeholder: nil, context: nil
        ) { _ in
            ungroundedCounter.calls += 1
            return ungroundedCounter.calls == 1 ? "I prefer tabs." : "NO"
        }
        XCTAssertEqual(ungroundedCounter.calls, 2)
        XCTAssertEqual(ungrounded, .notice(text: "No suggestion from this context.", reason: "ungrounded-reply"))

        // 4. Grounded verdict shows the reply card.
        let groundedCounter = Counter()
        let grounded = try await SuggestionPresentation.generateReply(
            input: SuggestionRequest(target: target, sources: [user, assistant]), sources: [user, assistant],
            singleLine: false, draft: blank, placeholder: nil, context: nil
        ) { _ in
            groundedCounter.calls += 1
            return groundedCounter.calls == 1 ? "Yes, add a nil guard in ExportFormatter.write." : "YES"
        }
        XCTAssertEqual(groundedCounter.calls, 2)
        XCTAssertEqual(grounded, .card(candidate: "Yes, add a nil guard in ExportFormatter.write.",
                                       title: "Suggested reply", action: "Tab to insert"))

        // 5. History entry recognizes the new typed reason codes.
        XCTAssertEqual(SuggestionHistoryEntry.Reason(code: "no-user-context"), .noUserContext)
        XCTAssertEqual(SuggestionHistoryEntry.Reason(code: "ungrounded-reply"), .ungroundedReply)
    }
}
