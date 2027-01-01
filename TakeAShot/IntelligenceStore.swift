import CryptoKit
import Darwin
import Foundation
import SQLite3

/// A retrieval unit from the original capture. Keep line geometry for citations even
/// when two identical strings appear in different parts of a scrolling screenshot.
struct CapturePassage: Equatable, Sendable {
    let captureID: UUID
    let ordinal: Int
    let lines: [OCRLine]

    var text: String { lines.map(\.text).joined(separator: "\n") }
    var textDigest: String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The budget is soft. Never split one recognized line into invented subregions.
    static func group(_ lines: [OCRLine], for id: UUID, budget: Int = 800) -> [Self] {
        var result: [Self] = []
        var current: [OCRLine] = []
        var length = 0
        for line in lines where !line.text.isEmpty {
            let count = line.text.count
            if !current.isEmpty, length + 1 + count > budget {
                result.append(Self(captureID: id, ordinal: result.count, lines: current))
                current.removeAll(keepingCapacity: true)
                length = 0
            }
            length += (current.isEmpty ? 0 : 1) + count
            current.append(line)
        }
        if !current.isEmpty {
            result.append(Self(captureID: id, ordinal: result.count, lines: current))
        }
        return result
    }
}

struct IndexedCapture: Equatable, Sendable {
    let source: String
    let metadata: CaptureMetadata
    let text: String
}

struct SmartSearchEmbedding: Equatable, Sendable {
    let modelIdentifier: String
    let revision: Int
    let vector: [Double]

    init(modelIdentifier: String, revision: Int, vector: [Double]) {
        self.modelIdentifier = modelIdentifier
        self.revision = revision
        self.vector = vector
    }
}

/// Short-lived synchronous connections, used under the library's index lock.
/// This database is derived data. No user-authored fields are stored here.
final class IntelligenceStore {
    static let filename = "intelligence.sqlite"
    // Bump when OCR, chunking or metadata semantics require rebuilding existing rows.
    static let pipelineVersion = 1

    private let db: OpaquePointer
    private typealias Statement = OpaquePointer

