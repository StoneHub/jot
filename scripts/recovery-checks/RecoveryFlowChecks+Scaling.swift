import Foundation
import JotCore
import JotEngine
@testable import JotService

extension RecoveryFlowChecks {
    /// Headless before/after measurement harness for #208 (1/10/30-min holds) and #209 (long active session summaries).
    /// Runs wall/main-actor timings separately from SQLite trace instrumentation so tracing never distorts timings.
    @MainActor static func measureSQLiteScaling() async throws {
        setvbuf(stdout, nil, _IONBF, 0)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jot-scaling-measure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        print("=== #208: DictationCoordinator + recoveryText synthetic holds (3s blocks, 8 words/block) ===")
        for (label, minutes, priorRows) in [
            ("1-min hold (0 prior)", 1, 0),
            ("10-min hold (0 prior)", 10, 0),
            ("30-min hold (0 prior)", 30, 0),
            ("10-min hold (5000 prior)", 10, 5_000),
            ("30-min hold (5000 prior)", 30, 5_000),
        ] {
            let blocks = minutes * 20
            let traceRun = try await runHoldScenario(
                directory: root.appendingPathComponent("hold-trace-\(minutes)-\(priorRows)"),
                blocks: blocks, priorRows: priorRows, traceSQL: true
            )
            let timedRun = try await runHoldScenario(
                directory: root.appendingPathComponent("hold-timed-\(minutes)-\(priorRows)"),
                blocks: blocks, priorRows: priorRows, traceSQL: false
            )
            print(String(format: "  %-26s | blocks=%3d | stmts=%7lld | rows=%8lld | fullscan=%9lld | vmSteps=%11lld | wall=%8.2f ms | mainActor=%6.2f ms (maxBlock=%.2f ms) | len=%d",
                (label as NSString).utf8String!,
                blocks,
                traceRun.metrics.statements,
                traceRun.metrics.rowsReturned,
                traceRun.metrics.fullscanSteps,
                traceRun.metrics.vmSteps,
                timedRun.wallMs,
                timedRun.mainActorMs,
                timedRun.maxMainActorBlockMs,
                timedRun.textLength
            ))
        }

        print("")
        print("=== #209: LibraryRows.addCommitted on growing active session (60 blocks x 2 rows) ===")
        for sessionRows in [100, 1_000, 5_000, 10_000] {
            let traceRun = try runSessionSummaryScenario(
                directory: root.appendingPathComponent("sess-trace-\(sessionRows)"),
                existingSessionRows: sessionRows, blocks: 60, traceSQL: true
            )
            let timedRun = try runSessionSummaryScenario(
                directory: root.appendingPathComponent("sess-timed-\(sessionRows)"),
                existingSessionRows: sessionRows, blocks: 60, traceSQL: false
            )
            print(String(format: "  session=%6d rows | 60 blocks | stmts=%5lld (%.1f/blk) | rows=%6lld | fullscan=%9lld | vmSteps=%11lld (%.0f/blk) | wall=%7.2f ms (med=%.3f ms, p95=%.3f ms)",
                sessionRows,
                traceRun.metrics.statements,
                Double(traceRun.metrics.statements) / 60.0,
                traceRun.metrics.rowsReturned,
                traceRun.metrics.fullscanSteps,
                traceRun.metrics.vmSteps,
                Double(traceRun.metrics.vmSteps) / 60.0,
                timedRun.totalMs,
                timedRun.medianMs,
                timedRun.p95Ms
            ))
        }

        print("")
        print("=== #209 (End-to-End SessionLibrary.didSave): Cumulative growing session ===")
        for totalBlocks in [200, 1_000] {
            let traceRun = try await runSessionLibraryScenario(
                directory: root.appendingPathComponent("lib-trace-\(totalBlocks)"),
                blocks: totalBlocks, traceSQL: true
            )
            let timedRun = try await runSessionLibraryScenario(
                directory: root.appendingPathComponent("lib-timed-\(totalBlocks)"),
                blocks: totalBlocks, traceSQL: false
            )
            print(String(format: "  %4d blocks (2 rows/blk) | stmts=%6lld | rows=%7lld | fullscan=%9lld | vmSteps=%11lld | wall=%8.2f ms | mainActor=%6.2f ms",
                totalBlocks,
                traceRun.metrics.statements,
                traceRun.metrics.rowsReturned,
                traceRun.metrics.fullscanSteps,
                traceRun.metrics.vmSteps,
                timedRun.wallMs,
                timedRun.mainActorMs
            ))
        }
    }

