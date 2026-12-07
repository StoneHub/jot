import Darwin
import Foundation

/// Session audio kept to tune recognition while `keepTuningAudio` is on. Before the speaker pass reads and deletes a
/// session's encrypted audio, a copy goes to `tuning-audio/<sessionID>.jotaudio` in the Jot directory as chunk-encrypted
/// 16 kHz mono 16-bit PCM. The folder is outside `audio/`, so the launch cleanup of stale session files leaves it alone.
/// At launch and each time a file is added, kept files more than 30 days old are deleted, then the oldest while the rest
/// total more than 10 GB.
public enum TuningAudio {
    /// One file in the folder: its name, when it was last written, and its size.
    struct File: Sendable, Equatable {
        let name: String
        let written: Date
        let bytes: Int
    }

    /// The kept files, for `jot status`, and the limits pruning holds them to. `oldest` is left out when there are none.
    public struct Summary: Sendable, Equatable, Encodable {
        public let count: Int
        public let bytes: Int
        public let oldest: Date?
        public var limitBytes = TuningAudio.maximumBytes
        public var limitDays = Int(TuningAudio.maximumAge / (24 * 60 * 60))
    }

    /// What pruning deletes, oldest first: file names from `expired`, session ids from `prune`.
    public struct Pruned: Sendable, Equatable {
        /// Kept audio more than 30 days old.
        public var old: [String] = []
        /// The oldest kept audio, while the rest total more than 10 GB.
        public var overLimit: [String] = []
        /// Copies a crash left half-written.
        public var unfinished: [String] = []
    }

    public struct Exported: Sendable, Equatable {
        public let path: String
        public let bytes: Int
        public let durationSeconds: Double
    }

    public struct MigrationReport: Sendable, Equatable {
        public var migrated: [String] = []
        public var failed: [String] = []
    }

    static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    /// 10 GB, as Finder counts it: about 87 hours of 16-bit audio.
    static let maximumBytes = 10_000_000_000
    static let partialMaximumAge: TimeInterval = 24 * 60 * 60
    static let sampleRate: UInt32 = 16_000
    /// The header bytes the RIFF size counts: all 44 but the RIFF tag and the size itself.
    private static let headerBytesAfterRIFFSize: UInt32 = 36
    /// The most samples a WAV's 32-bit sizes can describe. A session file holds at most two hours, far fewer.
    static let maximumSamples = Int(UInt32.max - headerBytesAfterRIFFSize) / MemoryLayout<Int16>.size
    /// Copies and migrations process at most 1 MiB at a time, so a two-hour session never sits in memory whole.
    static let chunkBytes = 1 << 20

    public static var directory: URL { JotPaths.directory.appendingPathComponent("tuning-audio", isDirectory: true) }

    public static func url(sessionID: String, in directory: URL = Self.directory) -> URL {
        directory.appendingPathComponent(sessionID + ".\(EncryptedAudio.fileExtension)", isDirectory: false)
    }

    public static func legacyURL(sessionID: String, in directory: URL = Self.directory) -> URL {
        directory.appendingPathComponent(sessionID + ".wav", isDirectory: false)
    }

    /// True when `directory` contains at least one encrypted `.jotaudio` tuning recording.
    public static func hasEncryptedFiles(in directory: URL = Self.directory) -> Bool {
        files(in: directory).contains { $0.name.hasSuffix(".\(EncryptedAudio.fileExtension)") }
    }

    /// The 44-byte header of a mono 16 kHz 16-bit PCM WAV of `sampleCount` samples, little-endian.
    static func header(sampleCount: Int) -> Data {
        precondition(sampleCount >= 0 && sampleCount <= maximumSamples)
        let dataBytes = UInt32(sampleCount * MemoryLayout<Int16>.size)
        var header = Data()
        func text(_ value: String) { header.append(contentsOf: Array(value.utf8)) }
        func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
        text("RIFF"); u32(headerBytesAfterRIFFSize + dataBytes); text("WAVE")
        text("fmt "); u32(16)
        u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        text("data"); u32(dataBytes)
        return header
    }

    /// One Float32 sample as 16-bit PCM: clamped to -1...1 so a loud peak saturates rather than wraps, and a NaN is silence.
    static func pcm16(_ sample: Float) -> Int16 {
        guard !sample.isNaN else { return 0 }
        return Int16((max(-1, min(1, sample)) * Float(Int16.max)).rounded())
    }

