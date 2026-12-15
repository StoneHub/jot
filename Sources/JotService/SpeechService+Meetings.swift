import AppKit
import Foundation
import JotCore
import JotEngine

/// Meetings: ambient capture with a name, and an export when it ends. Session titles set over the socket land here too.
extension SpeechService {
    /// A meeting is ambient capture with a name, and an export when it ends.
    public func startMeeting(_ title: String) async {
        if let failure = recording.startupFailure {
            library.countUsage([.meeting(.startFailed)])
            post(.meetingStartFailed, failure)
            return
        }
        guard !recording.isQuitting else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            library.countUsage([.meeting(.startFailed)])
            post(.meetingStartFailed, "Give the meeting a name first.")
            return
        }
        do {
            try await startAmbient()
            guard ambientEnabled else { throw JotError.message("Ambient capture did not start.") }
            meetingTitle = trimmed
            let store = library.store, id = timeline.sessionID
            meetingParts = [id]
            try await storeExecutor.submit { try store?.setTitle(sessionID: id, title: trimmed) }.value
            library.refreshSessions()
            library.countUsage([.meeting(.started)])
        } catch {
            meetingTitle = nil
            library.countUsage([.meeting(.startFailed)])
            post(.meetingStartFailed, error.localizedDescription)
        }
    }

    /// Renames the running meeting: the name goes on its session now and on any continuation after an automatic pause.
    public func renameMeeting(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard meetingTitle != nil, !trimmed.isEmpty, let id = timeline.activeSessionID else { return }
        meetingTitle = trimmed; library.renameSession(id, title: trimmed)
    }

    /// Names any session from the socket. Naming the running meeting's session renames the meeting too, so the Live chip and a continuation after an automatic pause use the new name.
    public func setSessionTitle(_ id: String, title: String) async throws {
        let store = library.store
        guard !(await library.waitForDeletion(id)) else { throw JotError.message("Session was deleted.") }
        try await storeExecutor.submit { try store?.setTitle(sessionID: id, title: title) }.value
        library.refreshSessions()
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if meetingTitle != nil, id == timeline.activeSessionID, !trimmed.isEmpty { meetingTitle = trimmed }
    }

    /// A meeting kept through an automatic pause records on into a new session under the same name. End meeting exports
    /// every part, and TranscriptExport.write adds " (2)" to a duplicate file name.
    public func continueMeeting() async throws {
        guard let meetingTitle, ambientEnabled else { return }
        let store = library.store, id = timeline.sessionID
        if !meetingParts.contains(id) { meetingParts.append(id) }
        try await storeExecutor.submit { try store?.setTitle(sessionID: id, title: meetingTitle) }.value
        library.refreshSessions()
    }

    /// The longest End meeting waits for cleanup: one phrase's cleanup deadline and a little more.
    static let meetingCleanupWait = LiveCleanup.livePhraseCleanupTimeout + .seconds(3)

    /// Closes and exports the named session while continuous listening immediately
    /// continues in a fresh untitled session. Returns the exported files, oldest part first, and none for a meeting with
    /// nothing transcribed; a refusal or failed export throws, with the same text in the notice.
    @discardableResult
    public func endMeeting() async throws -> [URL] {
        func failure(_ message: String) -> JotError {
            library.countUsage([.meeting(.endFailed)])
            post(.meetingEndFailed, message)
            return JotError.message(message)
        }
        guard !pauseRequested else {
            throw failure("Wait for Pause to finish before exporting the meeting.")
        }
        guard !dictation.isActive, !dictation.isPending else {
            throw failure("Finish the held dictation before ending the meeting.")
        }
        let id = timeline.sessionID
        let parts = meetingParts.filter { $0 != id } + [id]
        let generation = lifecycle.generation
        if ambientEnabled { drainAudio(); timeline.flushAmbient(final: true) }
        let throughOffset = timeline.ambientOffset
        timeline.endSessionAudio(runPass: true)
        if let meetingStartedAt { library.countUsage([.meetingLength(.init(seconds: dependencies.now().timeIntervalSince(meetingStartedAt)))]) }
        meetingTitle = nil
        if ambientEnabled {
            timeline.beginSession(at: dependencies.now())
            recordEvent(.started, "Listening continued in a fresh session after meeting export.")
            transcriber.kick()
        }
        // A stalled recognizer keeps the meeting's last blocks queued for a restart; the export takes what was recognized and says so.
        var recognitionUnfinished = false
        if lifecycle.acceptsWork(generation) {
            recognitionUnfinished = !(await transcriber.waitUntilProcessed(sessionID: id, through: throughOffset))
            if !lifecycle.acceptsWork(generation) {
                throw failure("Meeting export interrupted. Saved transcripts remain in Sessions; no file was exported.")
            }
        }
        // The last phrase is cleaned after it is recognized; the file waits for the cleaned text, up to about one phrase's
        // cleanup deadline. A longer queue exports what is cleaned by then, and the rest as recognized, and says so.
        var cleanupUnfinished = false
        // Pause does not wait for optional cleanup, so an earlier part may still be cleaning too.
        let liveCleanup = self.cleanup
        let cleaning = { parts.contains { liveCleanup.isCleaning(session: $0) } }
        if lifecycle.acceptsWork(generation), cleaning() {
            let waiting = "Cleaning up the meeting's last words before export…"
            post(.meetingExporting, waiting)
            let deadline = ContinuousClock.now + Self.meetingCleanupWait
            do {
                try await MeetingExportWait.wait(isValid: { lifecycle.acceptsWork(generation) },
                    isComplete: { !cleaning() || ContinuousClock.now >= deadline })
            } catch {
                throw failure("Meeting export interrupted. Saved transcripts remain in Sessions; no file was exported.")
            }
            if notice == waiting { notice = "" }
            cleanupUnfinished = cleaning()
        }
        library.refreshSessions()
        // A meeting with nothing transcribed ends quietly; there is no file to show. Earlier parts were already
        // drained by the automatic pause that ended them.
        var files: [URL] = []
        do {
            for part in parts {
                if let url = try await exportIfTranscribed(part) { files.append(url) }
            }
        } catch {
            guard !files.isEmpty else { throw failure(error.localizedDescription) }
            NSWorkspace.shared.activateFileViewerSelecting(files)
            throw failure("Saved \(files.count) of the meeting's parts, then: \(error.localizedDescription)")
        }
        guard !files.isEmpty else {
            guard !recognitionUnfinished else {
                throw failure("Nothing was exported: recognition stalled with the meeting's speech still waiting. Choose Unload Models, then Resume, to recognize it, then export it from Sessions.")
            }
            library.countUsage([.meeting(.empty)]); return []
        }
        library.countUsage([.meeting(.exported)])
        NSWorkspace.shared.activateFileViewerSelecting(files)
        var notes: [String] = []
        if files.count > 1 { notes.append("The meeting was paused along the way, so it was saved as \(files.count) files.") }
        if recognitionUnfinished { notes.append("Exported before recognition finished: speech still waiting for recognition is missing. Choose Unload Models, then Resume, to recognize it, then export it again from Sessions.") }
        if cleanupUnfinished { notes.append("Exported before cleanup finished: the last lines are as recognized. Export it again from Sessions once cleanup is done.") }
        if !notes.isEmpty { post(recognitionUnfinished || cleanupUnfinished ? .meetingExportedUncleaned : .meetingSavedInParts, notes.joined(separator: " ")) }
        return files
    }

    private func exportIfTranscribed(_ id: String) async throws -> URL? {
        let store = library.store
        guard try await storeExecutor.perform({ try store?.session(id: id).isEmpty }) == false else { return nil }
        return try await library.exportSession(id)
    }
}