    private struct HoldRunResult {
        let metrics: SQLiteQueryMetrics
        let wallMs: Double
        let mainActorMs: Double
        let maxMainActorBlockMs: Double
        let textLength: Int
    }

    @MainActor private static func runHoldScenario(directory: URL, blocks: Int, priorRows: Int, traceSQL: Bool) async throws -> HoldRunResult {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
        if priorRows > 0 {
            let priorStart = baseTime.addingTimeInterval(-Double(priorRows * 4) - 60)
            for i in 0..<priorRows {
                let row = Transcript(id: "prior-\(i)", sessionID: "prior-session-\(i % 20)",
                    startedAt: priorStart, startSeconds: Double(i * 4), endSeconds: Double(i * 4) + 3,
                    text: "prior synthetic utterance number \(i) from earlier meeting",
                    speakerID: "S1", mode: "ambient")
                try store.append(row)
            }
        }

        var now = baseTime
        var delivered: [String] = []
        let service = SpeechService(dependencies: .init(
            infer: { _, job, _ in
                guard !job.samples.isEmpty else { return SpeechOutput(transcripts: [], text: "", processingSeconds: 0) }
                let duration = AudioClock.seconds(samples: job.samples.count)
                let idx = Int(job.samples.first ?? 0)
                let words = (0..<8).map { w -> AttributedWord in
                    let s = Double(w) * (duration / 8.0)
                    let e = Double(w + 1) * (duration / 8.0)
                    return AttributedWord(text: "w\(idx)_\(w)", start: s, end: e, probabilities: [])
                }
                let text = words.map(\.text).joined(separator: " ")
                let row = Transcript(sessionID: job.sessionID, startedAt: job.startedAt,
                    startSeconds: job.offset, endSeconds: job.offset + duration,
                    text: text, mode: "ambient")
                return SpeechOutput(transcripts: [row], text: text, processingSeconds: 0,
                    wordsByTranscript: [row.id: words])
            },
            deliver: { _, text in
                delivered.append(text)
                return .init(verified: true, path: "synthetic", outcome: "verified",
                    targetApp: "synthetic", targetPID: 0, role: "AXTextField", subrole: nil)
            },
            now: { now }))
        service.highlightTargetField = false
        service.muteSpeakersDuringDictation = false
        service.keepAudioForSpeakerPass = false
        service.cleanUpTranscriptions = false
        service.cleanUpDictation = false
        service.beginRecoveryVerification(store: store, startedAt: now)
        defer { service.shutdown() }

        let sessionID = service.timeline.sessionID
        let sessionStarted = service.timeline.sessionStarted
        // Pre-populate ambient rows and words directly (measuring DictationCoordinator.updateAttemptText + finishAttempt,
        // without audio buffer allocation overhead or Transcriber sleep polling).
        service.dictation.begin()
        await service.storeExecutor.flush()

        var wallNs: UInt64 = 0
        var mainActorNs: UInt64 = 0
        var maxMainBlockNs: UInt64 = 0
        var totalMetrics = SQLiteQueryMetrics()

        for block in 1...blocks {
            let offset = Double(block - 1) * 3.0
            let duration = 3.0
            now = sessionStarted.addingTimeInterval(offset + duration)
            let words = (0..<8).map { w in
                StoredWord(transcriptID: "hold-\(block)", position: w, word: "w\(block)_\(w)",
                    startSeconds: offset + Double(w) * 0.35, endSeconds: offset + Double(w) * 0.35 + 0.3, probabilities: [])
            }
            let text = words.map(\.word).joined(separator: " ")
            let row = Transcript(id: "hold-\(block)", sessionID: sessionID, startedAt: sessionStarted,
                startSeconds: offset, endSeconds: offset + duration, text: text, mode: "ambient")
            try store.append(row)
            try store.appendWords(words)

            let job = AudioJob(sessionID: sessionID, startedAt: sessionStarted, offset: offset,
                samples: [], ticket: UUID(), isFinal: false, keepsFillers: true)

            if traceSQL { store.beginQueryMetrics() }
            let t0 = DispatchTime.now().uptimeNanoseconds
            service.dictation.updateAttemptText(for: job)
            let tMain = DispatchTime.now().uptimeNanoseconds - t0
            await service.storeExecutor.flush()
            let tWall = DispatchTime.now().uptimeNanoseconds - t0
            if traceSQL {
                let m = store.endQueryMetrics()
                totalMetrics.statements += m.statements
                totalMetrics.rowsReturned += m.rowsReturned
                totalMetrics.fullscanSteps += m.fullscanSteps
                totalMetrics.vmSteps += m.vmSteps
                totalMetrics.sqlNanoseconds += m.sqlNanoseconds
            }
            wallNs += tWall
            mainActorNs += tMain
            if tMain > maxMainBlockNs { maxMainBlockNs = tMain }
        }

        // Verify exact recovery text match against full recoveryText query
        let expected = try store.recoveryText(from: sessionStarted, through: now)
        let savedAttempt = try store.latestRecoverableDictationAttempt()
        precondition(savedAttempt?.text == expected,
            "Mid-hold saved attempt text diverged from recoveryText (saved len=\(savedAttempt?.text.count ?? -1), expected len=\(expected.count))")

        return HoldRunResult(
            metrics: totalMetrics,
            wallMs: Double(wallNs) / 1_000_000.0,
            mainActorMs: Double(mainActorNs) / 1_000_000.0,
            maxMainActorBlockMs: Double(maxMainBlockNs) / 1_000_000.0,
            textLength: expected.count
        )
    }

