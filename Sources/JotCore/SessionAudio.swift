import Foundation

/// Where an ambient session's audio waits for the speaker pass. A file is named <sessionID>.jotaudio and holds chunk-encrypted mono 16 kHz Float32 samples.
public enum SessionAudioPaths {
    public static var directory: URL { JotPaths.directory.appendingPathComponent("audio", isDirectory: true) }

    public static func url(sessionID: String, in directory: URL = Self.directory) -> URL {
        directory.appendingPathComponent(sessionID + ".\(EncryptedAudio.fileExtension)", isDirectory: false)
    }

    /// User-only, like the rest of the service data.
    public static func prepareDirectory(_ directory: URL = Self.directory) throws { try preparePrivateDirectory(directory) }

    /// Stale audio files from an earlier run (current encrypted `.jotaudio` or legacy `.f32`).
    public static func staleURLs(except sessionID: String, in directory: URL = Self.directory) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return files.filter {
            ($0.pathExtension == EncryptedAudio.fileExtension || $0.pathExtension == "f32")
                && $0.deletingPathExtension().lastPathComponent != sessionID
        }
    }

    /// Session ids of the files an earlier run left behind. Only the running session may have a file here.
    public static func staleSessionIDs(except sessionID: String, in directory: URL = Self.directory) -> [String] {
        Array(Set(staleURLs(except: sessionID, in: directory).map { $0.deletingPathExtension().lastPathComponent })).sorted()
    }
}
