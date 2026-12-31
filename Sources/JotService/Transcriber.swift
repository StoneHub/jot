import Foundation
import JotCore
import JotEngine

private struct TranscriberSavedBlock: Sendable {
    let rows: [Transcript]
    let failure: String?
}

/// Chunk-to-row recognition: the queue of audio the listening timeline cuts, one recognition at a time, and saving each block's rows and word evidence before cleanup runs.
@MainActor
public final class Transcriber {
    /// Cut chunks waiting for recognition, oldest first. The listening timeline hands them to `enqueue`.
    private(set) var jobs: [AudioJob] = []
    /// Samples in `jobs`, kept alongside so the listening timeline can read the queue's length on every chunk it cuts.
    private var queuedSampleCount = 0
    private(set) var processing: Task<Void, Never>?
    private var processingJob: AudioJob?
    /// When the block being recognized was handed to the pipeline, on the system uptime clock, and under which lifecycle generation.
    private var processingBegan: Double?
    private var processingGeneration: UInt64?
    /// Counts the blocks taken, so a block abandoned and taken again is told apart from its first run when that run ends.
    private var run = 0
    /// A block in recognition this long with no answer counts as stalled: the waits on it give up and say so, instead of
    /// holding Pause or a released dictation forever. A block is at most a few seconds of audio, which even a loaded Mac
    /// answers well inside this. The recovery harness lowers it.
    var stallSeconds = 30.0
    /// Audio in the block being recognized, for the diagnostics' buffered figure.
    private(set) var inFlightAudioSeconds = 0.0
    private(set) var recognitionFailures = 0
    /// No screen shows these, so they are not published: they change on every recognition, and publishing them would tell the window to redraw.
    private(set) var processedAudioSeconds = 0.0
    private(set) var lastTranscriptAt: Date?
    /// The Activity screen shows these and redraws with the CPU readout once a second, so they are not published either: they change after every recognition, including the silent chunk recognized every 0.8 seconds of quiet. Queued audio counts the chunk the same tick has just cut, before the worker takes it, so publishing it told the whole window to redraw whenever the status second landed on a chunk close, about every four seconds of quiet.
    public private(set) var lagSeconds = 0.0
    public private(set) var lastInferenceSeconds = 0.0
    /// Whether the last block taken for recognition closed its recognition window. A block that follows a closed one and closes its own holds a whole utterance, not the first second of continuing speech.
    private var lastJobWasFinal = true
    /// Set by the service's once-a-second status work, and cleared when models unload.
    public var queuedSeconds = 0.0
    /// Retained by each recognition task so its siblings and callbacks remain valid until it finishes.
    private unowned let owner: AnyObject
    private let library: SessionLibrary
    private let cleanup: LiveCleanup
    private let pipeline: SpeechPipeline
    private let settings: JotSettings
    private let infer: @MainActor (SpeechPipeline, AudioJob, TranscriptionTuning) async throws -> SpeechOutput
    private let now: @MainActor () -> Date
    private let lifecycle: () -> ServiceLifecycle
    private let recordFailure: (String, String) -> Void
    private let setNotice: (String) -> Void
    private let recordPerformance: (PerformanceJob) -> Void
    private let recognitionEnded: () -> Void
    private let recordedRows: (AudioJob, [Transcript]) -> Void
    private let recognitionCompleted: (AudioJob) -> Void
    private let recognitionFailed: (AudioJob) -> Void

    init(owner: AnyObject, library: SessionLibrary, cleanup: LiveCleanup, pipeline: SpeechPipeline, settings: JotSettings,
         infer: @escaping @MainActor (SpeechPipeline, AudioJob, TranscriptionTuning) async throws -> SpeechOutput,
         now: @escaping @MainActor () -> Date, lifecycle: @escaping () -> ServiceLifecycle,
         recordFailure: @escaping (String, String) -> Void, setNotice: @escaping (String) -> Void,
         recordPerformance: @escaping (PerformanceJob) -> Void, recognitionEnded: @escaping () -> Void,
         recordedRows: @escaping (AudioJob, [Transcript]) -> Void,
         recognitionCompleted: @escaping (AudioJob) -> Void,
         recognitionFailed: @escaping (AudioJob) -> Void) {
        self.owner = owner
        self.library = library
        self.cleanup = cleanup
        self.pipeline = pipeline; self.settings = settings; self.infer = infer; self.now = now
        self.lifecycle = lifecycle; self.recordFailure = recordFailure; self.setNotice = setNotice
        self.recordPerformance = recordPerformance; self.recognitionEnded = recognitionEnded
        self.recordedRows = recordedRows
        self.recognitionCompleted = recognitionCompleted
        self.recognitionFailed = recognitionFailed
    }