    private struct SessionRunResult {
        let metrics: SQLiteQueryMetrics
        let totalMs: Double
        let medianMs: Double
        let p95Ms: Double
    }

    private static func runSessionSummaryScenario(directory: URL, existingSessionRows: Int, blocks: Int, traceSQL: Bool) throws -> SessionRunResult {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        // Seed 30 background sessions (10 rows each) + 1 large active session
        for s in 0..<30 {
            for r in 0..<10 {
                try store.append(Transcript(id: "bg-\(s)-\(r)", sessionID: "bg-\(s)", startedAt: base.addingTimeInterval(-100_000),
                    startSeconds: Double(r * 3), endSeconds: Double(r * 3) + 2, text: "background \(s) \(r)", speakerID: "S1", mode: "ambient"))
            }
        }
        for i in 0..<existingSessionRows {
            try store.append(Transcript(id: "active-\(i)", sessionID: "active-meeting", startedAt: base,
                startSeconds: Double(i * 3), endSeconds: Double(i * 3) + 2.5, text: "active meeting utterance \(i)", speakerID: "S1", mode: "ambient"))
        }
        try store.setTitle(sessionID: "active-meeting", title: "Long Architecture Review")

        var rows = LibraryRows()
        try rows.readRecent(from: store)
        try rows.readSessions(from: store)

        var blockTimingsMs: [Double] = []
        var totalMetrics = SQLiteQueryMetrics()

        for b in 0..<blocks {
            let t = Double((existingSessionRows + b * 2) * 3)
            let saved = [
                Transcript(id: "new-\(b)-a", sessionID: "active-meeting", startedAt: base,
                    startSeconds: t, endSeconds: t + 1.5, text: "block \(b) part a", speakerID: "S1", mode: "ambient"),
                Transcript(id: "new-\(b)-b", sessionID: "active-meeting", startedAt: base,
                    startSeconds: t + 1.5, endSeconds: t + 3.0, text: "block \(b) part b", speakerID: "S2", mode: "ambient"),
            ]
            for item in saved { try store.append(item) }

            if traceSQL { store.beginQueryMetrics() }
            let start = DispatchTime.now().uptimeNanoseconds
            try rows.addCommitted(saved, savedTo: store)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
            if traceSQL {
                let m = store.endQueryMetrics()
                totalMetrics.statements += m.statements
                totalMetrics.rowsReturned += m.rowsReturned
                totalMetrics.fullscanSteps += m.fullscanSteps
                totalMetrics.vmSteps += m.vmSteps
                totalMetrics.sqlNanoseconds += m.sqlNanoseconds
            }
            blockTimingsMs.append(elapsed)
        }

        // Verify parity against full read
        let expectedSessions = try store.sessions(limit: LibraryRows.sessionLimit)
        let expectedRecent = try store.recent(limit: LibraryRows.recentLimit)
        precondition(rows.sessions == expectedSessions, "LibraryRows.sessions diverged from full store read")
        precondition(rows.recent == expectedRecent, "LibraryRows.recent diverged from full store read")

        let sorted = blockTimingsMs.sorted()
        let median = sorted[sorted.count / 2]
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        return SessionRunResult(metrics: totalMetrics, totalMs: blockTimingsMs.reduce(0, +), medianMs: median, p95Ms: p95)
    }

