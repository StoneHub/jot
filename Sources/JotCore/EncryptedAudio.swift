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

    static func writeUInt64LittleEndian(_ value: UInt64, into buffer: inout [UInt8], at offset: Int) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { bytes in
            buffer.withUnsafeMutableBytes { dst in
                guard let srcBase = bytes.baseAddress, let dstBase = dst.baseAddress else { return }
                memcpy(dstBase.advanced(by: offset), srcBase, MemoryLayout<UInt64>.size)
            }
        }
    }

    static func makeNonceBuffer() -> [UInt8] {
        [UInt8](repeating: 0, count: 12)
    }

    static func makeAADBuffer(header: Data) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: headerBytes + 9)
        header.withUnsafeBytes { src in
            buffer.withUnsafeMutableBytes { dst in
                guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                memcpy(dstBase, srcBase, min(header.count, headerBytes))
            }
        }
        return buffer
    }

    static func nonce(chunkIndex: UInt64, buffer: inout [UInt8]) throws -> AES.GCM.Nonce {
        writeUInt64LittleEndian(chunkIndex, into: &buffer, at: 4)
        return try AES.GCM.Nonce(data: buffer)
    }

    static func updateAAD(_ buffer: inout [UInt8], chunkIndex: UInt64, isFinal: Bool) {
        writeUInt64LittleEndian(chunkIndex, into: &buffer, at: headerBytes)
        buffer[headerBytes + 8] = isFinal ? 1 : 0
    }

    static func nonce(chunkIndex: UInt64) throws -> AES.GCM.Nonce {
        var buffer = makeNonceBuffer()
        return try nonce(chunkIndex: chunkIndex, buffer: &buffer)
    }

    static func aad(header: Data, chunkIndex: UInt64, isFinal: Bool) -> Data {
        var buffer = makeAADBuffer(header: header)
        updateAAD(&buffer, chunkIndex: chunkIndex, isFinal: isFinal)
        return Data(buffer)
    }

    static func seal<Plaintext: DataProtocol>(
        _ plaintext: Plaintext,
        fileKey: SymmetricKey,
        nonceBuffer: inout [UInt8],
        aadBuffer: inout [UInt8],
        packetBuffer: inout [UInt8],
        chunkIndex: UInt64,
        isFinal: Bool
    ) throws {
        updateAAD(&aadBuffer, chunkIndex: chunkIndex, isFinal: isFinal)
        let sealed = try AES.GCM.seal(
            plaintext,
            using: fileKey,
            nonce: try nonce(chunkIndex: chunkIndex, buffer: &nonceBuffer),
            authenticating: aadBuffer
        )
        packetBuffer.removeAll(keepingCapacity: true)
        packetBuffer.append(contentsOf: sealed.ciphertext)
        packetBuffer.append(contentsOf: sealed.tag)
    }

    static func open<Ciphertext: DataProtocol, Tag: DataProtocol>(
        ciphertext: Ciphertext,
        tag: Tag,
        fileKey: SymmetricKey,
        nonceBuffer: inout [UInt8],
        aadBuffer: inout [UInt8],
        chunkIndex: UInt64,
        isFinal: Bool
    ) throws -> Data {
        updateAAD(&aadBuffer, chunkIndex: chunkIndex, isFinal: isFinal)
        let sealed = try AES.GCM.SealedBox(
            nonce: try nonce(chunkIndex: chunkIndex, buffer: &nonceBuffer),
            ciphertext: ciphertext,
            tag: tag
        )
        return try AES.GCM.open(
            sealed,
            using: fileKey,
            authenticating: aadBuffer
        )
    }
}

/// Streams sample-aligned audio bytes into fixed-size encrypted AES-GCM chunks, reserving the final chunk so it is
/// always authenticated with the `isFinal` flag on `finish()`.
public final class EncryptedAudioWriter {
    public let encoding: EncryptedAudioEncoding
    public let chunkPlaintextBytes: Int
    private let handle: FileHandle
    private let fileKey: SymmetricKey
    private var buffer: [UInt8] = []
    private var bufferStart = 0
    private var aadBuffer: [UInt8]
    private var nonceBuffer: [UInt8]
    private var packetBuffer: [UInt8] = []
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
        self.fileKey = EncryptedAudio.fileKey(master: key, salt: salt, info: headerInfo)
        self.aadBuffer = EncryptedAudio.makeAADBuffer(header: header)
        self.nonceBuffer = EncryptedAudio.makeNonceBuffer()
        let reservePlain = min(chunkPlaintextBytes, 262_144)
        self.buffer.reserveCapacity(min(reservePlain * 2, 262_144))
        self.packetBuffer.reserveCapacity(reservePlain + EncryptedAudio.tagBytes)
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

