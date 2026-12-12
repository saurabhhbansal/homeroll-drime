import Foundation
import CryptoKit

/// The copy of the analysis kept in Drime ("HomeRoll Drime/analysis-v1.lzfse"): JSON, LZFSE-compressed, keyed by
/// the photos' SHA-256. Platform-neutral so the live check runs exactly this code against Drime.
enum AnalysisFile {
    static let folderName = "HomeRoll Drime"
    static let fileName = "analysis-v1.lzfse"
    /// Face alignment version: 3 = face-box framing, refined by landmarks only where they agree with the box
    /// (1 fed the model rotated one-eye crops; 2 still mixed framings). A higher version re-analyses face photos.
    static let faceAlignment = 3

    struct SyncFace: Codable, Sendable, Equatable {
        var x: Float, y: Float, w: Float, h: Float, q: Float
        var e: String?          // identity vector, 8-bit, base64
        var p: String?          // person
        var m: Bool?            // assigned by hand
        var r: [String]?        // not these people
    }

    struct File: Codable, Sendable {
        var version: Int
        var items: [String: ContentAnalysis]
        var faces: [String: [SyncFace]]?
        var people: [PersonRecord]?
        /// MobileCLIP picture vectors (CLIPEncoder.pack), base64
        var clip: [String: String]?
        /// Face alignment the vectors were made with; files without it (version 1 alignment) carry unusable face
        /// vectors and are not adopted for faces (labels, text and picture vectors still are).
        var faceAlignment: Int?
    }

    static func pack(_ v: [Float]) -> String {
        Data(v.map { UInt8(bitPattern: Int8(max(-127, min(127, ($0 * 127).rounded())))) }).base64EncodedString()
    }

    static func unpack(_ s: String) -> [Float]? {
        guard let d = Data(base64Encoded: s), !d.isEmpty else { return nil }
        return PeopleClusterer.normalized(d.map { Float(Int8(bitPattern: $0)) / 127 })
    }

    static func encode(_ f: File) throws -> Data {
        try (JSONEncoder().encode(f) as NSData).compressed(using: .lzfse) as Data
    }

    static func decode(_ packed: Data) throws -> File {
        let raw = try (packed as NSData).decompressed(using: .lzfse) as Data
        return try JSONDecoder().decode(File.self, from: raw)
    }

    /// The copies in the folder, newest first (Drime may have renamed one on a name clash).
    static func copies(in folder: DrimeEntry) async throws -> [DrimeEntry] {
        let stem = (fileName as NSString).deletingPathExtension
        return try await DrimeAPI.shared.children(of: folder).filter { !$0.isFolder && $0.name.hasPrefix(stem) }
            .sorted { $0.id > $1.id }
    }

    static func download(_ entry: DrimeEntry) async throws -> File {
        try decode(try await DrimeAPI.shared.data(entry.hash))
    }

    /// Uploads a new copy, then moves the older ones to the Drime trash.
    @discardableResult
    static func upload(_ packed: Data, to folder: DrimeEntry, replacing old: [DrimeEntry]) async throws -> DrimeEntry {
        let api = DrimeAPI.shared
        let dir = FileManager.default.temporaryDirectory
        let file = dir.appendingPathComponent("analysis-\(UUID().uuidString)")
        let body = dir.appendingPathComponent("analysis-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        try packed.write(to: file)
        let sha = SHA256.hash(data: packed).map { String(format: "%02x", $0) }.joined()
        let up = DrimeAPI.Upload(file: file, name: fileName, size: Int64(packed.count), mime: "application/octet-stream",
                                 parentID: folder.id, sha256: sha, lastModified: Int64(Date().timeIntervalSince1970 * 1000))
        let entry: DrimeEntry
        if up.size >= DrimeAPI.multipartCutoff {
            entry = try await api.multipartUpload(up) { _ in }
        } else {
            let req = try api.directUploadRequest(up, body: body)
            let (d, resp) = try await URLSession.shared.upload(for: req, fromFile: body)
            entry = try DrimeAPI.uploadResult(d, resp)
        }
        let stale = old.map(\.id).filter { $0 != entry.id }
        if !stale.isEmpty { try? await api.trash(stale) }
        return entry
    }
}