    private struct LibraryRunResult {
        let metrics: SQLiteQueryMetrics
        let wallMs: Double
        let mainActorMs: Double
    }

    @MainActor private static func runSessionLibraryScenario(directory: URL, blocks: Int, traceSQL: Bool) async throws -> LibraryRunResult {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let service = SpeechService()
        service.beginRecoveryVerification(store: store, startedAt: base)
        defer { service.shutdown() }
        service.library.refreshRecent()
        service.library.refreshSessions()
        await service.library.waitForReads()

        var wallNs: UInt64 = 0
        var mainNs: UInt64 = 0
        var totalMetrics = SQLiteQueryMetrics()

        for b in 0..<blocks {
            let t = Double(b * 6)
            let saved = [
                Transcript(id: "e2e-\(b)-a", sessionID: "long-meeting", startedAt: base,
                    startSeconds: t, endSeconds: t + 2.5, text: "e2e block \(b) a", speakerID: "S1", mode: "ambient"),
                Transcript(id: "e2e-\(b)-b", sessionID: "long-meeting", startedAt: base,
                    startSeconds: t + 3, endSeconds: t + 5.5, text: "e2e block \(b) b", speakerID: "S2", mode: "ambient"),
            ]
            for item in saved { try store.append(item) }

            if traceSQL { store.beginQueryMetrics() }
            let t0 = DispatchTime.now().uptimeNanoseconds
            service.library.didSave(saved)
            let tMain = DispatchTime.now().uptimeNanoseconds - t0
            await service.library.waitForReads()
            let tWall = DispatchTime.now().uptimeNanoseconds - t0
            if traceSQL {
                let m = store.endQueryMetrics()
                totalMetrics.statements += m.statements
                totalMetrics.rowsReturned += m.rowsReturned
                totalMetrics.fullscanSteps += m.fullscanSteps
                totalMetrics.vmSteps += m.vmSteps
                totalMetrics.sqlNanoseconds += m.sqlNanoseconds
            }
            wallNs += tWall
            mainNs += tMain
        }

        let expectedSessions = try store.sessions(limit: LibraryRows.sessionLimit)
        precondition(service.library.sessions == expectedSessions, "SessionLibrary.sessions diverged")
        return LibraryRunResult(metrics: totalMetrics, wallMs: Double(wallNs) / 1_000_000.0, mainActorMs: Double(mainNs) / 1_000_000.0)
    }

