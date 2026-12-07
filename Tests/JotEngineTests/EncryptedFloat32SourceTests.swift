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
}
