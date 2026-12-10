import JotCore
import XCTest
@testable import JotEngine

final class EncryptedFloat32SourceTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-enc-source-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRandomAccessWindowedReadsCrossChunksAndMatchPlainSamples() throws {
        let samples = (0..<23).map { Float($0) * 0.5 - 3.0 }
        let key = AudioEncryptionKey.random()
        let url = directory.appendingPathComponent("samples.jotaudio")
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StoreError.database("Could not create test file.")
        }
        let handle = try FileHandle(forWritingTo: url)
        let writer = try EncryptedAudioWriter(handle: handle, key: key, encoding: .float32, chunkPlaintextBytes: 16)
        try writer.append(samples.withUnsafeBufferPointer { Data(buffer: $0) })
        try writer.finish()
        try handle.close()

        let source = try EncryptedFloat32Source(url: url, key: key)
        XCTAssertEqual(source.sampleCount, samples.count)

        var span = [Float](repeating: 0, count: 10)
        try span.withUnsafeMutableBufferPointer {
            try source.copySamples(into: $0.baseAddress!, offset: 2, count: 10)
        }
        XCTAssertEqual(span, Array(samples[2..<12]))

        // Re-read backwards across chunk boundary (cache miss -> chunk 0..1) and cache hit
        var early = [Float](repeating: 0, count: 5)
        try early.withUnsafeMutableBufferPointer {
            try source.copySamples(into: $0.baseAddress!, offset: 1, count: 5)
        }
        XCTAssertEqual(early, Array(samples[1..<6]))

        // Tail read near end of file only writes available samples
        var tail = [Float](repeating: -999, count: 6)
        try tail.withUnsafeMutableBufferPointer {
            try source.copySamples(into: $0.baseAddress!, offset: 20, count: 6)
        }
        XCTAssertEqual(Array(tail.prefix(3)), Array(samples[20..<23]))
        XCTAssertEqual(Array(tail.dropFirst(3)), [-999, -999, -999])

        // Out-of-bounds offset is a no-op
        var empty = [Float](repeating: -1, count: 2)
        try empty.withUnsafeMutableBufferPointer {
            try source.copySamples(into: $0.baseAddress!, offset: 23, count: 2)
            try source.copySamples(into: $0.baseAddress!, offset: -1, count: 2)
        }
        XCTAssertEqual(empty, [-1, -1])

        // ArrayFloat32Source matches the same slice behavior
        let arraySource = ArrayFloat32Source(samples: samples)
        XCTAssertEqual(arraySource.sampleCount, samples.count)
        var arraySpan = [Float](repeating: 0, count: 10)
        try arraySpan.withUnsafeMutableBufferPointer {
            try arraySource.copySamples(into: $0.baseAddress!, offset: 2, count: 10)
        }
        XCTAssertEqual(arraySpan, Array(samples[2..<12]))
    }

    func testSequentialAndRandomReadsUse4ChunkLRUCacheAndBitExactBulkCopy() throws {
        // 8 chunks of 64 bytes (16 Float32 samples/chunk) = 128 samples total, covering negative, zero, subnormal, and large values.
        var samples = (0..<128).map { idx -> Float in
            Float(idx - 64) * 0.125 + Float(idx % 7) * 0.0001
        }
        samples[0] = -0.0
        samples[1] = Float.leastNonzeroMagnitude
        samples[63] = -Float.greatestFiniteMagnitude / 1e30
        samples[127] = 12345.678

        let key = AudioEncryptionKey.random()
        let url = directory.appendingPathComponent("lru-8chunks.jotaudio")
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StoreError.database("Could not create test file.")
        }
        let handle = try FileHandle(forWritingTo: url)
        let writer = try EncryptedAudioWriter(handle: handle, key: key, encoding: .float32, chunkPlaintextBytes: 64)
        try writer.append(samples.withUnsafeBufferPointer { Data(buffer: $0) })
        try writer.finish()
        try handle.close()

        let source = try EncryptedFloat32Source(url: url, key: key)
        XCTAssertEqual(source.sampleCount, samples.count)
        XCTAssertEqual(source.chunkReadCount, 0)

        // Sequential windowed reads across all 8 chunks decrypt each chunk exactly once.
        var reconstructed: [Float] = []
        var offset = 0
        while offset < samples.count {
            let take = min(10, samples.count - offset)
            var slice = [Float](repeating: 0, count: take)
            try slice.withUnsafeMutableBufferPointer {
                try source.copySamples(into: $0.baseAddress!, offset: offset, count: take)
            }
            reconstructed.append(contentsOf: slice)
            offset += take
        }
        XCTAssertEqual(reconstructed.map(\.bitPattern), samples.map(\.bitPattern),
            "Bulk memcpy Float32 decoding must preserve exact IEEE-754 bit patterns")
        XCTAssertEqual(source.chunkReadCount, 8)

        // Cache now holds the 4 most recently read chunks: [7, 6, 5, 4].
        // Random overlapping reads across chunks 4..7 must hit cache with 0 extra decrypts.
        for (readOffset, readCount) in [(64, 24), (96, 32), (70, 50), (112, 16), (64, 64)] {
            var buf = [Float](repeating: 0, count: readCount)
            try buf.withUnsafeMutableBufferPointer {
                try source.copySamples(into: $0.baseAddress!, offset: readOffset, count: readCount)
            }
            XCTAssertEqual(buf.map(\.bitPattern), Array(samples[readOffset..<(readOffset + readCount)]).map(\.bitPattern))
        }
        XCTAssertEqual(source.chunkReadCount, 8, "4-chunk LRU cache must serve back-and-forth reads within 4 chunks without re-decrypting")

        // Touch chunks 5, 6, 7 so chunk 4 is strictly the least-recently-used entry, then read chunk 0.
        var probe = [Float](repeating: 0, count: 4)
        for chunkIdx in [5, 6, 7] {
            try probe.withUnsafeMutableBufferPointer {
                try source.copySamples(into: $0.baseAddress!, offset: chunkIdx * 16, count: 4)
            }
        }
        XCTAssertEqual(source.chunkReadCount, 8)

        // Reading chunk 0 misses (+1) and evicts LRU chunk 4; cache is now [0, 7, 6, 5].
        try probe.withUnsafeMutableBufferPointer {
            try source.copySamples(into: $0.baseAddress!, offset: 0, count: 4)
        }
        XCTAssertEqual(probe.map(\.bitPattern), Array(samples[0..<4]).map(\.bitPattern))
        XCTAssertEqual(source.chunkReadCount, 9)

        // Chunks 5, 6, 7, 0 are still cached (0 extra decrypts).
        for chunkIdx in [5, 6, 7, 0] {
            try probe.withUnsafeMutableBufferPointer {
                try source.copySamples(into: $0.baseAddress!, offset: chunkIdx * 16, count: 4)
            }
        }
        XCTAssertEqual(source.chunkReadCount, 9)

        // Re-reading evicted chunk 4 misses (+1).
        try probe.withUnsafeMutableBufferPointer {
            try source.copySamples(into: $0.baseAddress!, offset: 4 * 16, count: 4)
        }
        XCTAssertEqual(probe.map(\.bitPattern), Array(samples[64..<68]).map(\.bitPattern))
        XCTAssertEqual(source.chunkReadCount, 10)
    }
}
