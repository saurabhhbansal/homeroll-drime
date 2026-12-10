import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct VaultResource: Codable, Equatable, Sendable {
    let id: UUID
    let descriptor: MediaResource
    let digest: FileDigest
    let entry: CloudEntry
}

struct PrivateItem: Codable, Equatable, Identifiable, Sendable {
    let schema: Int
    let id: UUID
    let info: AssetInfo?
    let resources: [VaultResource]
    let fullSource: Bool
    let priorNormalArchive: Bool
    let localSource: String?
    let sourceDevice: String?
}

struct VaultArchive: Sendable {
    let cloud: any CloudStorageProvider
    let folder: CloudEntry
    let objects: CloudEntry
    let index: CloudEntry
    let recovery: CloudEntry
    let id: UUID
    private static let envelopeName = "key-v1.bin"
    static let mediaLimit: Int64 = 16 * 1024 * 1024 * 1024

    static func load(cloud: any CloudStorageProvider, parent: CloudEntry, create: Bool) async throws -> Self {
        let candidates = try await cloud.children(of: parent).filter {
            $0.type == "folder" && UUID(uuidString: $0.name) != nil
        }
        let folder: CloudEntry
        if candidates.isEmpty, create {
            folder = try await cloud.createFolder(UUID().uuidString, in: parent)
        } else {
            guard candidates.count <= 1 else { throw RollError.conflict }
            guard let existing = candidates.first else { throw RollError.missing }
            folder = existing
        }
        guard let id = UUID(uuidString: folder.name) else { throw RollError.integrity }
        let children = try await cloud.children(of: folder)
        func subfolder(_ name: String) async throws -> CloudEntry {
            let matches = children.filter { $0.name == name }
            if matches.isEmpty, create { return try await cloud.createFolder(name, in: folder) }
            guard matches.count == 1, let match = matches.first, match.type == "folder" else {
                throw RollError.conflict
            }
            return match
        }
        let objects = try await subfolder("objects")
        let index = try await subfolder("index")
        let recovery = try await subfolder("recovery")
        return Self(cloud: cloud, folder: folder, objects: objects, index: index, recovery: recovery, id: id)
    }

    func provision(master: SymmetricKey, code: String, work: URL) async throws {
        guard try await cloud.children(of: recovery).isEmpty else { throw RollError.conflict }
        let file = work.appendingPathComponent(UUID().uuidString)
        try VaultCrypto.recoveryEnvelope(for: master, code: code, vault: id, to: file)
        let entry = try await cloud.upload(file, name: Self.envelopeName, in: recovery)
        try await cloud.verify(entry, sha256: FileDigest.read(file).sha256)
        let restored = try await recover(code: code, work: work)
        guard restored == master else { throw RollError.integrity }
    }

    func recoveryDigest(work: URL) async throws -> FileDigest {
        let candidates = try await cloud.children(of: recovery).filter { $0.name == Self.envelopeName }
        guard candidates.count == 1, let entry = candidates.first else { throw RollError.missing }
        let file = try await download(entry, work: work)
        defer { try? FileManager.default.removeItem(at: file) }
        return try FileDigest.read(file)
    }

    func recover(code: String, work: URL) async throws -> SymmetricKey {
        let candidates = try await cloud.children(of: recovery).filter { $0.name == Self.envelopeName }
        guard candidates.count == 1, let entry = candidates.first else { throw RollError.missing }
        let file = try await download(entry, work: work)
        defer { try? FileManager.default.removeItem(at: file) }
        return try VaultCrypto.recover(from: file, code: code, vault: id)
    }

