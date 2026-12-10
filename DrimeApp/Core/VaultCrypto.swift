import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Version 1. A sequence of length-prefixed AES-GCM records, ending in an authenticated footer.
enum VaultCrypto {
    static let blockSize = 1024 * 1024
    private static let magic = Data("CRV1".utf8)

    enum Domain: UInt8 {
        case resource = 1, index = 2, recovery = 3
    }

    static func newRecoveryCode() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    }

    private static func recoveryKey(_ code: String) throws -> SymmetricKey {
        guard let bytes = Data(base64Encoded: code.trimmingCharacters(in: .whitespacesAndNewlines)),
              bytes.count == 32 else { throw RollError.integrity }
        return SymmetricKey(data: bytes)
    }

    static func recoveryEnvelope(for master: SymmetricKey, code: String, vault: UUID, to file: URL) throws {
        try seal(master.withUnsafeBytes { Data($0) }, master: recoveryKey(code), id: vault, domain: .recovery, to: file)
    }

    static func recover(from file: URL, code: String, vault: UUID) throws -> SymmetricKey {
        let bytes = try read(file, master: recoveryKey(code), id: vault, domain: .recovery, limit: 32)
        guard bytes.count == 32 else { throw RollError.integrity }
        return SymmetricKey(data: bytes)
    }

    static func seal(_ data: Data, master: SymmetricKey, id: UUID, domain: Domain, to file: URL) throws {
        let writer = try Writer(master: master, id: id, domain: domain, file: file)
        try writer.append(data)
        _ = try writer.finish()
    }

    static func read(_ file: URL, master: SymmetricKey, id: UUID, domain: Domain,
                     limit: Int64) throws -> Data {
        var bytes = Data()
        _ = try open(file, master: master, id: id, domain: domain, limit: limit) { bytes += $0 }
        return bytes
    }

    static func open(_ file: URL, master: SymmetricKey, id: UUID, domain: Domain, limit: Int64,
                     consume: (Data) throws -> Void = { _ in }) throws -> FileDigest {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let context = context(id, domain)
        guard try exact(input, count: context.count) == context else { throw RollError.integrity }
        let key = key(master, context)
        var hash = SHA256()
        var index: UInt64 = 0
        var length: Int64 = 0
        var shortBlockSeen = false
        while true {
            try Task.checkCancellation()
            let lengthBytes = try exact(input, count: 4)
            let count = lengthBytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            if count == 0 {
                let footer = try decrypt(exact(input, count: 68), key, aad(context, index, count))
                let digest = Data(hash.finalize())
                guard footer == bytes(length) + digest, (try input.read(upToCount: 1) ?? Data()).isEmpty else {
                    throw RollError.integrity
                }
                return FileDigest(length: length, sha256: FileDigest.hex(digest))
            }
            guard count <= blockSize, !shortBlockSeen else { throw RollError.integrity }
            length += Int64(count)
            guard length <= limit else { throw RollError.sizeLimit }
            let clear = try decrypt(exact(input, count: Int(count) + 28), key, aad(context, index, count))
            hash.update(data: clear)
            try consume(clear)
            shortBlockSeen = count < blockSize
            index += 1
        }
    }

    private static func exact(_ handle: FileHandle, count: Int) throws -> Data {
        guard let bytes = try handle.read(upToCount: count), bytes.count == count else {
            throw RollError.integrity
        }
        return bytes
    }

    private static func decrypt(_ frame: Data, _ key: SymmetricKey, _ aad: Data) throws -> Data {
        guard let clear = try? AES.GCM.open(AES.GCM.SealedBox(combined: frame), using: key, authenticating: aad) else {
            throw RollError.integrity
        }
        return clear
    }

    private static func context(_ id: UUID, _ domain: Domain) -> Data {
        magic + Data([domain.rawValue]) + Data(id.uuidString.utf8)
    }

    private static func key(_ master: SymmetricKey, _ context: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: magic, info: context, outputByteCount: 32)
    }

    private static func bytes(_ value: some FixedWidthInteger) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func aad(_ context: Data, _ index: UInt64, _ count: UInt32) -> Data {
        context + bytes(index) + bytes(count)
    }

    /// PhotoKit delivers ordered callbacks. The caller serializes access and cancels the request on error.
    final class Writer {
        private let output: FileHandle
        private let context: Data
        private let key: SymmetricKey
        private var buffer = Data()
        private var hash = SHA256()
        private var length: Int64 = 0
        private var index: UInt64 = 0
        private var finished = false

        init(master: SymmetricKey, id: UUID, domain: Domain, file: URL) throws {
            context = VaultCrypto.context(id, domain)
            key = VaultCrypto.key(master, context)
            try Staging.write(context, to: file)
            output = try FileHandle(forWritingTo: file)
            try output.seekToEnd()
        }

        deinit { try? output.close() }

        func append(_ data: Data) throws {
            guard !finished else { throw RollError.integrity }
            var offset = data.startIndex
            while offset < data.endIndex {
                let end = min(data.endIndex, offset + VaultCrypto.blockSize - buffer.count)
                buffer.append(contentsOf: data[offset..<end])
                offset = end
                if buffer.count == VaultCrypto.blockSize { try flush() }
            }
        }

        func finish() throws -> FileDigest {
            guard !finished else { throw RollError.integrity }
            finished = true
            if !buffer.isEmpty { try flush() }
            let digest = Data(hash.finalize())
            try frame(VaultCrypto.bytes(length) + digest, count: 0)
            try output.close()
            return FileDigest(length: length, sha256: FileDigest.hex(digest))
        }

        private func flush() throws {
            hash.update(data: buffer)
            length += Int64(buffer.count)
            try frame(buffer, count: UInt32(buffer.count))
            buffer.removeAll(keepingCapacity: true)
            index += 1
        }

        private func frame(_ clear: Data, count: UInt32) throws {
            let box = try AES.GCM.seal(clear, using: key, authenticating: VaultCrypto.aad(context, index, count))
            guard let combined = box.combined else { throw RollError.integrity }
            try output.write(contentsOf: VaultCrypto.bytes(count) + combined)
        }
    }
}
