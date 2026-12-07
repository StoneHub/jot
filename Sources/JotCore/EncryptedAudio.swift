import CryptoKit
import Foundation
import Security

/// Key material for chunk-encrypted Jot audio files. Session audio uses a per-file random key kept only in RAM;
/// persistent tuning audio derives a domain-separated key from the user's `StoreKey`.
public struct AudioEncryptionKey: Sendable {
    let symmetricKey: SymmetricKey

    private init(symmetricKey: SymmetricKey) {
        self.symmetricKey = symmetricKey
    }

    public static func random() -> AudioEncryptionKey {
        AudioEncryptionKey(symmetricKey: SymmetricKey(size: .bits256))
    }

    public static func derived(from key: StoreKey, purpose: String) -> AudioEncryptionKey {
        AudioEncryptionKey(symmetricKey: HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: key.bytes),
            salt: Data("space.jot.app.hkdf.v1".utf8),
            info: Data(purpose.utf8),
            outputByteCount: 32
        ))
    }
}

public enum EncryptedAudioEncoding: UInt8, Sendable {
    case float32 = 1
    case int16 = 2

    public var sampleStride: Int {
        switch self {
        case .float32: MemoryLayout<Float>.size
        case .int16: MemoryLayout<Int16>.size
        }
    }
}

/// Chunked AES-GCM format (`JOTA` v1) supporting streaming writes and authenticated O(1) random-access chunk reads.
public enum EncryptedAudio {
    public static let fileExtension = "jotaudio"
    public static let magic = Data([0x4A, 0x4F, 0x54, 0x41]) // "JOTA"
    public static let formatVersion: UInt8 = 1
    public static let headerBytes = 32
    public static let tagBytes = 16
    public static let saltBytes = 16
    public static let defaultChunkPlaintextBytes = 65_536

    public static func hasMagicHeader(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: magic.count)) == magic
    }

    static func fileKey(master: AudioEncryptionKey, salt: Data, info: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: master.symmetricKey,
            salt: salt,
            info: info,
            outputByteCount: 32
        )
    }

    static func nonce(chunkIndex: UInt64) throws -> AES.GCM.Nonce {
        var bytes = Data(capacity: 12)
        withUnsafeBytes(of: UInt32(0).littleEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: chunkIndex.littleEndian) { bytes.append(contentsOf: $0) }
        return try AES.GCM.Nonce(data: bytes)
    }

    static func aad(header: Data, chunkIndex: UInt64, isFinal: Bool) -> Data {
        var data = Data(capacity: headerBytes + 9)
        data.append(header)
        withUnsafeBytes(of: chunkIndex.littleEndian) { data.append(contentsOf: $0) }
        data.append(isFinal ? 1 : 0)
        return data
    }

    static func seal(_ plaintext: Data, fileKey: SymmetricKey, header: Data, chunkIndex: UInt64, isFinal: Bool) throws -> Data {
        let sealed = try AES.GCM.seal(
            plaintext,
            using: fileKey,
            nonce: try nonce(chunkIndex: chunkIndex),
            authenticating: aad(header: header, chunkIndex: chunkIndex, isFinal: isFinal)
        )
        var packet = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        packet.append(sealed.ciphertext)
        packet.append(sealed.tag)
        return packet
    }

    static func open(_ packet: Data, fileKey: SymmetricKey, header: Data, chunkIndex: UInt64, isFinal: Bool) throws -> Data {
        guard packet.count > tagBytes else {
            throw StoreError.database("Encrypted audio chunk is truncated.")
        }
        let split = packet.index(packet.endIndex, offsetBy: -tagBytes)
        let sealed = try AES.GCM.SealedBox(
            nonce: try nonce(chunkIndex: chunkIndex),
            ciphertext: packet[..<split],
            tag: packet[split...]
        )
        return try AES.GCM.open(
            sealed,
            using: fileKey,
            authenticating: aad(header: header, chunkIndex: chunkIndex, isFinal: isFinal)
        )
    }
}

/// Streams sample-aligned audio bytes into fixed-size encrypted AES-GCM chunks, reserving the final chunk so it is
/// always authenticated with the `isFinal` flag on `finish()`.
public final class EncryptedAudioWriter {
    public let encoding: EncryptedAudioEncoding
    public let chunkPlaintextBytes: Int
    private let handle: FileHandle
    private let header: Data
    private let fileKey: SymmetricKey
    private var buffer = Data()
    private var chunkIndex: UInt64 = 0
    private var finished = false