    private static func isSignaled(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now()) == .success
    }

    /// #208 regression: burst coalescing under store backpressure, cancellation cannot resurrect a discarded attempt,
    /// mid-hold gap persistence, and automatic invalidation on mid-hold row deletion.
    @MainActor static func checkDictationPersistenceCoalescingAndCancellation(directory: URL) async throws {
        let folder = directory.appendingPathComponent("dictation-coalesce-cancel")
        let store = try TranscriptStore(directory: folder, key: .scratch)
        let probe = Probe()
        probe.deliveryFails = false
        let service = SpeechService(dependencies: .init(
            infer: { _, job, _ in probe.infer(job) },
            deliver: { _, text in try probe.deliver(text) },
            now: { probe.now }))
        service.highlightTargetField = false
        service.muteSpeakersDuringDictation = false
        service.keepAudioForSpeakerPass = false
        service.cleanUpTranscriptions = false
        service.cleanUpDictation = false
        service.beginRecoveryVerification(store: store, startedAt: probe.now)
        defer { service.shutdown() }

        let sessionID = service.timeline.sessionID
        let sessionStarted = service.timeline.sessionStarted

        // 1. Burst coalescing under storeExecutor backpressure
        service.dictation.begin()
        await service.storeExecutor.flush()
        for b in 1...15 {
            let offset = Double(b - 1) * 3
            let id = "burst-\(b)"
            let row = Transcript(id: id, sessionID: sessionID, startedAt: sessionStarted,
                startSeconds: offset, endSeconds: offset + 3, text: "word\(b)", mode: "ambient")
            try store.append(row)
            try store.appendWords([StoredWord(transcriptID: id, position: 0, word: "word\(b)",
                startSeconds: offset, endSeconds: offset + 2.5, probabilities: [])])
        }

        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blocker = service.storeExecutor.submit {
            started.signal()
            guard release.wait(timeout: .now() + 5) == .success else {
                throw StoreError.invalid("Timed out holding storeExecutor for coalescing check")
            }
        }
        while !Self.isSignaled(started) {
            try await Task.sleep(for: .milliseconds(1))
        }
        store.beginQueryMetrics()
        for b in 1...15 {
            let offset = Double(b - 1) * 3
            probe.now = sessionStarted.addingTimeInterval(offset + 3)
            let job = AudioJob(sessionID: sessionID, startedAt: sessionStarted, offset: offset,
                samples: [], ticket: UUID(), isFinal: false, keepsFillers: true)
            service.dictation.updateAttemptText(for: job)
        }
        release.signal()
        try await blocker.value
        await service.storeExecutor.flush()
        let burstMetrics = store.endQueryMetrics()
        let expectedBurst = (1...15).map { "word\($0)" }.joined(separator: " ")
        let savedBurst = try store.latestRecoverableDictationAttempt()
        precondition(savedBurst?.text == expectedBurst, "Coalesced burst missed words: \(savedBurst?.text ?? "nil")")
        precondition(burstMetrics.statements <= 10, "Burst of 15 updates did not coalesce (statements=\(burstMetrics.statements))")

        // 2. Mid-hold gap persistence and mid-hold deletion invalidation
        service.dictation.markGap("Synthetic audio gap")
        try store.deleteTranscripts(ids: ["burst-5"])
        let jobAfterDelete = AudioJob(sessionID: sessionID, startedAt: sessionStarted, offset: 45,
            samples: [], ticket: UUID(), isFinal: false, keepsFillers: true)
        service.dictation.updateAttemptText(for: jobAfterDelete)
        await service.storeExecutor.flush()
        let afterDelete = try store.latestRecoverableDictationAttempt()
        let expectedAfterDelete = try store.recoveryText(from: sessionStarted, through: probe.now)
        precondition(afterDelete?.text == expectedAfterDelete, "Mid-hold deletion left stale cached text")
        precondition(afterDelete?.hasGap == true, "Mid-hold gap was not persisted")

        // 3. Cancellation while updates are queued must never resurrect the discarded attempt
        service.dictation.cancelTap()
        await service.storeExecutor.flush()
        let afterFirstCancel = try store.latestRecoverableDictationAttempt()
        precondition(afterFirstCancel == nil, "cancelTap left discarded attempt behind")

        service.dictation.begin()
        await service.storeExecutor.flush()
        let cancelStarted = DispatchSemaphore(value: 0)
        let cancelRelease = DispatchSemaphore(value: 0)
        let cancelBlocker = service.storeExecutor.submit {
            cancelStarted.signal()
            guard cancelRelease.wait(timeout: .now() + 5) == .success else {
                throw StoreError.invalid("Timed out holding storeExecutor for cancellation check")
            }
        }
        while !Self.isSignaled(cancelStarted) {
            try await Task.sleep(for: .milliseconds(1))
        }
        for b in 16...20 {
            let offset = Double(b - 1) * 3
            probe.now = sessionStarted.addingTimeInterval(offset + 3)
            let job = AudioJob(sessionID: sessionID, startedAt: sessionStarted, offset: offset,
                samples: [], ticket: UUID(), isFinal: false, keepsFillers: true)
            service.dictation.updateAttemptText(for: job)
        }
        service.dictation.cancelTap()
        cancelRelease.signal()
        try await cancelBlocker.value
        await service.storeExecutor.flush()
        let afterQueuedCancel = try store.latestRecoverableDictationAttempt()
        precondition(afterQueuedCancel == nil, "Queued updates resurrected a cancelled dictation attempt")
        print("PASS: held-dictation updates coalesce under backpressure, invalidate on mid-hold deletes/gaps, and never resurrect cancelled attempts.")
    }

    /// #209 regression: interleaved SessionLibrary.didSave (including duplicate delivery), refreshSessions,
    /// renameSession, and cleanup stay bit-for-bit identical to full store reads.
    @MainActor static func checkSessionLibraryConcurrencyAndParity(directory: URL) async throws {
        let folder = directory.appendingPathComponent("library-summary-concurrency")
        let store = try TranscriptStore(directory: folder, key: .scratch)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let service = SpeechService()
        service.beginRecoveryVerification(store: store, startedAt: base)
        defer { service.shutdown() }

        for i in 0..<120 {
            try store.append(Transcript(id: "seed-\(i)", sessionID: "meeting-a", startedAt: base,
                startSeconds: Double(i * 2), endSeconds: Double(i * 2 + 1),
                text: "seed \(i)", speakerID: "S1", mode: "ambient"))
        }
        service.library.refreshRecent()
        service.library.refreshSessions()
        await service.library.waitForReads()

        for b in 0..<25 {
            let offset = Double((120 + b * 2) * 2)
            let saved = [
                Transcript(id: "live-\(b)-a", sessionID: "meeting-a", startedAt: base,
                    startSeconds: offset, endSeconds: offset + 1, text: "live \(b) a", speakerID: "S1", mode: "ambient"),
                Transcript(id: "live-\(b)-b", sessionID: "meeting-a", startedAt: base,
                    startSeconds: offset + 1, endSeconds: offset + 2, text: "live \(b) b", speakerID: "S2", mode: "ambient"),
            ]
            for row in saved { try store.append(row) }
            // Deliver twice and interleave async refreshes and renames.
            service.library.didSave(saved)
            service.library.didSave([saved[0], saved[0], saved[1]])
            if b % 5 == 0 {
                service.library.refreshSessions()
                service.library.renameSession("meeting-a", title: "Sync \(b)")
            }
            if b % 7 == 0 {
                _ = try store.setReadablePhrase(["Cleaned \(b)."], for: [saved[0]])
                service.library.didClean([saved[0]], texts: [saved[0].id: "Cleaned \(b)."])
            }
        }
        await service.library.waitForReads()
        await service.storeExecutor.flush()
        try await libraryMatchesStore(service, store, "interleaved duplicate didSave, refreshSessions, renameSession, and cleanup")
        print("PASS: interleaved SessionLibrary.didSave (including duplicates), refreshes, renames, and cleanup match full store summaries.")
    }
}
