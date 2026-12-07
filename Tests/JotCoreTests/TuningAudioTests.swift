import AVFoundation
import XCTest
@testable import JotCore

final class TuningAudioTests: XCTestCase {
    private var directory: URL!
    private var kept: URL { directory.appendingPathComponent("tuning-audio", isDirectory: true) }
    private let day: TimeInterval = 24 * 60 * 60
    private var tuningKey: AudioEncryptionKey!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-tuning-audio-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tuningKey = .derived(from: .scratch, purpose: "jot.tuning-audio.v1")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    /// A finished session file as `SessionAudioWriter` writes it: chunk-encrypted mono 16 kHz Float32.
    private func sessionFile(_ samples: [Float], key: AudioEncryptionKey = .random()) throws -> (URL, AudioEncryptionKey) {
        let url = directory.appendingPathComponent("session-\(UUID().uuidString).jotaudio")
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StoreError.database("Could not create test session audio file.")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let writer = try EncryptedAudioWriter(handle: handle, key: key, encoding: .float32)
        try writer.append(samples.withUnsafeBufferPointer { Data(buffer: $0) })
        try writer.finish()
        return (url, key)
    }

    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private func permissions(_ url: URL) -> Int? { (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue }
    private func write(_ name: String, bytes: Int, written: Date) throws {
        let url = kept.appendingPathComponent(name)
        try Data(count: bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: url.path)
    }

    private func legacyWAVData(samples: [Int16], channels: UInt16 = 1, rate: UInt32 = 16_000, extraChunk: Data? = nil) -> Data {
        let dataBytes = UInt32(samples.count * MemoryLayout<Int16>.size)
        var body = Data()
        func text(_ s: String) { body.append(contentsOf: s.utf8) }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { body.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { body.append(contentsOf: $0) } }
        if let extraChunk {
            text("JUNK"); u32(UInt32(extraChunk.count)); body.append(extraChunk)
            if extraChunk.count % 2 == 1 { body.append(0) }
        }
        text("fmt "); u32(16)
        u16(1); u16(channels); u32(rate); u32(rate * UInt32(channels) * 2); u16(channels * 2); u16(16)
        text("data"); u32(dataBytes)
        for sample in samples { withUnsafeBytes(of: sample.littleEndian) { body.append(contentsOf: $0) } }
        var wav = Data("RIFF".utf8)
        withUnsafeBytes(of: UInt32(4 + body.count).littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(body)
        return wav
    }

    func testHeaderDescribesMonoSixteenKilohertz16BitPCM() {
        let expected: [UInt8] = [
            0x52, 0x49, 0x46, 0x46, 0x2a, 0x00, 0x00, 0x00,  // "RIFF", 42 bytes follow: 36 of header and 6 of samples
            0x57, 0x41, 0x56, 0x45,                          // "WAVE"
            0x66, 0x6d, 0x74, 0x20, 0x10, 0x00, 0x00, 0x00,  // "fmt ", 16 bytes
            0x01, 0x00, 0x01, 0x00,                          // PCM, one channel
            0x80, 0x3e, 0x00, 0x00,                          // 16,000 samples a second
            0x00, 0x7d, 0x00, 0x00,                          // 32,000 bytes a second
            0x02, 0x00, 0x10, 0x00,                          // 2 bytes a frame, 16 bits a sample
            0x64, 0x61, 0x74, 0x61, 0x06, 0x00, 0x00, 0x00,  // "data", 6 bytes
        ]
        XCTAssertEqual(Array(TuningAudio.header(sampleCount: 3)), expected)
    }

    /// Multi-chunk encrypted audio stays encrypted at rest and exports cleanly to a 16-bit WAV that AVAudioFile reads.
    func testKeepWritesEncryptedAudioAndExportsToAVAudioFileWAV() throws {
        let samples = (0..<300_000).map { Float($0 % 1_000) / 1_000 - 0.5 }
        let (session, sessionKey) = try sessionFile(samples)
        let before = try Data(contentsOf: session)
        let url = try TuningAudio.keep(session, sessionKey: sessionKey, tuningKey: tuningKey, sessionID: "session-1", in: kept)
        XCTAssertEqual(url, TuningAudio.url(sessionID: "session-1", in: kept))
        XCTAssertEqual(url.lastPathComponent, "session-1.jotaudio")
        XCTAssertEqual(try Data(contentsOf: session), before, "The session file is only read")
        XCTAssertEqual(names(kept), ["session-1.jotaudio"], "No half-written copy is left")
        XCTAssertTrue(EncryptedAudio.hasMagicHeader(url))
        XCTAssertTrue(TuningAudio.hasEncryptedFiles(in: kept))
        XCTAssertEqual(permissions(url), 0o600)
        XCTAssertEqual(permissions(kept), 0o700)

        let exportedURL = directory.appendingPathComponent("exported.wav")
        let exported = try TuningAudio.exportWAV(from: url, key: tuningKey, to: exportedURL)
        XCTAssertEqual(exported.bytes, 44 + samples.count * 2)
        XCTAssertEqual(permissions(exportedURL), 0o600)

        let file = try AVAudioFile(forReading: exportedURL, commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertEqual(file.length, 300_000)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.fileFormat.commonFormat, .pcmFormatInt16)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 300_000))
        try file.read(into: buffer)
        let read = Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData)[0], count: Int(buffer.frameLength)))
        XCTAssertEqual(read.count, samples.count)
        XCTAssertTrue(zip(read, samples).allSatisfy { abs($0 - $1) <= 2 / 32_768 }, "The WAV holds the session's samples to 16 bits")
    }

    /// Samples outside -1...1 are clamped rather than wrapped, and a NaN becomes silence.
    func testSamplesAreClampedTo16Bits() throws {
        let (session, sessionKey) = try sessionFile([2, -2, 1, -1, 0.5, -0.5, 0, .nan])
        let url = try TuningAudio.keep(session, sessionKey: sessionKey, tuningKey: tuningKey, sessionID: "loud", in: kept)
        let wavURL = directory.appendingPathComponent("loud.wav")
        _ = try TuningAudio.exportWAV(from: url, key: tuningKey, to: wavURL)
        let data = try Data(contentsOf: wavURL)
        XCTAssertEqual(data.count, 44 + 8 * 2)
        let values = stride(from: 44, to: data.count, by: 2).map { offset in
            Int16(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int16.self) })
        }
        XCTAssertEqual(values, [32_767, -32_767, 32_767, -32_767, 16_384, -16_384, 0, 0])
    }

    func testExportRefusesWrongKeyExistingFileSymlinkAndGitRepo() throws {
        let (session, sessionKey) = try sessionFile([0.25, -0.25, 0.5])
        let url = try TuningAudio.keep(session, sessionKey: sessionKey, tuningKey: tuningKey, sessionID: "guarded", in: kept)

        // Wrong key leaves no destination file
        let wrongDest = directory.appendingPathComponent("wrong.wav")
        XCTAssertThrowsError(try TuningAudio.exportWAV(from: url, key: .random(), to: wrongDest))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wrongDest.path))

        // Existing destination is never overwritten
        let existing = directory.appendingPathComponent("existing.wav")
        try Data("preserve".utf8).write(to: existing)
        XCTAssertThrowsError(try TuningAudio.exportWAV(from: url, key: tuningKey, to: existing))
        XCTAssertEqual(try Data(contentsOf: existing), Data("preserve".utf8))

        // Symlink (pointing to existing target or dangling) is refused
        let linkTarget = directory.appendingPathComponent("target.wav")
        try Data("target".utf8).write(to: linkTarget)
        let link = directory.appendingPathComponent("link.wav")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: linkTarget)
        XCTAssertThrowsError(try TuningAudio.exportWAV(from: url, key: tuningKey, to: link))
        XCTAssertEqual(try Data(contentsOf: linkTarget), Data("target".utf8))

        let dangling = directory.appendingPathComponent("dangling.wav")
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: directory.appendingPathComponent("missing.wav"))
        XCTAssertThrowsError(try TuningAudio.exportWAV(from: url, key: tuningKey, to: dangling))

        // Git repo & git worktree marker ancestors are refused
        let repo = directory.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try TuningAudio.exportWAV(from: url, key: tuningKey, to: repo.appendingPathComponent("nested/out.wav")))

        let worktree = directory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try Data("gitdir: ../repo/.git/worktrees/w\n".utf8).write(to: worktree.appendingPathComponent(".git"))
        XCTAssertThrowsError(try TuningAudio.exportWAV(from: url, key: tuningKey, to: worktree.appendingPathComponent("out.wav")))
    }

    func testMigratePlaintextEncryptsLegacyWAVsPreservesMtimeAndLeavesMalformedFiles() throws {
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        let tenDaysAgo = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded() - 10 * day)

        let validSamples: [Int16] = [100, -200, 327, -400, 500]
        let legacyURL = kept.appendingPathComponent("legacy-a.wav")
        try legacyWAVData(samples: validSamples).write(to: legacyURL)
        try FileManager.default.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: legacyURL.path)

        let junkURL = kept.appendingPathComponent("legacy-b.wav")
        try legacyWAVData(samples: [10, 20, -30], extraChunk: Data([1, 2, 3])).write(to: junkURL)

        let badURL = kept.appendingPathComponent("malformed.wav")
        try Data("not a wav".utf8).write(to: badURL)

        let stereoURL = kept.appendingPathComponent("stereo.wav")
        try legacyWAVData(samples: [1, 2, 3, 4], channels: 2).write(to: stereoURL)

        let report = TuningAudio.migratePlaintext(in: kept, key: tuningKey)
        XCTAssertEqual(report.migrated, ["legacy-a", "legacy-b"])
        XCTAssertEqual(report.failed, ["malformed", "stereo"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: junkURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: badURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stereoURL.path))

        let migratedA = TuningAudio.url(sessionID: "legacy-a", in: kept)
        XCTAssertTrue(EncryptedAudio.hasMagicHeader(migratedA))
        let migratedAttrs = try FileManager.default.attributesOfItem(atPath: migratedA.path)
        let preservedDate = try XCTUnwrap(migratedAttrs[.modificationDate] as? Date)
        XCTAssertEqual(preservedDate.timeIntervalSince1970, tenDaysAgo.timeIntervalSince1970, accuracy: 2.0)

        let exportedA = directory.appendingPathComponent("migrated-a.wav")
        _ = try TuningAudio.exportWAV(from: migratedA, key: tuningKey, to: exportedA)
        let data = try Data(contentsOf: exportedA)
        let exportedSamples = stride(from: 44, to: data.count, by: 2).map { offset in
            Int16(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int16.self) })
        }
        XCTAssertEqual(exportedSamples, validSamples)

        // Idempotent when encrypted copy already exists
        try legacyWAVData(samples: validSamples).write(to: legacyURL)
        let second = TuningAudio.migratePlaintext(in: kept, key: tuningKey)
        XCTAssertEqual(second.migrated, ["legacy-a"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    func testAFailedCopyLeavesNoHalfWrittenFile() throws {
        let (session, sessionKey) = try sessionFile([1, 2, 3])
        // A folder where the encrypted file goes makes the final rename fail after the copy is written.
        try FileManager.default.createDirectory(at: kept.appendingPathComponent("blocked.jotaudio/inside"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try TuningAudio.keep(session, sessionKey: sessionKey, tuningKey: tuningKey, sessionID: "blocked", in: kept))
        XCTAssertEqual(names(kept), ["blocked.jotaudio"])
        XCTAssertThrowsError(try TuningAudio.keep(directory.appendingPathComponent("missing.jotaudio"), sessionKey: sessionKey, tuningKey: tuningKey, sessionID: "missing", in: kept))
        XCTAssertEqual(names(kept), ["blocked.jotaudio"])
    }

    func testFilesPastThirtyDaysExpireAndOthersStay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func file(_ name: String, _ age: TimeInterval) -> TuningAudio.File { .init(name: name, written: now - age, bytes: 1) }
        let files = [
            file("fresh.jotaudio", day),
            file("edge.jotaudio", 30 * day),                 // exactly thirty days old: kept
            file("late.jotaudio", 30 * day + 1),
            file("late-legacy.wav", 30 * day + 1),
            file("captions.srt", 90 * day),                  // not written by Jot
            file("ahead.jotaudio", -2 * day),                // the clock went back
        ]
        XCTAssertEqual(TuningAudio.expired(files, now: now), .init(old: ["late-legacy.wav", "late.jotaudio"]))
    }

    /// A copy writes its .partial file as it goes, so one untouched for a day was left by a crash.
    func testHalfWrittenCopiesExpireAfterADay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let files = [
            TuningAudio.File(name: "copying.jotaudio.partial", written: now - 23 * 60 * 60, bytes: 1),
            TuningAudio.File(name: "crashed.jotaudio.partial", written: now - day - 1, bytes: 1),
            TuningAudio.File(name: "crashed-old.wav.partial", written: now - day - 1, bytes: 1),
        ]
        XCTAssertEqual(TuningAudio.expired(files, now: now), .init(unfinished: ["crashed-old.wav.partial", "crashed.jotaudio.partial"]))
        XCTAssertEqual(TuningAudio.summary(files), .init(count: 0, bytes: 0, oldest: nil), "jot status counts finished files only")
    }

    /// Past 10 GB of kept files the oldest go first, after the 30-day rule. Files that go for their age and half-written copies don't count.
    func testOldestFilesGoOnceKeptFilesPassTenGigabytes() {
        let now = Date(timeIntervalSince1970: 1_800_000_000), gigabyte = 1_000_000_000
        func file(_ name: String, _ age: TimeInterval, _ bytes: Int) -> TuningAudio.File { .init(name: name, written: now - age, bytes: bytes) }
        let files = [
            file("c.jotaudio", day, 9_500_000_000),
            file("old.jotaudio", 31 * day, 5 * gigabyte),
            file("b.jotaudio", 5 * day, gigabyte),
            file("copying.jotaudio.partial", 60, 2 * gigabyte),
            file("a.jotaudio", 10 * day, gigabyte),
        ]
        XCTAssertEqual(TuningAudio.expired(files, now: now), .init(old: ["old.jotaudio"], overLimit: ["a.jotaudio", "b.jotaudio"]))
        let exactlyTen = [file("a.jotaudio", 2 * day, 6 * gigabyte), file("b.jotaudio", day, 4 * gigabyte)]
        XCTAssertEqual(TuningAudio.expired(exactlyTen, now: now), .init(), "Exactly 10 GB stays")
    }

    func testPruneAndDeleteHandleCurrentAndLegacyExtensions() throws {
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        let now = Date()
        try write("old.jotaudio", bytes: 4, written: now - 31 * day)
        try write("new.jotaudio", bytes: 4, written: now - day)
        try write("crashed.jotaudio.partial", bytes: 4, written: now - 40 * day)
        try write("old-wav.wav", bytes: 4, written: now - 31 * day)
        try write("notes.txt", bytes: 4, written: now - 90 * day)
        XCTAssertEqual(TuningAudio.prune(in: kept, now: now), .init(old: ["old-wav", "old"], unfinished: ["crashed"]))
        XCTAssertEqual(names(kept), ["new.jotaudio", "notes.txt"])
        XCTAssertEqual(TuningAudio.prune(in: directory.appendingPathComponent("missing"), now: now), .init())

        try write("new.wav", bytes: 4, written: now - day)
        TuningAudio.delete(sessionID: "new", in: kept)
        XCTAssertEqual(names(kept), ["notes.txt"])
    }

    func testSummaryCountsKeptFiles() throws {
        XCTAssertEqual(TuningAudio.summary(in: kept), .init(count: 0, bytes: 0, oldest: nil))
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        let older = Date(timeIntervalSince1970: 1_790_000_000), newer = Date(timeIntervalSince1970: 1_790_086_400)
        try write("a.jotaudio", bytes: 10, written: newer)
        try write("b.wav", bytes: 20, written: older)
        try write("c.jotaudio.partial", bytes: 5, written: older - day)
        try write("notes.txt", bytes: 7, written: older - day)
        XCTAssertEqual(TuningAudio.summary(in: kept), .init(count: 2, bytes: 30, oldest: older))
    }
}