    public init(handle: FileHandle, key: AudioEncryptionKey, encoding: EncryptedAudioEncoding,
                chunkPlaintextBytes: Int = EncryptedAudio.defaultChunkPlaintextBytes) throws {
        guard chunkPlaintextBytes > 0, chunkPlaintextBytes <= Int(UInt32.max),
              chunkPlaintextBytes % encoding.sampleStride == 0 else {
            throw StoreError.invalid("Invalid encrypted audio chunk size.")
        }
        var salt = Data(count: EncryptedAudio.saltBytes)
        let status = salt.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, EncryptedAudio.saltBytes, $0.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw StoreError.database("Could not generate salt for encrypted audio.")
        }
        var header = Data(capacity: EncryptedAudio.headerBytes)
        header.append(EncryptedAudio.magic)
        header.append(EncryptedAudio.formatVersion)
        header.append(encoding.rawValue)
        header.append(contentsOf: [0, 0])
        withUnsafeBytes(of: UInt32(chunkPlaintextBytes).littleEndian) { header.append(contentsOf: $0) }
        let headerInfo = Data(header)
        header.append(salt)
        header.append(contentsOf: [0, 0, 0, 0])
        precondition(header.count == EncryptedAudio.headerBytes)

        self.handle = handle
        self.encoding = encoding
        self.chunkPlaintextBytes = chunkPlaintextBytes
        self.header = header
        self.fileKey = EncryptedAudio.fileKey(master: key, salt: salt, info: headerInfo)
        try handle.write(contentsOf: header)
    }

    public func append(_ data: Data) throws {
        guard !finished else {
            throw StoreError.invalid("Cannot append after finishing encrypted audio.")
        }
        guard data.count % encoding.sampleStride == 0 else {
            throw StoreError.invalid("Encrypted audio write is not aligned to sample size.")
        }
        guard !data.isEmpty else { return }
        buffer.append(data)
        // Hold at least one byte back until finish() so the final chunk always seals with isFinal = true.
        while buffer.count > chunkPlaintextBytes {
            let chunk = Data(buffer.prefix(chunkPlaintextBytes))
            buffer.removeFirst(chunkPlaintextBytes)
            let packet = try EncryptedAudio.seal(chunk, fileKey: fileKey, header: header, chunkIndex: chunkIndex, isFinal: false)
            try handle.write(contentsOf: packet)
            chunkIndex += 1
        }
    }

    public func finish() throws {
        guard !finished else { return }
        finished = true
        guard !buffer.isEmpty else { return }
        let packet = try EncryptedAudio.seal(buffer, fileKey: fileKey, header: header, chunkIndex: chunkIndex, isFinal: true)
        buffer.removeAll(keepingCapacity: false)
        try handle.write(contentsOf: packet)
        chunkIndex += 1
    }
}

/// Validates a `JOTA` v1 encrypted audio file on open and decrypts individual chunks on demand.
public final class EncryptedAudioReader {
    public let encoding: EncryptedAudioEncoding
    public let chunkPlaintextBytes: Int
    public let chunkCount: Int
    public let sampleCount: Int
    private let header: Data
    private let fileKey: SymmetricKey
    private let lastChunkPlaintextBytes: Int
    private var handle: FileHandle?