    /// Re-encrypts a finished session file (chunk-encrypted mono 16 kHz Float32) into chunk-encrypted 16-bit PCM for
    /// `sessionID`. The copy streams through `<sessionID>.jotaudio.partial` and renames atomically once complete.
    @discardableResult
    public static func keep(_ sessionFile: URL, sessionKey: AudioEncryptionKey, tuningKey: AudioEncryptionKey,
                            sessionID: String, in directory: URL = Self.directory) throws -> URL {
        let reader = try EncryptedAudioReader(url: sessionFile, key: sessionKey, expectedEncoding: .float32)
        defer { reader.close() }
        guard reader.sampleCount <= maximumSamples else { throw StoreError.invalid("Session audio is too long for a WAV file.") }
        // User-only, like the rest of the service data.
        try preparePrivateDirectory(directory)
        let target = url(sessionID: sessionID, in: directory)
        let partial = target.appendingPathExtension("partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StoreError.database("Could not create the tuning audio file.")
        }
        do {
            let output = try FileHandle(forWritingTo: partial)
            do {
                let writer = try EncryptedAudioWriter(handle: output, key: tuningKey, encoding: .int16)
                for chunkIndex in 0..<reader.chunkCount {
                    try autoreleasepool {
                        let chunk = try reader.readChunk(chunkIndex)
                        guard chunk.count % MemoryLayout<Float>.size == 0 else {
                            throw StoreError.database("Session audio chunk ended before sample alignment.")
                        }
                        let count = chunk.count / MemoryLayout<Float>.size
                        var converted = Data(count: count * MemoryLayout<Int16>.size)
                        chunk.withUnsafeBytes { floats in
                            converted.withUnsafeMutableBytes { pcm in
                                for index in 0..<count {
                                    let sample = floats.loadUnaligned(fromByteOffset: index * MemoryLayout<Float>.size, as: Float.self)
                                    pcm.storeBytes(of: pcm16(sample).littleEndian, toByteOffset: index * MemoryLayout<Int16>.size, as: Int16.self)
                                }
                            }
                        }
                        try writer.append(converted)
                    }
                }
                try writer.finish()
                try output.close()
            } catch { try? output.close(); throw error }
            guard rename(partial.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        return target
    }

    /// Decrypts a kept `.jotaudio` tuning recording into a `0600` plaintext 16 kHz mono 16-bit WAV at `destination`,
    /// refusing overwrites, symlinks, and any destination inside a git repository.
    public static func exportWAV(from source: URL, key: AudioEncryptionKey, to destination: URL) throws -> Exported {
        let dest = destination.standardizedFileURL
        guard !dest.path.isEmpty, dest.lastPathComponent != ".git", !isInsideGitRepository(dest) else {
            throw StoreError.invalid("Refusing to write decrypted audio inside a git repository: \(dest.path)")
        }
        let src = source.standardizedFileURL
        guard isRegularUserFile(src) else {
            throw StoreError.invalid("Tuning audio must be a readable regular file owned by this user.")
        }
        let reader = try EncryptedAudioReader(url: src, key: key, expectedEncoding: .int16)
        defer { reader.close() }
        guard reader.sampleCount <= maximumSamples else {
            throw StoreError.invalid("Tuning audio exceeds maximum WAV sample length.")
        }
        let fd = Darwin.open(dest.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            if errno == EEXIST {
                throw StoreError.invalid("Destination already exists or is a symbolic link: \(dest.path)")
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        _ = fchmod(fd, 0o600)
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try output.write(contentsOf: header(sampleCount: reader.sampleCount))
            for index in 0..<reader.chunkCount {
                try autoreleasepool {
                    try output.write(contentsOf: try reader.readChunk(index))
                }
            }
            try output.close()
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
        let wavBytes = 44 + reader.sampleCount * MemoryLayout<Int16>.size
        return Exported(path: dest.path, bytes: wavBytes, durationSeconds: Double(reader.sampleCount) / Double(sampleRate))
    }

    /// Encrypts pre-upgrade plaintext `tuning-audio/*.wav` files in place while preserving modification dates.
    /// Malformed or unreadable `.wav` files are left untouched and reported in `failed`.
    @discardableResult
    public static func migratePlaintext(in directory: URL = Self.directory, key: AudioEncryptionKey) -> MigrationReport {
        var report = MigrationReport()
        let urls = ((try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []).filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for wavURL in urls {
            let id = wavURL.deletingPathExtension().lastPathComponent
            guard isRegularUserFile(wavURL) else {
                report.failed.append(id)
                continue
            }
            let encryptedURL = url(sessionID: id, in: directory)
            if FileManager.default.fileExists(atPath: encryptedURL.path) {
                if let verified = try? EncryptedAudioReader(url: encryptedURL, key: key, expectedEncoding: .int16) {
                    verified.close()
                    if (try? FileManager.default.removeItem(at: wavURL)) != nil {
                        report.migrated.append(id)
                    } else {
                        report.failed.append(id)
                    }
                } else {
                    report.failed.append(id)
                }
                continue
            }
            do {
                try migrateSingleWAV(wavURL, to: encryptedURL, key: key)
                report.migrated.append(id)
            } catch {
                report.failed.append(id)
            }
        }
        return report
    }

    private static func migrateSingleWAV(_ wavURL: URL, to encryptedURL: URL, key: AudioEncryptionKey) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: wavURL.path)
        let modificationDate = attributes[.modificationDate] as? Date
        let input = try FileHandle(forReadingFrom: wavURL)
        defer { try? input.close() }
        let fileSize = try input.seekToEnd()
        let (dataOffset, dataBytes) = try parsePCM16WAV(input, fileSize: fileSize)
        let partial = encryptedURL.appendingPathExtension("partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StoreError.database("Could not create encrypted tuning audio file.")
        }
        do {
            let output = try FileHandle(forWritingTo: partial)
            do {
                let writer = try EncryptedAudioWriter(handle: output, key: key, encoding: .int16)
                try input.seek(toOffset: dataOffset)
                var remaining = dataBytes
                while remaining > 0 {
                    try autoreleasepool {
                        let toRead = min(remaining, chunkBytes)
                        guard let chunk = try input.read(upToCount: toRead), chunk.count == toRead else {
                            throw StoreError.database("Legacy WAV audio ended unexpectedly.")
                        }
                        try writer.append(chunk)
                        remaining -= chunk.count
                    }
                }
                try writer.finish()
                try output.close()
            } catch { try? output.close(); throw error }
            let verification = try EncryptedAudioReader(url: partial, key: key, expectedEncoding: .int16)
            let verifiedSamples = verification.sampleCount
            verification.close()
            guard verifiedSamples == dataBytes / MemoryLayout<Int16>.size else {
                throw StoreError.database("Migrated tuning audio verification mismatch.")
            }
            if let modificationDate {
                try? FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: partial.path)
            }
            guard rename(partial.path, encryptedURL.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try FileManager.default.removeItem(at: wavURL)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    private static func parsePCM16WAV(_ handle: FileHandle, fileSize: UInt64) throws -> (dataOffset: UInt64, dataBytes: Int) {
        guard fileSize >= 44, fileSize <= UInt64(Int.max) else {
            throw StoreError.invalid("Malformed legacy WAV size.")
        }
        try handle.seek(toOffset: 0)
        guard let riff = try handle.read(upToCount: 12), riff.count == 12 else {
            throw StoreError.invalid("Malformed legacy WAV header.")
        }
        let riffBytes = [UInt8](riff)
        guard Array(riffBytes[0..<4]) == Array("RIFF".utf8), Array(riffBytes[8..<12]) == Array("WAVE".utf8) else {
            throw StoreError.invalid("Not a RIFF WAVE file.")
        }
        var offset: UInt64 = 12
        var fmtValidated = false
        while offset + 8 <= fileSize {
            try handle.seek(toOffset: offset)
            guard let chunkHeader = try handle.read(upToCount: 8), chunkHeader.count == 8 else {
                throw StoreError.invalid("Truncated WAV chunk header.")
            }
            let chunkID = Data(chunkHeader.prefix(4))
            let chunkSize = UInt64(chunkHeader.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            })
            let payloadOffset = offset + 8
            guard payloadOffset <= fileSize, chunkSize <= fileSize - payloadOffset else {
                throw StoreError.invalid("WAV chunk extends past end of file.")
            }
            if chunkID == Data("fmt ".utf8) {
                guard !fmtValidated, chunkSize >= 16,
                      let fmt = try handle.read(upToCount: 16), fmt.count == 16 else {
                    throw StoreError.invalid("Invalid WAV fmt chunk.")
                }
                let audioFormat = fmt.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt16.self)) }
                let channels = fmt.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self)) }
                let rate = fmt.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
                let bitsPerSample = fmt.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: 14, as: UInt16.self)) }
                guard audioFormat == 1, channels == 1, rate == sampleRate, bitsPerSample == 16 else {
                    throw StoreError.invalid("Unsupported WAV audio format for migration.")
                }
                fmtValidated = true
            } else if chunkID == Data("data".utf8) {
                guard fmtValidated else { throw StoreError.invalid("WAV data chunk precedes fmt chunk.") }
                guard chunkSize % UInt64(MemoryLayout<Int16>.size) == 0,
                      chunkSize / UInt64(MemoryLayout<Int16>.size) <= UInt64(maximumSamples) else {
                    throw StoreError.invalid("Invalid WAV data length.")
                }
                return (payloadOffset, Int(chunkSize))
            }
            let pad = chunkSize % 2
            guard pad <= fileSize - (payloadOffset + chunkSize) || offset + 8 + chunkSize == fileSize else {
                throw StoreError.invalid("Invalid WAV chunk alignment.")
            }
            offset = payloadOffset + chunkSize + pad
        }
        throw StoreError.invalid("Legacy WAV missing data chunk.")
    }

    public static func delete(sessionID: String, in directory: URL = Self.directory) {
        for candidate in [
            url(sessionID: sessionID, in: directory),
            url(sessionID: sessionID, in: directory).appendingPathExtension("partial"),
            legacyURL(sessionID: sessionID, in: directory),
            legacyURL(sessionID: sessionID, in: directory).appendingPathExtension("partial")
        ] {
            try? FileManager.default.removeItem(at: candidate)
        }
    }

    /// The kept files to delete at `now`: files written more than 30 days earlier, then the oldest of the rest while they total
    /// more than 10 GB, and copies a crash left half-written a day or more ago. Anything else in the folder is not Jot's and stays.
    static func expired(_ files: [File], now: Date) -> Pruned {
        var pruned = Pruned()
        var kept: [File] = []
        for file in files.sorted(by: { ($0.written, $0.name) < ($1.written, $1.name) }) {
            let age = now.timeIntervalSince(file.written)
            // A copy writes its .partial file as it goes, so one untouched for a day was left by a crash.
            if isPartialFile(file.name) {
                if age > partialMaximumAge { pruned.unfinished.append(file.name) }
            } else if isKeptAudioFile(file.name) {
                if age > maximumAge { pruned.old.append(file.name) } else { kept.append(file) }
            }
        }
        var total = kept.reduce(0) { $0 + $1.bytes }
        for file in kept where total > maximumBytes {
            pruned.overLimit.append(file.name)
            total -= file.bytes
        }
        return pruned
    }

    /// Deletes what `expired` picks and returns the session ids it deleted, so each deletion is logged.
    @discardableResult
    public static func prune(in directory: URL = Self.directory, now: Date) -> Pruned {
        let expired = expired(files(in: directory), now: now)
        func remove(_ names: [String]) -> [String] {
            names.compactMap { name in
                guard (try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))) != nil else { return nil }
                return sessionID(fromFileName: name)
            }
        }
        return Pruned(old: remove(expired.old), overLimit: remove(expired.overLimit), unfinished: remove(expired.unfinished))
    }

    static func summary(_ files: [File]) -> Summary {
        let kept = files.filter { isKeptAudioFile($0.name) }
        return Summary(count: kept.count, bytes: kept.reduce(0) { $0 + $1.bytes }, oldest: kept.map(\.written).min())
    }

    /// How many kept files are stored, their size and the oldest one's date. Reads the folder.
    public static func summary(in directory: URL = Self.directory) -> Summary { summary(files(in: directory)) }

    /// The regular files in the folder; none when it does not exist.
    static func files(in directory: URL) -> [File] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true,
                  let written = values.contentModificationDate else { return nil }
            return File(name: url.lastPathComponent, written: written, bytes: values.fileSize ?? 0)
        }
    }

    private static func isPartialFile(_ name: String) -> Bool {
        name.hasSuffix(".\(EncryptedAudio.fileExtension).partial") || name.hasSuffix(".wav.partial")
    }

    private static func isKeptAudioFile(_ name: String) -> Bool {
        name.hasSuffix(".\(EncryptedAudio.fileExtension)") || name.hasSuffix(".wav")
    }

    private static func sessionID(fromFileName name: String) -> String {
        let base = name.hasSuffix(".partial") ? String(name.dropLast(".partial".count)) : name
        for ext in [".\(EncryptedAudio.fileExtension)", ".wav"] where base.hasSuffix(ext) {
            return String(base.dropLast(ext.count))
        }
        return base
    }

    private static func isRegularUserFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == getuid()
    }

    private static func isInsideGitRepository(_ url: URL) -> Bool {
        var current = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        while true {
            if FileManager.default.fileExists(atPath: current.appendingPathComponent(".git").path) {
                return true
            }
            if current.path == "/" { return false }
            let parent = current.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            if parent.path == current.path { return false }
            current = parent
        }
    }
}
