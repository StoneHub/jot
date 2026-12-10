import XCTest
@testable import JotCore

final class EncryptedAudioTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-enc-audio-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func writeEncrypted(
        _ name: String,
        plaintext: Data,
        key: AudioEncryptionKey,
        encoding: EncryptedAudioEncoding,
        chunkPlaintextBytes: Int = 64,
        appendSizes: [Int]? = nil
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StoreError.database("Could not create test file.")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let writer = try EncryptedAudioWriter(handle: handle, key: key, encoding: encoding, chunkPlaintextBytes: chunkPlaintextBytes)
        if let appendSizes {
            var cursor = plaintext.startIndex
            for size in appendSizes where cursor < plaintext.endIndex {
                let end = min(cursor + size, plaintext.endIndex)
                try writer.append(plaintext[cursor..<end])
                cursor = end
            }
            if cursor < plaintext.endIndex {
                try writer.append(plaintext[cursor..<plaintext.endIndex])
            }
        } else {
            try writer.append(plaintext)
        }
        try writer.finish()
        return url
    }

    private func readAll(_ url: URL, key: AudioEncryptionKey, expectedEncoding: EncryptedAudioEncoding) throws -> Data {
        let reader = try EncryptedAudioReader(url: url, key: key, expectedEncoding: expectedEncoding)
        defer { reader.close() }
        var out = Data()
        for index in 0..<reader.chunkCount {
            out.append(try reader.readChunk(index))
        }
        return out
    }

    func testRoundTripSingleExactBoundaryMultiChunkAndEmpty() throws {
        let key = AudioEncryptionKey.random()

        // Empty
        let emptyURL = try writeEncrypted("empty.jotaudio", plaintext: Data(), key: key, encoding: .float32, chunkPlaintextBytes: 64)
        XCTAssertTrue(EncryptedAudio.hasMagicHeader(emptyURL))
        let emptyReader = try EncryptedAudioReader(url: emptyURL, key: key, expectedEncoding: .float32)
        XCTAssertEqual(emptyReader.chunkCount, 0)
        XCTAssertEqual(emptyReader.sampleCount, 0)
        emptyReader.close()

        // Partial single chunk (20 bytes Float32 = 5 samples)
        let partialSamples: [Float] = [1.5, -2.25, 0, 3.75, 42]
        let partialPlain = partialSamples.withUnsafeBufferPointer { Data(buffer: $0) }
        let partialURL = try writeEncrypted("partial.jotaudio", plaintext: partialPlain, key: key, encoding: .float32, chunkPlaintextBytes: 64)
        let partialReader = try EncryptedAudioReader(url: partialURL, key: key, expectedEncoding: .float32)
        XCTAssertEqual(partialReader.chunkCount, 1)
        XCTAssertEqual(partialReader.sampleCount, 5)
        partialReader.close()
        XCTAssertEqual(try readAll(partialURL, key: key, expectedEncoding: .float32), partialPlain)

        // Exact chunk boundary (64 bytes = 16 Float32 samples), ensuring final chunk still authenticates cleanly
        let exactSamples = (0..<16).map { Float($0) * 0.25 }
        let exactPlain = exactSamples.withUnsafeBufferPointer { Data(buffer: $0) }
        let exactURL = try writeEncrypted("exact.jotaudio", plaintext: exactPlain, key: key, encoding: .float32, chunkPlaintextBytes: 64, appendSizes: [16, 16, 16, 16])
        XCTAssertEqual(try readAll(exactURL, key: key, expectedEncoding: .float32), exactPlain)

        // Multi-chunk Int16 (148 bytes = 74 samples across 3 chunks: 64 + 64 + 20)
        let pcmSamples = (0..<74).map { Int16($0 - 30) }
        let pcmPlain = pcmSamples.withUnsafeBufferPointer { Data(buffer: $0) }
        let pcmA = try writeEncrypted("pcm-a.jotaudio", plaintext: pcmPlain, key: key, encoding: .int16, chunkPlaintextBytes: 64, appendSizes: [30, 50, 40, 28])
        let pcmB = try writeEncrypted("pcm-b.jotaudio", plaintext: pcmPlain, key: key, encoding: .int16, chunkPlaintextBytes: 64)

        let rawA = try Data(contentsOf: pcmA)
        let rawB = try Data(contentsOf: pcmB)
        XCTAssertEqual(rawA.prefix(4), EncryptedAudio.magic)
        XCTAssertNotEqual(rawA, rawB, "Per-file salt must produce distinct ciphertext for identical input under the same key")
        XCTAssertNil(rawA.range(of: pcmPlain), "Plaintext audio bytes must not appear in the encrypted file")

        let reader = try EncryptedAudioReader(url: pcmA, key: key, expectedEncoding: .int16)
        XCTAssertEqual(reader.chunkCount, 3)
        XCTAssertEqual(reader.sampleCount, 74)
        // Random-access read out of order
        XCTAssertEqual(try reader.readChunk(2), pcmPlain.subdata(in: 128..<148))
        XCTAssertEqual(try reader.readChunk(0), pcmPlain.subdata(in: 0..<64))
        XCTAssertEqual(try reader.readChunk(1), pcmPlain.subdata(in: 64..<128))
        reader.close()
    }

    func testWrongKeyTruncationAndTamperingAreRejected() throws {
        let key = AudioEncryptionKey.random()
        let plain = (0..<40).map { Float($0) }.withUnsafeBufferPointer { Data(buffer: $0) } // 160 bytes: chunks 64, 64, 32
        let url = try writeEncrypted("valid.jotaudio", plaintext: plain, key: key, encoding: .float32, chunkPlaintextBytes: 64)
        let validBytes = try Data(contentsOf: url)

        // Wrong key & mismatched domain-separated key
        XCTAssertThrowsError(try EncryptedAudioReader(url: url, key: AudioEncryptionKey.random(), expectedEncoding: .float32))
        let master = StoreKey.random()
        let urlDomainA = try writeEncrypted("domain-a.jotaudio", plaintext: plain, key: .derived(from: master, purpose: "a"), encoding: .float32, chunkPlaintextBytes: 64)
        XCTAssertThrowsError(try EncryptedAudioReader(url: urlDomainA, key: .derived(from: master, purpose: "b"), expectedEncoding: .float32))

        // Unexpected sample encoding
        XCTAssertThrowsError(try EncryptedAudioReader(url: url, key: key, expectedEncoding: .int16))

        // Truncating cleanly on chunk 0 boundary fails open immediately because chunk 0 was sealed with isFinal=false
        let oneChunkTruncated = directory.appendingPathComponent("truncated-chunk-boundary.jotaudio")
        try validBytes.prefix(EncryptedAudio.headerBytes + 64 + EncryptedAudio.tagBytes).write(to: oneChunkTruncated)
        XCTAssertThrowsError(try EncryptedAudioReader(url: oneChunkTruncated, key: key, expectedEncoding: .float32))

        // Corrupting header salt fails authentication
        var badHeader = validBytes
        badHeader[15] ^= 0xFF
        let badHeaderURL = directory.appendingPathComponent("bad-header.jotaudio")
        try badHeader.write(to: badHeaderURL)
        XCTAssertThrowsError(try EncryptedAudioReader(url: badHeaderURL, key: key, expectedEncoding: .float32))

        // Corrupting chunk 0 ciphertext fails readChunk(0)
        var badChunk0 = validBytes
        badChunk0[EncryptedAudio.headerBytes + 3] ^= 0x01
        let badChunk0URL = directory.appendingPathComponent("bad-chunk0.jotaudio")
        try badChunk0.write(to: badChunk0URL)
        let reader0 = try EncryptedAudioReader(url: badChunk0URL, key: key, expectedEncoding: .float32)
        XCTAssertThrowsError(try reader0.readChunk(0))
        reader0.close()

        // Swapping chunk 0 and chunk 1 fails on both chunks (chunk index nonce + AAD)
        var swapped = validBytes
        let stride = 64 + EncryptedAudio.tagBytes
        let c0 = validBytes.subdata(in: EncryptedAudio.headerBytes..<(EncryptedAudio.headerBytes + stride))
        let c1 = validBytes.subdata(in: (EncryptedAudio.headerBytes + stride)..<(EncryptedAudio.headerBytes + 2 * stride))
        swapped.replaceSubrange(EncryptedAudio.headerBytes..<(EncryptedAudio.headerBytes + stride), with: c1)
        swapped.replaceSubrange((EncryptedAudio.headerBytes + stride)..<(EncryptedAudio.headerBytes + 2 * stride), with: c0)
        let swappedURL = directory.appendingPathComponent("swapped.jotaudio")
        try swapped.write(to: swappedURL)
        let swappedReader = try EncryptedAudioReader(url: swappedURL, key: key, expectedEncoding: .float32)
        XCTAssertThrowsError(try swappedReader.readChunk(0))
        XCTAssertThrowsError(try swappedReader.readChunk(1))
        swappedReader.close()
    }

    func testCursorBufferHandlesMixedSmallLargeAppendsAndRandomPread() throws {
        let key = AudioEncryptionKey.random()
        // 150 Float32 samples = 600 bytes => 9 full 64-byte chunks + 24-byte final chunk (10 chunks total).
        let samples = (0..<150).map { Float($0) * 0.75 - 40.0 }
        let plain = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        // Mix: large initial direct-slice append (>2 chunks), tiny appends (<1 chunk), exact chunk, large append with existing tail, final tail.
        let sizes = [140, 12, 16, 20, 64, 212, 8, 128]
        let url = try writeEncrypted(
            "mixed-cursor.jotaudio",
            plaintext: plain,
            key: key,
            encoding: .float32,
            chunkPlaintextBytes: 64,
            appendSizes: sizes
        )

        let reader = try EncryptedAudioReader(url: url, key: key, expectedEncoding: .float32)
        defer { reader.close() }
        XCTAssertEqual(reader.chunkCount, 10)
        XCTAssertEqual(reader.sampleCount, samples.count)

        // Sequential sweep
        var seq = Data()
        for idx in 0..<reader.chunkCount {
            seq.append(try reader.readChunk(idx))
        }
        XCTAssertEqual(seq, plain)

        // Repeated random-order reads via pread
        for idx in [9, 0, 5, 2, 8, 1, 9, 4, 7, 3, 6, 0] {
            let start = idx * 64
            let end = min(start + 64, plain.count)
            XCTAssertEqual(try reader.readChunk(idx), plain.subdata(in: start..<end))
        }
    }
}