    public init(url: URL, key: AudioEncryptionKey, expectedEncoding: EncryptedAudioEncoding? = nil) throws {
        let opened = try FileHandle(forReadingFrom: url)
        let parsed: (
            encoding: EncryptedAudioEncoding,
            chunkPlaintextBytes: Int,
            chunkCount: Int,
            sampleCount: Int,
            lastChunkPlaintextBytes: Int,
            header: Data,
            fileKey: SymmetricKey
        )
        do {
            let fileSize64 = try opened.seekToEnd()
            guard fileSize64 >= UInt64(EncryptedAudio.headerBytes) else {
                throw StoreError.database("Encrypted audio file is too short.")
            }
            try opened.seek(toOffset: 0)
            guard let header = try opened.read(upToCount: EncryptedAudio.headerBytes),
                  header.count == EncryptedAudio.headerBytes else {
                throw StoreError.database("Could not read encrypted audio header.")
            }
            let bytes = [UInt8](header)
            guard Data(bytes[0..<4]) == EncryptedAudio.magic else {
                throw StoreError.database("Not an encrypted Jot audio file.")
            }
            guard bytes[4] == EncryptedAudio.formatVersion else {
                throw StoreError.invalid("Unsupported encrypted audio format version \(bytes[4]).")
            }
            guard let encoding = EncryptedAudioEncoding(rawValue: bytes[5]) else {
                throw StoreError.database("Unknown encrypted audio sample encoding.")
            }
            if let expectedEncoding, encoding != expectedEncoding {
                throw StoreError.invalid("Unexpected encrypted audio sample encoding.")
            }
            guard bytes[6] == 0, bytes[7] == 0, bytes[28..<32].allSatisfy({ $0 == 0 }) else {
                throw StoreError.database("Invalid encrypted audio header padding.")
            }
            let rawChunkBytes = header.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            }
            let chunkPlaintextBytes = Int(rawChunkBytes)
            guard chunkPlaintextBytes > 0, chunkPlaintextBytes % encoding.sampleStride == 0 else {
                throw StoreError.database("Invalid encrypted audio chunk size.")
            }
            guard fileSize64 <= UInt64(Int.max) else {
                throw StoreError.invalid("Encrypted audio file exceeds supported size.")
            }
            let bodyBytes = Int(fileSize64) - EncryptedAudio.headerBytes
            let fullChunkCipherBytes = chunkPlaintextBytes + EncryptedAudio.tagBytes
            let chunkCount: Int
            let lastChunkPlaintextBytes: Int
            let sampleCount: Int
            if bodyBytes == 0 {
                chunkCount = 0
                lastChunkPlaintextBytes = 0
                sampleCount = 0
            } else {
                let quotient = bodyBytes / fullChunkCipherBytes
                let remainder = bodyBytes % fullChunkCipherBytes
                if remainder == 0 {
                    chunkCount = quotient
                    lastChunkPlaintextBytes = chunkPlaintextBytes
                    sampleCount = (quotient * chunkPlaintextBytes) / encoding.sampleStride
                } else {
                    guard remainder > EncryptedAudio.tagBytes else {
                        throw StoreError.database("Encrypted audio body size does not match complete chunks.")
                    }
                    let lastPlain = remainder - EncryptedAudio.tagBytes
                    guard lastPlain % encoding.sampleStride == 0 else {
                        throw StoreError.database("Encrypted audio body size does not match complete chunks.")
                    }
                    chunkCount = quotient + 1
                    lastChunkPlaintextBytes = lastPlain
                    sampleCount = (quotient * chunkPlaintextBytes + lastPlain) / encoding.sampleStride
                }
            }
            let fileKey = EncryptedAudio.fileKey(
                master: key,
                salt: Data(bytes[12..<28]),
                info: Data(bytes[0..<12])
            )
            parsed = (encoding, chunkPlaintextBytes, chunkCount, sampleCount, lastChunkPlaintextBytes, header, fileKey)
        } catch {
            try? opened.close()
            throw error
        }

        self.encoding = parsed.encoding
        self.chunkPlaintextBytes = parsed.chunkPlaintextBytes
        self.chunkCount = parsed.chunkCount
        self.sampleCount = parsed.sampleCount
        self.lastChunkPlaintextBytes = parsed.lastChunkPlaintextBytes
        self.header = parsed.header
        self.fileKey = parsed.fileKey
        self.handle = opened

        // Authenticate the final chunk at open so a wrong key, truncated body, or unfinished write fails immediately.
        if chunkCount > 0 {
            do {
                _ = try readChunk(chunkCount - 1)
            } catch {
                close()
                throw error
            }
        }
    }

    deinit { close() }

    public func close() {
        try? handle?.close()
        handle = nil
    }

    public func readChunk(_ index: Int) throws -> Data {
        guard let handle else { throw StoreError.invalid("Encrypted audio reader is closed.") }
        guard index >= 0, index < chunkCount else {
            throw StoreError.invalid("Encrypted audio chunk index out of range.")
        }
        let isFinal = index == chunkCount - 1
        let plainBytes = isFinal ? lastChunkPlaintextBytes : chunkPlaintextBytes
        let cipherBytes = plainBytes + EncryptedAudio.tagBytes
        let offset = UInt64(EncryptedAudio.headerBytes) + UInt64(index) * UInt64(chunkPlaintextBytes + EncryptedAudio.tagBytes)
        try handle.seek(toOffset: offset)
        guard let packet = try handle.read(upToCount: cipherBytes), packet.count == cipherBytes else {
            throw StoreError.database("Encrypted audio chunk could not be read.")
        }
        return try EncryptedAudio.open(
            packet,
            fileKey: fileKey,
            header: header,
            chunkIndex: UInt64(index),
            isFinal: isFinal
        )
    }
}
