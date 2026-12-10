import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct FileDigest: Codable, Equatable, Sendable {
    let length: Int64
    let sha256: String

    static func read(_ url: URL) throws -> Self {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var length: Int64 = 0
        var hash = SHA256()
        while let bytes = try input.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            length += Int64(bytes.count)
            hash.update(data: bytes)
        }
        return Self(length: length, sha256: hex(hash.finalize()))
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

struct MediaResource: Codable, Equatable, Sendable {
    let filename: String
    let uti: String
    let type: Int
}

struct AlbumInfo: Codable, Equatable, Sendable {
    let id: String
    let title: String
}

struct AssetInfo: Codable, Equatable, Sendable {
    let creation: Date?
    let modification: Date?
    let latitude: Double?
    let longitude: Double?
    let favorite: Bool
    let mediaType: Int
    let subtypes: UInt
    let duration: Double
    let width: Int
    let height: Int
    let albums: [AlbumInfo]
}

struct NormalResource: Codable, Equatable, Sendable {
    let descriptor: MediaResource
    let digest: FileDigest
    let entry: CloudEntry
}

struct NormalManifest: Codable, Equatable, Sendable {
    let schema: Int
    let asset: UUID
    let revision: UUID
    let recorded: Date
    let info: AssetInfo
    let resources: [NormalResource]
}

struct NormalRecord: Equatable, Sendable {
    let manifest: NormalManifest
    let folder: CloudEntry
    let commit: CloudEntry
    let digest: FileDigest
}

struct StagedResource: Sendable {
    let descriptor: MediaResource
    let file: URL
    let digest: FileDigest
}

enum Staging {
    static func directory(in base: URL) throws -> URL {
        let url = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        #if os(iOS)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete])
        var excluded = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        #endif
        return url
    }

    static func write(_ data: Data, to file: URL) throws {
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }
}

struct NormalArchive: Sendable {
    let cloud: any CloudStorageProvider
    let root: CloudEntry
    private let commitName = "manifest-v1.json"

    func commit(asset: UUID, revision: UUID, recorded: Date, info: AssetInfo,
                staged: [StagedResource], work: URL) async throws -> NormalRecord {
        guard !staged.isEmpty else { throw RollError.missing }
        let logical = try await cloud.folder(named: asset.uuidString, in: root)
        let folder = try await cloud.folder(named: revision.uuidString, in: logical)
        var resources: [NormalResource] = []
        for (index, resource) in staged.enumerated() {
            let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789")
            let ext = URL(fileURLWithPath: resource.descriptor.filename).pathExtension.lowercased()
            let suffix = !ext.isEmpty && ext.count <= 10 && ext.allSatisfy(allowed.contains) ? ext : "bin"
            let entry = try await put(resource.file, name: "resource-\(index).\(suffix)",
                                      digest: resource.digest, folder: folder)
            resources.append(NormalResource(descriptor: resource.descriptor, digest: resource.digest, entry: entry))
        }
        let manifest = NormalManifest(schema: 1, asset: asset, revision: revision,
                                      recorded: recorded, info: info, resources: resources)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let file = work.appendingPathComponent(UUID().uuidString)
        try Staging.write(encoder.encode(manifest), to: file)
        let digest = try FileDigest.read(file)
        let commit = try await put(file, name: commitName, digest: digest, folder: folder)
        return NormalRecord(manifest: manifest, folder: folder, commit: commit, digest: digest)
    }

    func put(_ file: URL, name: String, digest: FileDigest, folder: CloudEntry) async throws -> CloudEntry {
        let matches = try await cloud.children(of: folder).filter { $0.name == name }
        let entry: CloudEntry
        if matches.isEmpty {
            entry = try await cloud.upload(file, name: name, in: folder)
        } else {
            guard matches.count == 1, let existing = matches.first, existing.type != "folder" else {
                throw RollError.conflict
            }
            entry = existing
        }
        try await cloud.verify(entry, sha256: digest.sha256)
        return entry
    }

    // An absent manifest is an interrupted transaction. It is never returned as a backup.
    func records(work: URL, excluding withheld: Set<UUID> = []) async throws -> [NormalRecord] {
        var result: [NormalRecord] = []
        for logical in try await cloud.children(of: root) where logical.type == "folder" {
            guard let asset = UUID(uuidString: logical.name), !withheld.contains(asset) else { continue }
            var versions: [NormalRecord] = []
            for folder in try await cloud.children(of: logical) where folder.type == "folder" {
                guard let revision = UUID(uuidString: folder.name) else { continue }
                let children = try await cloud.children(of: folder)
                let commits = children.filter { $0.name == commitName }
                if commits.isEmpty { continue }
                guard commits.count == 1, let commit = commits.first, commit.type != "folder" else {
                    throw RollError.conflict
                }
                let file = work.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: file) }
                try await cloud.download(commit, to: file)
                let digest = try FileDigest.read(file)
                guard digest.length <= 2_000_000 else { throw RollError.sizeLimit }
                let manifest = try JSONDecoder().decode(NormalManifest.self, from: Data(contentsOf: file))
                let entries = Set(children.map(\.id))
                guard manifest.schema == 1, manifest.asset == asset, manifest.revision == revision,
                      !manifest.resources.isEmpty, manifest.resources.allSatisfy({
                          $0.entry.parentId == folder.id && $0.entry.id != commit.id && entries.contains($0.entry.id)
                      }) else { throw RollError.integrity }
                versions.append(NormalRecord(manifest: manifest, folder: folder, commit: commit, digest: digest))
            }
            if let last = versions.max(by: {
                ($0.manifest.recorded, $0.manifest.revision.uuidString) <
                    ($1.manifest.recorded, $1.manifest.revision.uuidString)
            }) { result.append(last) }
        }
        return result
    }

    func verify(_ record: NormalRecord) async throws {
        guard try await cloud.metadata(record.commit.id) == record.commit else { throw RollError.integrity }
        try await cloud.verify(record.commit, sha256: record.digest.sha256)
        for resource in record.manifest.resources {
            guard resource.entry.parentId == record.folder.id,
                  try await cloud.metadata(resource.entry.id) == resource.entry else { throw RollError.integrity }
            try await cloud.verify(resource.entry, sha256: resource.digest.sha256)
        }
    }

    func restore(_ record: NormalRecord, to directory: URL) async throws -> [StagedResource] {
        try await verify(record)
        return try await downloadResources(record, to: directory)
    }

    func downloadResources(_ record: NormalRecord, to directory: URL) async throws -> [StagedResource] {
        var files: [StagedResource] = []
        for resource in record.manifest.resources {
            let subdirectory = try Staging.directory(in: directory)
            let name = URL(fileURLWithPath: resource.descriptor.filename).lastPathComponent
            guard !name.isEmpty, name != ".", name != "..", name.first != "/" else { throw RollError.integrity }
            let file = subdirectory.appendingPathComponent(name)
            try await cloud.download(resource.entry, to: file)
            guard try FileDigest.read(file) == resource.digest else { throw RollError.integrity }
            files.append(StagedResource(descriptor: resource.descriptor, file: file, digest: resource.digest))
        }
        return files
    }
}
