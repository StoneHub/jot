import CoreML
import FluidAudio
import Foundation
import JotCore
import os

/// Random-access sample source over a chunk-encrypted Float32 session audio file,
/// caching up to 4 recently decrypted chunks in RAM with bulk `memcpy` decoding.
final class EncryptedFloat32Source: AudioSampleSource, @unchecked Sendable {
    static let maxCachedChunks = 4

    private struct CacheState {
        var entries: [(index: Int, samples: [Float])] = []
        var chunkReadCount = 0
    }

    private let reader: EncryptedAudioReader
    private let lock = OSAllocatedUnfairLock(initialState: CacheState())
    let sampleCount: Int

    init(url: URL, key: AudioEncryptionKey) throws {
        reader = try EncryptedAudioReader(url: url, key: key, expectedEncoding: .float32)
        sampleCount = reader.sampleCount
    }

    internal var chunkReadCount: Int {
        lock.withLock { $0.chunkReadCount }
    }

    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        guard count > 0, offset >= 0, offset < sampleCount else { return }
        let total = min(sampleCount - offset, count)
        try lock.withLockUnchecked { state in
            let samplesPerChunk = reader.chunkPlaintextBytes / MemoryLayout<Float>.stride
            var written = 0
            while written < total {
                let sampleIndex = offset + written
                let chunkIndex = sampleIndex / samplesPerChunk
                let chunkOffset = sampleIndex % samplesPerChunk
                let samples = try cachedSamples(for: chunkIndex, state: &state)
                let available = samples.count - chunkOffset
                let take = min(total - written, available)
                guard take > 0 else {
                    throw StoreError.database("Encrypted audio chunk ended before expected samples.")
                }
                samples.withUnsafeBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return }
                    memcpy(
                        destination.advanced(by: written),
                        base.advanced(by: chunkOffset),
                        take * MemoryLayout<Float>.stride
                    )
                }
                written += take
            }
        }
    }

    private func cachedSamples(for chunkIndex: Int, state: inout CacheState) throws -> [Float] {
        if let hit = state.entries.firstIndex(where: { $0.index == chunkIndex }) {
            if hit != 0 {
                let entry = state.entries.remove(at: hit)
                state.entries.insert(entry, at: 0)
            }
            return state.entries[0].samples
        }
        let raw = try reader.readChunk(chunkIndex)
        state.chunkReadCount += 1
        let decoded = Self.decodeFloat32(raw)
        state.entries.insert((index: chunkIndex, samples: decoded), at: 0)
        if state.entries.count > Self.maxCachedChunks {
            state.entries.removeLast()
        }
        return decoded
    }

    private static func decodeFloat32(_ raw: Data) -> [Float] {
        let decodedCount = raw.count / MemoryLayout<Float>.stride
        guard decodedCount > 0 else { return [] }
        let byteCount = decodedCount * MemoryLayout<Float>.stride
        return [Float](unsafeUninitializedCapacity: decodedCount) { buffer, initializedCount in
            #if _endian(little)
            raw.withUnsafeBytes { bytes in
                if let src = bytes.baseAddress, let dst = buffer.baseAddress {
                    memcpy(dst, src, byteCount)
                }
            }
            #else
            raw.withUnsafeBytes { bytes in
                for idx in 0..<decodedCount {
                    let bits = UInt32(littleEndian: bytes.loadUnaligned(
                        fromByteOffset: idx * MemoryLayout<Float>.stride,
                        as: UInt32.self
                    ))
                    buffer[idx] = Float(bitPattern: bits)
                }
            }
            #endif
            initializedCount = decodedCount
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