    func uploadCiphertext(_ file: URL, id: UUID, descriptor: MediaResource,
                          digest: FileDigest, master: SymmetricKey, work: URL) async throws -> VaultResource {
        let ciphertext = try FileDigest.read(file)
        guard digest.length <= Self.mediaLimit else { throw RollError.sizeLimit }
        let entry = try await cloud.upload(file, name: id.uuidString + ".bin", in: objects)
        let received = try await download(entry, work: work)
        defer { try? FileManager.default.removeItem(at: received) }
        guard try FileDigest.read(received) == ciphertext,
              try VaultCrypto.open(received, master: master, id: id, domain: .resource,
                                   limit: digest.length) == digest else { throw RollError.integrity }
        return VaultResource(id: id, descriptor: descriptor, digest: digest, entry: entry)
    }

    func commit(_ item: PrivateItem, master: SymmetricKey, work: URL) async throws {
        guard !(try await cloud.children(of: recovery)).filter({ $0.name == Self.envelopeName }).isEmpty,
              !item.resources.isEmpty else { throw RollError.integrity }
        let file = work.appendingPathComponent(UUID().uuidString)
        try VaultCrypto.seal(JSONEncoder().encode(item), master: master, id: item.id, domain: .index, to: file)
        let entry = try await cloud.upload(file, name: item.id.uuidString + ".bin", in: index)
        let restored = try await readItem(entry, master: master, work: work)
        guard restored == item else { throw RollError.integrity }
    }

    func page(_ page: Int, master: SymmetricKey, work: URL) async throws -> (items: [PrivateItem], more: Bool) {
        let result = try await cloud.entries(in: index, page: page)
        var items: [PrivateItem] = []
        for entry in result.entries where entry.parentId == index.id && entry.type != "folder" {
            try Task.checkCancellation()
            items.append(try await readItem(entry, master: master, work: work))
        }
        return (items, page < result.lastPage)
    }

    private func readItem(_ entry: CloudEntry, master: SymmetricKey, work: URL) async throws -> PrivateItem {
        guard entry.parentId == index.id, entry.name.hasSuffix(".bin"),
              let id = UUID(uuidString: String(entry.name.dropLast(4))) else { throw RollError.integrity }
        let file = try await download(entry, work: work)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = try VaultCrypto.read(file, master: master, id: id, domain: .index, limit: 2_000_000)
        let item = try JSONDecoder().decode(PrivateItem.self, from: data)
        guard item.schema == 1, item.id == id, !item.resources.isEmpty,
              item.resources.allSatisfy({ $0.entry.parentId == objects.id &&
                  $0.entry.name == $0.id.uuidString + ".bin" && $0.digest.length >= 0 }) else {
            throw RollError.integrity
        }
        return item
    }

    func verify(_ item: PrivateItem, master: SymmetricKey, work: URL) async throws {
        let entries = try await cloud.children(of: index).filter { $0.name == item.id.uuidString + ".bin" }
        guard entries.count == 1, let entry = entries.first,
              try await readItem(entry, master: master, work: work) == item else { throw RollError.integrity }
        for resource in item.resources {
            try await readOriginal(resource, master: master, work: work) { _ in }
        }
    }

    func original(_ resource: VaultResource, master: SymmetricKey, work: URL, limit: Int64) async throws -> Data {
        guard resource.digest.length <= limit else { throw RollError.sizeLimit }
        var data = Data()
        try await readOriginal(resource, master: master, work: work) { data += $0 }
        return data
    }

    func readOriginal(_ resource: VaultResource, master: SymmetricKey, work: URL,
                      consume: (Data) throws -> Void) async throws {
        guard resource.entry.parentId == objects.id, resource.digest.length <= Self.mediaLimit else {
            throw RollError.integrity
        }
        let file = try await download(resource.entry, work: work)
        defer { try? FileManager.default.removeItem(at: file) }
        let digest = try VaultCrypto.open(file, master: master, id: resource.id, domain: .resource,
                                          limit: resource.digest.length, consume: consume)
        guard digest == resource.digest else { throw RollError.integrity }
    }

    private func download(_ entry: CloudEntry, work: URL) async throws -> URL {
        let file = work.appendingPathComponent(UUID().uuidString)
        try await cloud.download(entry, to: file)
        return file
    }
}