    init(url: URL) throws {
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        // NOFOLLOW also rejects symlinked ancestors such as /var/folders on macOS.
        // Canonicalize only the parent, so SQLite still rejects a symlink at the leaf.
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else {
            throw CocoaError(.fileNoSuchFile)
        }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + url.lastPathComponent
        let status = sqlite3_open_v2(path, &connection, flags, nil)
        guard status == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw DatabaseError(code: status)
        }
        db = connection
        sqlite3_busy_timeout(db, 1_000)
        try execute("PRAGMA foreign_keys = ON")
        try execute("PRAGMA secure_delete = ON")
        var version = 0
        try query("PRAGMA user_version") { version = Int(sqlite3_column_int($0, 0)) }
        switch version {
        case 0:
            try transaction {
                try execute("""
                    CREATE TABLE IF NOT EXISTS captures (
                        capture_id TEXT PRIMARY KEY NOT NULL,
                        source TEXT NOT NULL,
                        pipeline_version INTEGER NOT NULL,
                        indexed_at REAL NOT NULL,
                        metadata TEXT NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS passages (
                        capture_id TEXT NOT NULL REFERENCES captures(capture_id) ON DELETE CASCADE,
                        ordinal INTEGER NOT NULL,
                        text TEXT NOT NULL,
                        text_digest TEXT NOT NULL,
                        lines TEXT NOT NULL,
                        PRIMARY KEY(capture_id, ordinal)
                    ) WITHOUT ROWID;
                    CREATE TABLE IF NOT EXISTS passage_embeddings (
                        capture_id TEXT NOT NULL,
                        ordinal INTEGER NOT NULL,
                        model_identifier TEXT NOT NULL,
                        model_revision INTEGER NOT NULL,
                        text_digest TEXT NOT NULL,
                        dimensions INTEGER NOT NULL,
                        vector TEXT NOT NULL,
                        PRIMARY KEY(capture_id, ordinal, model_identifier, model_revision),
                        FOREIGN KEY(capture_id, ordinal)
                            REFERENCES passages(capture_id, ordinal) ON DELETE CASCADE
                    ) WITHOUT ROWID;
                    PRAGMA user_version = 2;
                    """)
            }
        case 1:
            try transaction {
                try execute("""
                    CREATE TABLE IF NOT EXISTS passage_embeddings (
                        capture_id TEXT NOT NULL,
                        ordinal INTEGER NOT NULL,
                        model_identifier TEXT NOT NULL,
                        model_revision INTEGER NOT NULL,
                        text_digest TEXT NOT NULL,
                        dimensions INTEGER NOT NULL,
                        vector TEXT NOT NULL,
                        PRIMARY KEY(capture_id, ordinal, model_identifier, model_revision),
                        FOREIGN KEY(capture_id, ordinal)
                            REFERENCES passages(capture_id, ordinal) ON DELETE CASCADE
                    ) WITHOUT ROWID;
                    PRAGMA user_version = 2;
                    """)
            }
        case 2: break
        default: throw CocoaError(.fileReadUnsupportedScheme)
        }
    }

    deinit { sqlite3_close(db) }

    @discardableResult
    func replace(
        id: UUID,
        source: String,
        metadata: CaptureMetadata,
        lines: [OCRLine],
        embeddings: [Int: SmartSearchEmbedding] = [:]
    ) throws -> IndexedCapture {
        let passages = CapturePassage.group(lines, for: id)
        try transaction {
            try delete(id)
            try query("""
                INSERT INTO captures(capture_id, source, pipeline_version, indexed_at, metadata)
                VALUES (?, ?, \(Self.pipelineVersion), ?, ?)
                """, [id.uuidString, source, String(Date().timeIntervalSince1970), try json(metadata)])
            for passage in passages {
                try query("""
                    INSERT INTO passages(capture_id, ordinal, text, text_digest, lines)
                    VALUES (?, ?, ?, ?, ?)
                    """, [id.uuidString, String(passage.ordinal), passage.text, passage.textDigest, try json(passage.lines)])
                guard let embedding = embeddings[passage.ordinal],
                      !embedding.modelIdentifier.isEmpty,
                      embedding.revision >= 0,
                      !embedding.vector.isEmpty,
                      embedding.vector.allSatisfy(\.isFinite) else { continue }
                try query("""
                    INSERT INTO passage_embeddings(
                        capture_id, ordinal, model_identifier, model_revision,
                        text_digest, dimensions, vector
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, [
                        id.uuidString,
                        String(passage.ordinal),
                        embedding.modelIdentifier,
                        String(embedding.revision),
                        passage.textDigest,
                        String(embedding.vector.count),
                        try json(embedding.vector),
                    ])
            }
        }
        return IndexedCapture(source: source, metadata: metadata, text: passages.map(\.text).joined(separator: "\n"))
    }

    func delete(_ id: UUID) throws {
        try query("DELETE FROM captures WHERE capture_id = ?", [id.uuidString])
    }

    /// Avoid decoding bounding boxes during normal library searches.
    func summaries() throws -> [UUID: IndexedCapture] {
        var result: [UUID: IndexedCapture] = [:]
        try query("""
            SELECT capture_id, source, metadata,
                (SELECT group_concat(text, char(10)) FROM (
                    SELECT text FROM passages WHERE capture_id = c.capture_id ORDER BY ordinal
                ))
            FROM captures AS c WHERE pipeline_version = \(Self.pipelineVersion)
            """) { row in
            guard let id = UUID(uuidString: string(row, 0)),
                  let metadata = try? JSONDecoder().decode(CaptureMetadata.self, from: Data(string(row, 2).utf8))
            else { return }
            result[id] = IndexedCapture(source: string(row, 1), metadata: metadata, text: string(row, 3))
        }
        return result
    }

    func passages(for id: UUID, source: String) throws -> [CapturePassage] {
        var result: [CapturePassage] = []
        try query("""
            SELECT ordinal, lines FROM passages JOIN captures USING (capture_id)
            WHERE capture_id = ? AND source = ? AND pipeline_version = \(Self.pipelineVersion)
            ORDER BY ordinal
            """, [id.uuidString, source]) { row in
            let lines = try JSONDecoder().decode([OCRLine].self, from: Data(string(row, 1).utf8))
            result.append(CapturePassage(captureID: id, ordinal: Int(sqlite3_column_int64(row, 0)), lines: lines))
        }
        return result
    }

    func embeddings(
        for id: UUID,
        source: String,
        modelIdentifier: String,
        revision: Int
    ) throws -> [Int: [Double]] {
        var result: [Int: [Double]] = [:]
        try query("""
            SELECT e.ordinal, e.text_digest, p.text_digest, e.dimensions, e.vector
            FROM passage_embeddings AS e
            JOIN passages AS p
              ON p.capture_id = e.capture_id AND p.ordinal = e.ordinal
            JOIN captures AS c ON c.capture_id = e.capture_id
            WHERE e.capture_id = ? AND c.source = ?
              AND e.model_identifier = ? AND e.model_revision = ?
              AND c.pipeline_version = \(Self.pipelineVersion)
            ORDER BY e.ordinal
            """, [id.uuidString, source, modelIdentifier, String(revision)]) { row in
            guard string(row, 1) == string(row, 2),
                  let vector = try? JSONDecoder().decode(
                      [Double].self,
                      from: Data(string(row, 4).utf8)
                  ),
                  vector.count == Int(sqlite3_column_int64(row, 3)),
                  !vector.isEmpty,
                  vector.allSatisfy(\.isFinite)
            else { return }
            result[Int(sqlite3_column_int64(row, 0))] = vector
        }
        return result
    }

    /// Adds derived vectors without replacing OCR or metadata. Each row is
    /// accepted only for the current source and matching passage digest.
    func upsertEmbeddings(
        id: UUID,
        source: String,
        embeddings: [Int: SmartSearchEmbedding]
    ) throws {
        guard !embeddings.isEmpty else { return }
        try transaction {
            var digests: [Int: String] = [:]
            try query("""
                SELECT p.ordinal, p.text_digest
                FROM passages AS p JOIN captures AS c USING (capture_id)
                WHERE p.capture_id = ? AND c.source = ?
                  AND c.pipeline_version = \(Self.pipelineVersion)
                """, [id.uuidString, source]) { row in
                digests[Int(sqlite3_column_int64(row, 0))] = string(row, 1)
            }
            for (ordinal, embedding) in embeddings {
                guard let digest = digests[ordinal],
                      !embedding.modelIdentifier.isEmpty,
                      embedding.revision >= 0,
                      !embedding.vector.isEmpty,
                      embedding.vector.allSatisfy(\.isFinite) else { continue }
                try query("""
                    INSERT OR REPLACE INTO passage_embeddings(
                        capture_id, ordinal, model_identifier, model_revision,
                        text_digest, dimensions, vector
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, [
                        id.uuidString,
                        String(ordinal),
                        embedding.modelIdentifier,
                        String(embedding.revision),
                        digest,
                        String(embedding.vector.count),
                        try json(embedding.vector),
                    ])
            }
        }
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        let status = sqlite3_exec(db, sql, nil, nil, nil)
        guard status == SQLITE_OK else { throw DatabaseError(code: status) }
    }

    private func query(_ sql: String, _ values: [String] = [], row: (Statement) throws -> Void = { _ in }) throws {
        var prepared: Statement?
        let status = sqlite3_prepare_v2(db, sql, -1, &prepared, nil)
        guard status == SQLITE_OK, let prepared else { throw DatabaseError(code: status) }
        defer { sqlite3_finalize(prepared) }
        for (index, value) in values.enumerated() {
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let code = sqlite3_bind_text(prepared, Int32(index + 1), value, Int32(value.utf8.count), copy)
            guard code == SQLITE_OK else { throw DatabaseError(code: code) }
        }
        while true {
            switch sqlite3_step(prepared) {
            case SQLITE_ROW: try row(prepared)
            case SQLITE_DONE: return
            case let code: throw DatabaseError(code: code)
            }
        }
    }

    private func string(_ row: Statement, _ column: Int32) -> String {
        guard let bytes = sqlite3_column_text(row, column) else { return "" }
        let count = Int(sqlite3_column_bytes(row, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    private func json(_ value: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    struct DatabaseError: LocalizedError {
        let code: Int32
        var isCorrupt: Bool { code == SQLITE_CORRUPT || code == SQLITE_NOTADB }
        var errorDescription: String? { "The local analysis index is unavailable (SQLite \(code))." }
    }
}