    /// Nothing queued and nothing being recognized.
    var isIdle: Bool { processing == nil && jobs.isEmpty }

    /// Seconds of audio waiting in the queue, not counting the block being recognized.
    var queuedAudioSeconds: Double { AudioClock.seconds(samples: queuedSampleCount) }

    /// The block being recognized has gone `stallSeconds` without an answer.
    var isStalled: Bool {
        guard let processingBegan else { return false }
        return ProcessInfo.processInfo.systemUptime - processingBegan > stallSeconds
    }

    /// No block of this session is queued or being recognized.
    func isDone(session id: String) -> Bool { jobs.allSatisfy { $0.sessionID != id } && processing == nil }

    func cancel() { processing?.cancel() }

    /// Queues a cut chunk. `kick` starts it when models are ready and nothing else is being recognized.
    func enqueue(_ job: AudioJob) { jobs.append(job); queuedSampleCount += job.samples.count }

    /// Closes the recognition window of the last queued block, when the timeline withholds the audio that would have continued it:
    /// a final block commits its whole tail instead of holding the last two seconds for a successor that never comes.
    func closeQueuedTail() {
        guard let last = jobs.indices.last, !jobs[last].isFinal else { return }
        jobs[last].isFinal = true
    }

    /// Starts recognizing the oldest queued block when models are ready and nothing else is being recognized. Each block starts the next when it finishes.
    func kick() {
        releaseAbandonedRecognition()
        guard lifecycle().phase == .ready, processing == nil, !jobs.isEmpty else { return }
        let job = jobs.removeFirst()
        queuedSampleCount -= job.samples.count
        let wholeUtterance = job.isFinal && lastJobWasFinal
        lastJobWasFinal = job.isFinal
        processingJob = job
        let generation = lifecycle().generation
        let began = ProcessInfo.processInfo.systemUptime
        processingBegan = began; processingGeneration = generation
        run += 1; let thisRun = run
        let waitSeconds = max(0, began - job.submittedUptime)
        inFlightAudioSeconds = AudioClock.seconds(samples: job.samples.count)
        let owner = owner
        processing = Task {
            defer { withExtendedLifetime(owner) {} }
            var outcome = PerformanceJob.Outcome.completed
            var inferenceSeconds: Double?
            var speechProbability: Double?
            do {
                let output = try await infer(pipeline, job, settings.tuning)
                try Task.checkCancellation()
                guard lifecycle().acceptsWork(generation) else { throw CancellationError() }
                inferenceSeconds = output.processingSeconds
                speechProbability = output.speechProbability.map(Double.init)
                // A lone "Mm-hmm" or "Yeah" in a quiet room is usually a throat clear or a chair; it goes no further than recognition. A leading "Okay," of continuing speech is kept.
                // A held dictation keeps its fillers only when the voice detector clearly heard them: a hold with nothing said decodes the cold microphone's first moments as "Yeah".
                // Post-onset live-tap slices skip VAD (speechProbability is nil) and pass through as already speech-gated.
                let unclear = job.keepsFillers ? (output.speechProbability ?? 1) < NoiseFillers.dictatedConfidence : wholeUtterance
                let fillerOnly = unclear && settings.bool(JotSettings.dropFillerOnlyBlocks) && NoiseFillers.isFillerOnly(output.text)
                outcome = fillerOnly ? .fillerOnly : output.text.isEmpty ? .noSpeech : .completed
                lastInferenceSeconds = output.processingSeconds
                processedAudioSeconds += AudioClock.seconds(samples: job.samples.count)
                lagSeconds = max(0, now().timeIntervalSince(job.startedAt) - job.offset - AudioClock.seconds(samples: job.samples.count))
                // Persist recognition before awaiting optional cleanup. Capture keeps draining while we await.
                let sources = fillerOnly ? [] : output.transcripts
                // A quiet chunk has no rows, so it skips the store; cleanup below still gets its final boundary.
                if !sources.isEmpty, !(await library.waitForDeletion(job.sessionID)) {
                    // Live must see recognition before the model's cleanup suspension. It adds each row once it is saved, without re-reading the session, so a row saved before a later one fails still shows.
                    // Recent rows, Sessions and Dictations take in every saved row when the block ends, even when a later row or the words fail.
                    // Word evidence is kept in the session's clock so a saved session can be regrouped later.
                    let words = sources.flatMap { transcript in
                        (output.wordsByTranscript[transcript.id] ?? []).enumerated().map { position, word in
                            StoredWord(transcriptID: transcript.id, position: position, word: word.text, startSeconds: job.offset + word.start, endSeconds: job.offset + word.end, probabilities: word.probabilities)
                        }
                    }
                    guard let store = library.store else { throw JotError.message("Transcript storage is unavailable.") }
                    let operation = library.storeExecutor.submit { () -> TranscriberSavedBlock in
                        var saved: [Transcript] = []
                        do {
                            for transcript in sources {
                                try store.append(transcript)
                                saved.append(transcript)
                            }
                            if !words.isEmpty { try store.appendWords(words) }
                            return TranscriberSavedBlock(rows: saved, failure: nil)
                        } catch {
                            return TranscriberSavedBlock(rows: saved, failure: error.localizedDescription)
                        }
                    }
                    let result = try await operation.value
                    // A delete submitted after this write may still be settling. On failure
                    // the saved prefix remains valid; on success it must not return to Live.
                    if !(await library.waitForDeletion(job.sessionID)) {
                        for transcript in result.rows { library.appendLive([transcript]) }
                        library.didSave(result.rows)
                        if let failure = result.failure { throw JotError.message(failure) }
                        if !sources.isEmpty {
                            lastTranscriptAt = now()
                            recordedRows(job, result.rows)
                        }
                    }
                }
                if !(await library.waitForDeletion(job.sessionID)) {
                    if !job.isLiveDictation {
                        cleanup.scheduleCleanup(sources: sources, final: job.isFinal)
                    }
                    recognitionCompleted(job)
                }
            } catch {
                outcome = error is CancellationError ? .cancelled : .failed
                recognitionFailures += 1
                recognitionFailed(job)
                // A final block that fails still ends its session's phrase. Left buffered, the session's rows would be cleaned
                // only when a later session's first row arrived, after a relabel may have split them, and that late cleanup
                // is refused; a boundary now cleans them while the session is still unsettled for relabels.
                if job.isFinal, !library.sessionIsDeleted(job.sessionID) { cleanup.endPhrase(session: job.sessionID) }
                if !(error is CancellationError) { recordFailure(error.localizedDescription, job.sessionID) }
                if lifecycle().acceptsWork(generation) {
                    setNotice("Ambient: \(error.localizedDescription). Transcript insertion was not completed.")
                }
            }
            // recordPerformance stamps the time the block finished.
            recordPerformance(.init(elapsedSeconds: 0,
                mode: .ambient, outcome: outcome,
                audioSeconds: AudioClock.seconds(samples: job.samples.count), queueWaitSeconds: waitSeconds,
                inferenceSeconds: inferenceSeconds, completionSeconds: max(0, ProcessInfo.processInfo.systemUptime - job.submittedUptime),
                cleanupSeconds: nil, deliverySeconds: nil, speechProbability: speechProbability))
            // A run abandoned when the models were unloaded has already left these; the queue moved on without it.
            if run == thisRun { clearProcessing() }
            // Only an idle app needs a redraw when recognition releases Install Update.
            // The recovery harness feeds ambient audio without starting a microphone, so
            // canInstallUpdate alone is true there even while listening is active.
            recognitionEnded()
            kick()
        }
    }

