import Foundation
import SQLite3
import CryptoKit

struct LocalMapping: Codable {
    enum State: String, Codable {
        case discovered, exporting, uploading, verified, creatingProxy, proxyPending, optimized
    }

    let account: Int64
    let asset: UUID
    var revision: UUID
    var recorded: Date
    var info: AssetInfo
    var source: String
    var replacement: String?
    var state: State
    var proxyDigest: FileDigest?
    var restored: String?
}

@MainActor
final class AssetLedger {
    private let db: OpaquePointer
    private let privacyKey: SymmetricKey

    init(file: URL, privacyKey: SymmetricKey) throws {
        self.privacyKey = privacyKey
        var handle: OpaquePointer?
        guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            throw RollError.invalidResponse
        }
        db = handle
        do {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
            try execute("""
                PRAGMA synchronous=FULL;
                PRAGMA secure_delete=ON;
                CREATE TABLE IF NOT EXISTS local_mapping (
                  account INTEGER NOT NULL, id TEXT NOT NULL, value BLOB NOT NULL,
                  PRIMARY KEY (account, id)
                );
                CREATE TABLE IF NOT EXISTS quarantine (subject TEXT PRIMARY KEY);
                """)
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw RollError.invalidResponse }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw RollError.invalidResponse
        }
        return statement
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    func save(_ record: LocalMapping) throws {
        let data = try JSONEncoder().encode(record)
        let statement = try prepare("INSERT OR REPLACE INTO local_mapping VALUES (?, ?, ?)")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_int64(statement, 1, record.account) == SQLITE_OK,
              sqlite3_bind_text(statement, 2, record.asset.uuidString, -1, transient) == SQLITE_OK,
              data.withUnsafeBytes({ sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32(data.count), transient) }) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else { throw RollError.invalidResponse }
    }

    func mappings() throws -> [LocalMapping] {
        let statement = try prepare("SELECT value FROM local_mapping")
        defer { sqlite3_finalize(statement) }
        var result: [LocalMapping] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                guard let pointer = sqlite3_column_blob(statement, 0) else { throw RollError.integrity }
                let data = Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, 0)))
                result.append(try JSONDecoder().decode(LocalMapping.self, from: data))
            default: throw RollError.invalidResponse
            }
        }
    }

    func fingerprint(_ label: String) -> String {
        FileDigest.hex(HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: privacyKey))
    }

    func quarantined() throws -> Set<String> {
        let statement = try prepare("SELECT subject FROM quarantine")
        defer { sqlite3_finalize(statement) }
        var result = Set<String>()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                guard let text = sqlite3_column_text(statement, 0) else { throw RollError.integrity }
                result.insert(String(cString: text))
            default: throw RollError.invalidResponse
            }
        }
    }

    func quarantine(local: String, related: [LocalMapping]) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            let subjects = [local] + related.flatMap { [$0.source, $0.replacement, $0.restored, $0.asset.uuidString].compactMap { $0 } }
            let statement = try prepare("INSERT OR IGNORE INTO quarantine VALUES (?)")
            defer { sqlite3_finalize(statement) }
            for subject in subjects {
                guard sqlite3_bind_text(statement, 1, fingerprint(subject), -1, transient) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE,
                      sqlite3_reset(statement) == SQLITE_OK else { throw RollError.invalidResponse }
            }
            let remove = try prepare("DELETE FROM local_mapping WHERE account = ? AND id = ?")
            defer { sqlite3_finalize(remove) }
            for row in related {
                guard sqlite3_bind_int64(remove, 1, row.account) == SQLITE_OK,
                      sqlite3_bind_text(remove, 2, row.asset.uuidString, -1, transient) == SQLITE_OK,
                      sqlite3_step(remove) == SQLITE_DONE,
                      sqlite3_reset(remove) == SQLITE_OK else { throw RollError.invalidResponse }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func release(local: String) throws {
        let statement = try prepare("DELETE FROM quarantine WHERE subject = ?")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, fingerprint(local), -1, transient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else { throw RollError.invalidResponse }
    }
}
