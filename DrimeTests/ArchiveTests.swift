import XCTest
#if canImport(CloudRollCore)
@testable import CloudRollCore
#else
@testable import CloudRoll
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

final class ArchiveTests: XCTestCase, @unchecked Sendable {
    func testVaultRoundTripTamperTruncateAndWrongContext() throws {
        let work = try Staging.directory(in: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("vault.bin")
        let copy = work.appendingPathComponent("copy.bin")
        let key = SymmetricKey(size: .bits256)
        let id = UUID()
        let original = Data(repeating: 0x45, count: VaultCrypto.blockSize) + Data("private location".utf8)
        let writer = try VaultCrypto.Writer(master: key, id: id, domain: .resource, file: file)
        try writer.append(original.prefix(31))
        try writer.append(original.dropFirst(31))
        let digest = try writer.finish()
        let actual = try VaultCrypto.read(file, master: key, id: id, domain: .resource, limit: Int64(original.count))
        XCTAssertEqual(original, actual)
        XCTAssertEqual(digest.sha256, FileDigest.hex(SHA256.hash(data: original)))
        XCTAssertThrowsError(try VaultCrypto.open(file, master: key, id: UUID(), domain: .resource, limit: .max))
        XCTAssertThrowsError(try VaultCrypto.open(file, master: key, id: id, domain: .index, limit: .max))
        XCTAssertThrowsError(try VaultCrypto.open(file, master: key, id: id, domain: .resource, limit: 32))
        let encoded = try Data(contentsOf: file)
        XCTAssertNil(encoded.range(of: Data("private location".utf8)))
        try VaultCrypto.seal(original, master: key, id: id, domain: .resource, to: copy)
        XCTAssertNotEqual(encoded, try Data(contentsOf: copy))
        var tampered = encoded
        tampered[120] ^= 0x55
        let withTrailing = encoded + Data([0x00])
        for broken in [Data(encoded.dropLast()), tampered, withTrailing] {
            try broken.write(to: copy)
            XCTAssertThrowsError(try VaultCrypto.open(copy, master: key, id: id, domain: .resource, limit: .max))
        }
    }

    func testReorderedChunksRejected() throws {
        let work = try Staging.directory(in: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("vault.bin")
        let key = SymmetricKey(size: .bits256)
        let id = UUID()
        let clear = Data(repeating: 1, count: VaultCrypto.blockSize) + Data(repeating: 2, count: VaultCrypto.blockSize)
        try VaultCrypto.seal(clear, master: key, id: id, domain: .resource, to: file)
        let bytes = try Data(contentsOf: file)
        let frame = VaultCrypto.blockSize + 32
        let header = 41
        let swapped = bytes.prefix(header) + bytes[(header + frame)..<(header + 2 * frame)]
            + bytes[header..<(header + frame)] + bytes.suffix(72)
        try swapped.write(to: file)
        XCTAssertThrowsError(try VaultCrypto.open(file, master: key, id: id, domain: .resource, limit: .max))
    }

    func testRecoveryEnvelope() throws {
        let work = try Staging.directory(in: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("key.bin")
        let key = SymmetricKey(size: .bits256)
        let code = VaultCrypto.newRecoveryCode()
        let id = UUID()
        try VaultCrypto.recoveryEnvelope(for: key, code: code, vault: id, to: file)
        XCTAssertEqual(try VaultCrypto.recover(from: file, code: code, vault: id), key)
        XCTAssertThrowsError(try VaultCrypto.recover(from: file, code: VaultCrypto.newRecoveryCode(), vault: id))
        XCTAssertThrowsError(try VaultCrypto.recover(from: file, code: code, vault: UUID()))
    }

    func testVaultCommitAndRecoveryWithCloudTrafficInspection() async throws {
        let work = try Staging.directory(in: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        let provider = MemoryProvider()
        let parent = try await provider.createFolder("Vault", in: nil)
        let vault = try await VaultArchive.load(cloud: provider, parent: parent, create: true)
        let key = SymmetricKey(size: .bits256)
        let code = VaultCrypto.newRecoveryCode()
        try await vault.provision(master: key, code: code, work: work)
        let recovered = try await vault.recover(code: code, work: work)
        XCTAssertEqual(key, recovered)
        let privateBytes = Data("private-media-content".utf8)
        let id = UUID()
        let file = work.appendingPathComponent(id.uuidString)
        let writer = try VaultCrypto.Writer(master: key, id: id, domain: .resource, file: file)
        try writer.append(privateBytes)
        let digest = try writer.finish()
        let resource = try await vault.uploadCiphertext(file, id: id,
            descriptor: .init(filename: "secret-name.heic", uti: "public.heic", type: 1),
            digest: digest, master: key, work: work)
        let item = PrivateItem(schema: 1, id: UUID(), info: nil, resources: [resource], fullSource: true,
                               priorNormalArchive: false, localSource: "secret-local-id", sourceDevice: nil)
        try await vault.commit(item, master: key, work: work)
        let list = try await vault.page(1, master: recovered, work: work)
        XCTAssertEqual(list.items, [item])
        try await vault.verify(item, master: recovered, work: work)
        let restored = try await vault.original(resource, master: recovered, work: work, limit: 100)
        XCTAssertEqual(restored, privateBytes)
        let objects = await provider.objects
        let persisted = await provider.bytes
        for word in ["secret-name.heic", "secret-local-id", "private-media-content", code] {
            XCTAssertFalse(objects.values.contains { $0.name.contains(word) })
            XCTAssertFalse(persisted.values.contains { $0.range(of: Data(word.utf8)) != nil })
        }
        await provider.corrupt(resource.entry)
        do {
            try await vault.verify(item, master: recovered, work: work)
            XCTFail("An index entry alone must not qualify for local removal")
        } catch { XCTAssertEqual(error as? RollError, .integrity) }
    }

    func testOriginalRoundTripAndMismatchBlocksCommitOrRestore() async throws {
        let work = try Staging.directory(in: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        let provider = MemoryProvider()
        let root = try await provider.createFolder("Originals", in: nil)
        let archive = NormalArchive(cloud: provider, root: root)
        let file = work.appendingPathComponent("camera")
        let bytes = Data([1, 2, 3, 4, 5])
        try bytes.write(to: file)
        let digest = try FileDigest.read(file)
        let info = AssetInfo(creation: Date(timeIntervalSinceReferenceDate: 100), modification: nil,
            latitude: 45.1, longitude: 15.15, favorite: true, mediaType: 1, subtypes: 0, duration: 0,
            width: 20, height: 24, albums: [AlbumInfo(id: "Album ID", title: "Test album")])
        let staged = [StagedResource(descriptor: .init(filename: "IMG_0001.HEIC", uti: "public.heic", type: 1),
                                     file: file, digest: digest),
                      StagedResource(descriptor: .init(filename: "IMG_0001.HEIC", uti: "public.heic", type: 4),
                                     file: file, digest: digest)]
        let asset = UUID()
        let revision = UUID()
        let date = Date()
        let record = try await archive.commit(asset: asset, revision: revision, recorded: date, info: info,
                                              staged: staged, work: work)
        let repeated = try await archive.commit(asset: asset, revision: revision, recorded: date, info: info,
                                                staged: staged, work: work)
        XCTAssertEqual(record, repeated)
        let catalog = try await archive.records(work: work)
        XCTAssertEqual(catalog, [record])
        let restored = try await archive.restore(record, to: work)
        XCTAssertEqual(restored.count, 2)
        XCTAssertNotEqual(restored[0].file, restored[1].file)
        XCTAssertEqual(try Data(contentsOf: restored[0].file), bytes)
        await provider.corrupt(record.manifest.resources[0].entry)
        do {
            _ = try await archive.restore(record, to: work)
            XCTFail("Corrupt originals should block restoration and deletion preflight")
        } catch { XCTAssertEqual(error as? RollError, .integrity) }

        let falseDigest = FileDigest(length: digest.length, sha256: String(repeating: "f", count: 64))
        let damaged = StagedResource(descriptor: staged[0].descriptor, file: file, digest: falseDigest)
        do {
            _ = try await archive.commit(asset: UUID(), revision: UUID(), recorded: date,
                                         info: info, staged: [damaged], work: work)
            XCTFail("Verification failure must abort before the manifest commit")
        } catch { XCTAssertEqual(error as? RollError, .integrity) }
        let remaining = try await archive.records(work: work)
        XCTAssertEqual(remaining, [record])
    }
}

private actor MemoryProvider: CloudStorageProvider {
    var objects: [Int64: CloudEntry] = [:]
    var bytes: [Int64: Data] = [:]

    func account() async throws -> CloudAccount { CloudAccount(id: 1, email: "test@invalid") }
    func quota() async throws -> CloudQuota { CloudQuota(used: 0, available: 1000) }
    func entries(in folder: CloudEntry?, page: Int) async throws -> (entries: [CloudEntry], lastPage: Int) {
        (objects.values.filter { $0.parentId == folder?.id }, 1)
    }
    private func make(_ name: String, type: String, in folder: CloudEntry?) -> CloudEntry {
        let id = Int64(objects.count + 1)
        let entry = CloudEntry(id: id, name: name, type: type, hash: "hash-\(id)", parentId: folder?.id)
        objects[id] = entry
        return entry
    }
    func createFolder(_ name: String, in folder: CloudEntry?) async throws -> CloudEntry {
        make(name, type: "folder", in: folder)
    }
    func metadata(_ id: Int64) async throws -> CloudEntry {
        guard let item = objects[id] else { throw RollError.missing }
        return item
    }
    func upload(_ file: URL, name: String, in folder: CloudEntry) async throws -> CloudEntry {
        let data = try Data(contentsOf: file)
        let entry = make(name, type: "file", in: folder)
        bytes[entry.id] = data
        return entry
    }
    func download(_ entry: CloudEntry, to destination: URL) async throws {
        guard let data = bytes[entry.id] else { throw RollError.missing }
        try data.write(to: destination)
    }
    func verify(_ entry: CloudEntry, sha256: String) async throws {
        guard let data = bytes[entry.id], FileDigest.hex(SHA256.hash(data: data)) == sha256 else {
            throw RollError.integrity
        }
    }
    func corrupt(_ entry: CloudEntry) { bytes[entry.id] = Data([42]) }
    func rename(_ entry: CloudEntry, to name: String, ownedBy folder: CloudEntry) async throws { throw RollError.unsupported }
    func move(_ entry: CloudEntry, from folder: CloudEntry, to destination: CloudEntry) async throws { throw RollError.unsupported }
    func trash(_ entry: CloudEntry, ownedBy folder: CloudEntry) async throws { throw RollError.unsupported }
}
