import FluidAudio

/// Turns one window of 16 kHz mono audio into timed words. `SpeechPipeline` owns everything around it:
/// the speech gate, speaker attribution, and the commit window that decides which words are new.
/// An engine holds its own models, so loading and releasing them is its job too.
public protocol RecognitionEngine: Sendable {
    /// Downloads and loads the models. Loading an engine that is already loaded does nothing.
    func load() async throws
    /// Releases the models; `load()` brings them back.
    func unload() async
    /// Recognizes one bounded window of audio. Word times count from the first sample, so a word the engine hears
    /// in padding it added itself falls after the real audio.
    func recognize(_ samples: [Float]) async throws -> [WordTiming]
}

/// Optional streaming extension for engines that keep continuous acoustic and language context across consecutive
/// `AudioJob`s instead of re-decoding overlapping windows. Returned `WordTiming` values are on the session clock.
public protocol StreamingRecognitionEngine: RecognitionEngine {
    /// True while a continuous recognition stream is open and may hold unfinalized words.
    var hasActiveStream: Bool { get async }
    /// Feeds new 16 kHz mono samples at `sessionOffset` (seconds on the session clock) into the active stream and
    /// returns any newly finalized words with session-clock times. When `isFinal` is true, flushes and closes the
    /// stream so every remaining word is returned.
    func stream(samples: [Float], sessionOffset: Double, isFinal: Bool) async throws -> [WordTiming]
    /// Cancels and discards any open stream (on session boundaries, audio discontinuities, errors, or unload).
    func resetStream() async
}