    private func clearProcessing() {
        inFlightAudioSeconds = 0
        processingJob = nil; processingBegan = nil; processingGeneration = nil
        processing = nil
    }

    /// A block taken before the models were unloaded belongs to a finished generation: its answer, if one ever comes, is
    /// discarded by the generation check, so once the models are loaded again the queue must not wait for it. The block
    /// goes back to the front of the queue, so the restarted recognizer takes it first and its audio is not lost.
    private func releaseAbandonedRecognition() {
        guard let generation = processingGeneration, let job = processingJob,
              lifecycle().phase == .ready, !lifecycle().acceptsWork(generation) else { return }
        processing?.cancel()
        clearProcessing()
        jobs.insert(job, at: 0); queuedSampleCount += job.samples.count
    }

    /// Returns once every block of the session up to `offset` that was queued or being recognized when called has been
    /// recognized. Returns false instead when recognition stalls on a block (see `stallSeconds`): the blocks stay queued for
    /// a restarted recognizer, and the caller goes on with what was recognized, saying so.
    func waitUntilProcessed(sessionID: String, through offset: Double) async -> Bool {
        let barrierTickets = Set(jobs.filter { $0.sessionID == sessionID && $0.offset <= offset }.map(\.ticket)
            + (processingJob.map { $0.sessionID == sessionID ? [$0.ticket] : [] } ?? []))
        while !Task.isCancelled,
              jobs.contains(where: { barrierTickets.contains($0.ticket) }) ||
              processingJob.map({ barrierTickets.contains($0.ticket) }) == true {
            kick()
            // A sub-minimum tail has no inference job. Everything schedulable is done.
            if processing == nil && jobs.allSatisfy({ $0.sessionID != sessionID }) { break }
            if isStalled { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}
