import CoreML
import FluidAudio
import Foundation
import JotCore

/// Random-access sample source over a chunk-encrypted Float32 session audio file, caching only the active chunk in RAM.
final class EncryptedFloat32Source: AudioSampleSource, @unchecked Sendable {
    private let reader: EncryptedAudioReader
    private let lock = NSLock()
    private var cachedChunkIndex = -1
    private var cachedSamples: [Float] = []
    let sampleCount: Int

    init(url: URL, key: AudioEncryptionKey) throws {
        reader = try EncryptedAudioReader(url: url, key: key, expectedEncoding: .float32)
        sampleCount = reader.sampleCount
    }

    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        guard count > 0, offset >= 0, offset < sampleCount else { return }
        let total = min(sampleCount - offset, count)
        try lock.withLock {
            let samplesPerChunk = reader.chunkPlaintextBytes / MemoryLayout<Float>.stride
            var written = 0
            while written < total {
                let sampleIndex = offset + written
                let chunkIndex = sampleIndex / samplesPerChunk
                let chunkOffset = sampleIndex % samplesPerChunk
                if cachedChunkIndex != chunkIndex {
                    let raw = try reader.readChunk(chunkIndex)
                    let decodedCount = raw.count / MemoryLayout<Float>.stride
                    var decoded = [Float](repeating: 0, count: decodedCount)
                    raw.withUnsafeBytes { bytes in
                        for idx in 0..<decodedCount {
                            let bits = UInt32(littleEndian: bytes.loadUnaligned(
                                fromByteOffset: idx * MemoryLayout<Float>.stride,
                                as: UInt32.self
                            ))
                            decoded[idx] = Float(bitPattern: bits)
                        }
                    }
                    cachedSamples = decoded
                    cachedChunkIndex = chunkIndex
                }
                let available = cachedSamples.count - chunkOffset
                let take = min(total - written, available)
                guard take > 0 else {
                    throw StoreError.database("Encrypted audio chunk ended before expected samples.")
                }
                cachedSamples.withUnsafeBufferPointer { buffer in
                    destination.advanced(by: written).update(from: buffer.baseAddress!.advanced(by: chunkOffset), count: take)
                }
                written += take
            }
        }
    }
}

/// In-memory sample source for callers like `jot lab` that already decoded samples in RAM.
struct ArrayFloat32Source: AudioSampleSource {
    let samples: [Float]
    var sampleCount: Int { samples.count }

    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        guard count > 0, offset >= 0, offset < samples.count else { return }
        let available = min(samples.count - offset, count)
        samples.withUnsafeBufferPointer { buffer in
            destination.update(from: buffer.baseAddress!.advanced(by: offset), count: available)
        }
    }
}