        // Fast path: when no tail bytes are waiting, seal full chunks directly from slices of `data`
        // and copy only the final <= chunkPlaintextBytes tail into the cursor buffer.
        if bufferStart == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            bufferStart = 0
            var cursor = data.startIndex
            while data.endIndex - cursor > chunkPlaintextBytes {
                let next = cursor + chunkPlaintextBytes
                try sealAndWrite(data[cursor..<next], isFinal: false)
                cursor = next
            }
            if cursor < data.endIndex {
                buffer.append(contentsOf: data[cursor..<data.endIndex])
            }
            return
        }

        buffer.append(contentsOf: data)
        // Hold at least one byte back until finish() so the final chunk always seals with isFinal = true.
        while buffer.count - bufferStart > chunkPlaintextBytes {
            let next = bufferStart + chunkPlaintextBytes
            try sealAndWrite(buffer[bufferStart..<next], isFinal: false)
            bufferStart = next
        }
        // Compact the remaining tail (<= chunkPlaintextBytes) back to index 0 while retaining capacity.
        if bufferStart > 0 {
            let remaining = buffer.count - bufferStart
            if remaining == 0 {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    memmove(base, base.advanced(by: bufferStart), remaining)
                }
                buffer.removeLast(bufferStart)
            }
            bufferStart = 0
        }
    }

    public func finish() throws {
        guard !finished else { return }
        finished = true
        let remaining = buffer.count - bufferStart
        guard remaining > 0 else {
            buffer.removeAll(keepingCapacity: false)
            bufferStart = 0
            return
        }
        try sealAndWrite(buffer[bufferStart..<buffer.count], isFinal: true)
        buffer.removeAll(keepingCapacity: false)
        bufferStart = 0
    }

    private func sealAndWrite<Plaintext: DataProtocol>(_ plaintext: Plaintext, isFinal: Bool) throws {
        try EncryptedAudio.seal(
            plaintext,
            fileKey: fileKey,
            nonceBuffer: &nonceBuffer,
            aadBuffer: &aadBuffer,
            packetBuffer: &packetBuffer,
            chunkIndex: chunkIndex,
            isFinal: isFinal
        )
        try handle.write(contentsOf: packetBuffer)
        chunkIndex += 1
    }
}

/// Validates a `JOTA` v1 encrypted audio file on open and decrypts individual chunks on demand.
public final class EncryptedAudioReader {
    public let encoding: EncryptedAudioEncoding
    public let chunkPlaintextBytes: Int
    public let chunkCount: Int
    public let sampleCount: Int
    private let fileKey: SymmetricKey
    private let lastChunkPlaintextBytes: Int
    private var handle: FileHandle?
    private var packetBuffer: [UInt8]
    private var aadBuffer: [UInt8]
    private var nonceBuffer: [UInt8]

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
        self.fileKey = parsed.fileKey
        self.handle = opened
        let maxPacketBytes: Int
        if parsed.chunkCount == 0 {
            maxPacketBytes = 0
        } else if parsed.chunkCount == 1 {
            maxPacketBytes = parsed.lastChunkPlaintextBytes + EncryptedAudio.tagBytes
        } else {
            maxPacketBytes = parsed.chunkPlaintextBytes + EncryptedAudio.tagBytes
        }
        self.packetBuffer = [UInt8](repeating: 0, count: maxPacketBytes)
        self.aadBuffer = EncryptedAudio.makeAADBuffer(header: parsed.header)
        self.nonceBuffer = EncryptedAudio.makeNonceBuffer()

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
        try readExact(from: handle.fileDescriptor, count: cipherBytes, at: off_t(offset))
        return try EncryptedAudio.open(
            ciphertext: packetBuffer[0..<plainBytes],
            tag: packetBuffer[plainBytes..<cipherBytes],
            fileKey: fileKey,
            nonceBuffer: &nonceBuffer,
            aadBuffer: &aadBuffer,
            chunkIndex: UInt64(index),
            isFinal: isFinal
        )
    }

    private func readExact(from fd: Int32, count: Int, at offset: off_t) throws {
        var totalRead = 0
        try packetBuffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else {
                throw StoreError.database("Encrypted audio chunk could not be read.")
            }
            while totalRead < count {
                let n = pread(fd, base.advanced(by: totalRead), count - totalRead, offset + off_t(totalRead))
                if n > 0 {
                    totalRead += n
                } else if n == 0 {
                    throw StoreError.database("Encrypted audio chunk could not be read.")
                } else if errno == EINTR {
                    continue
                } else {
                    throw StoreError.database("Encrypted audio chunk could not be read.")
                }
            }
        }
    }
}
