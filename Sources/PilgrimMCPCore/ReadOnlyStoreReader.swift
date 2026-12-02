import Foundation
import JournalBackup
import JournalDomain
import SQLite3

public struct JournalSnapshot: Equatable, Sendable {
    public var entries: [JournalEntryRecord]
    public var kindCatalog: KindCatalog
    public var sourceDescription: String

    public init(
        entries: [JournalEntryRecord],
        kindCatalog: KindCatalog,
        sourceDescription: String
    ) {
        self.entries = entries
        self.kindCatalog = kindCatalog
        self.sourceDescription = sourceDescription
    }
}

public enum StoreReaderError: LocalizedError, Equatable, Sendable {
    case cannotOpenDatabase(path: String, message: String)
    case missingTable(String)
    case sqliteError(String)

    public var errorDescription: String? {
        switch self {
        case let .cannotOpenDatabase(path, message):
            "데이터베이스를 읽기 전용으로 열 수 없습니다 (\(path)): \(message)"
        case let .missingTable(table):
            "Pilgrim 저장소에서 테이블을 찾을 수 없습니다: \(table)"
        case let .sqliteError(message):
            "SQLite 조회 오류: \(message)"
        }
    }
}

/// Reads Pilgrim Journal entries in strict read-only mode from either a SwiftData SQLite
/// `Canonical.store` or a Pilgrim backup `.zip` archive.
public struct ReadOnlyStoreReader: Sendable {
    public init() {}

    public func load(from source: StoreSource) throws -> JournalSnapshot {
        switch source {
        case let .backup(url):
            let contents = try JournalBackupService().readAndValidate(from: url)
            let active = contents.entries
                .filter { !$0.isDeleted }
                .sorted(by: Self.timelineOrder)
            return JournalSnapshot(
                entries: active,
                kindCatalog: contents.kindCatalog ?? KindCatalog(),
                sourceDescription: source.description
            )

        case let .sqlite(storeURL, kindCatalogPlistURL):
            let entries = try readEntriesFromSQLite(at: storeURL)
            let catalog = PilgrimStoreLocator.loadKindCatalog(fromPlistURL: kindCatalogPlistURL)
            return JournalSnapshot(
                entries: entries,
                kindCatalog: catalog,
                sourceDescription: source.description
            )
        }
    }

    private func readEntriesFromSQLite(at storeURL: URL) throws -> [JournalEntryRecord] {
        let db = try openReadOnly(at: storeURL)
        defer { sqlite3_close(db) }

        _ = sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)
        _ = sqlite3_exec(db, "PRAGMA busy_timeout = 3000;", nil, nil, nil)

        let columns = try tableColumns(in: db, table: "ZJOURNALENTRYENTITY")
        guard !columns.isEmpty else {
            throw StoreReaderError.missingTable("ZJOURNALENTRYENTITY")
        }

        let desiredColumns = [
            "ZSTABLEID",
            "ZKINDRAW",
            "ZTITLE",
            "ZBODY",
            "ZOCCURREDAT",
            "ZORIGINALTIMEZONE",
            "ZTAGSDATA",
            "ZISSTARRED",
            "ZISPINNED",
            "ZDETAILSDATA",
            "ZSOURCEUUID",
            "ZCURRENTREVISIONID",
            "ZUPDATEDAT",
            "ZMODIFIEDBYDEVICEID",
            "ZDELETEDAT",
        ]

        let selectExpressions = desiredColumns.map { col in
            columns.contains(col) ? col : "NULL AS \(col)"
        }.joined(separator: ", ")

        let whereClause = columns.contains("ZDELETEDAT") ? "WHERE ZDELETEDAT IS NULL" : ""
        let sql = "SELECT \(selectExpressions) FROM ZJOURNALENTRYENTITY \(whereClause);"

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
            let stmt = statement
        else {
            throw StoreReaderError.sqliteError(lastErrorMessage(db))
        }
        defer { sqlite3_finalize(stmt) }

        // SwiftDataJournalRepository uses default JSONEncoder() (Apple reference-date numbers).
        let decoder = JSONDecoder()
        var entries: [JournalEntryRecord] = []

        while true {
            let stepResult = sqlite3_step(stmt)
            if stepResult == SQLITE_DONE { break }
            guard stepResult == SQLITE_ROW else {
                throw StoreReaderError.sqliteError(lastErrorMessage(db))
            }

            let id = readUUID(stmt, column: 0) ?? UUID()
            let kindRaw = readString(stmt, column: 1) ?? ""
            let kind = kindRaw.isEmpty ? JournalKind.unclassified : JournalKind(id: kindRaw)
            let title = readString(stmt, column: 2) ?? ""
            let body = readString(stmt, column: 3) ?? ""
            let occurredAt = readDate(stmt, column: 4) ?? Date(timeIntervalSinceReferenceDate: 0)
            let originalTimeZone = readString(stmt, column: 5)
            let tags: [String]
            if let tagsData = readData(stmt, column: 6) {
                tags = (try? decoder.decode([String].self, from: tagsData)) ?? []
            } else {
                tags = []
            }
            let isStarred = sqlite3_column_int(stmt, 7) != 0
            let isPinned = sqlite3_column_int(stmt, 8) != 0
            let details: EntryDetails
            if let detailsData = readData(stmt, column: 9) {
                details =
                    (try? decoder.decode(EntryDetails.self, from: detailsData)) ?? EntryDetails()
            } else {
                details = EntryDetails()
            }
            let sourceUUID = readString(stmt, column: 10)
            let currentRevisionID = readUUID(stmt, column: 11) ?? UUID()
            let updatedAt = readDate(stmt, column: 12) ?? occurredAt
            let modifiedByDeviceID = readString(stmt, column: 13) ?? ""
            let deletedAt = readDate(stmt, column: 14)

            guard deletedAt == nil else { continue }

            entries.append(
                JournalEntryRecord(
                    id: id,
                    kind: kind,
                    title: title,
                    body: body,
                    occurredAt: occurredAt,
                    originalTimeZone: originalTimeZone,
                    tags: tags,
                    isStarred: isStarred,
                    isPinned: isPinned,
                    details: details,
                    sourceUUID: sourceUUID,
                    sourceMetadata: nil,
                    currentRevisionID: currentRevisionID,
                    updatedAt: updatedAt,
                    modifiedByDeviceID: modifiedByDeviceID,
                    deletedAt: nil
                )
            )
        }

        return entries.sorted(by: Self.timelineOrder)
    }

    private func openReadOnly(at storeURL: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(
            storeURL.path,
            &db,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
            nil
        )
        if rc == SQLITE_OK, let opened = db {
            // Verify the handle can actually read a WAL database (e.g. -shm access).
            var checkStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                opened, "SELECT 1 FROM sqlite_master LIMIT 1;", -1, &checkStmt, nil)
                == SQLITE_OK
            {
                sqlite3_finalize(checkStmt)
                return opened
            }
            sqlite3_finalize(checkStmt)
            sqlite3_close(opened)
            db = nil
        } else if let opened = db {
            sqlite3_close(opened)
            db = nil
        }

        // Fallback for read-only directories where SQLite cannot create -shm: immutable=1.
        let encodedPath =
            storeURL.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
            ?? storeURL.path
        let uri = "file:\(encodedPath)?mode=ro&immutable=1"
        let fallbackRC = sqlite3_open_v2(
            uri,
            &db,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX,
            nil
        )
        guard fallbackRC == SQLITE_OK, let opened = db else {
            let message = db.map(lastErrorMessage) ?? "SQLite error code \(fallbackRC)"
            if let db { sqlite3_close(db) }
            throw StoreReaderError.cannotOpenDatabase(path: storeURL.path, message: message)
        }
        return opened
    }

    private func tableColumns(in db: OpaquePointer, table: String) throws -> Set<String> {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK,
            let stmt
        else {
            throw StoreReaderError.sqliteError(lastErrorMessage(db))
        }
        defer { sqlite3_finalize(stmt) }

        var names: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = readString(stmt, column: 1) {
                names.insert(name.uppercased())
            }
        }
        return names
    }

    private func readString(_ stmt: OpaquePointer, column: Int32) -> String? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL,
            let cStr = sqlite3_column_text(stmt, column)
        else { return nil }
        return String(cString: cStr)
    }

    private func readDate(_ stmt: OpaquePointer, column: Int32) -> Date? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, column))
    }

    private func readData(_ stmt: OpaquePointer, column: Int32) -> Data? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL else { return nil }
        let byteCount = Int(sqlite3_column_bytes(stmt, column))
        guard byteCount > 0, let ptr = sqlite3_column_blob(stmt, column) else { return nil }
        return Data(bytes: ptr, count: byteCount)
    }

    private func readUUID(_ stmt: OpaquePointer, column: Int32) -> UUID? {
        let type = sqlite3_column_type(stmt, column)
        if type == SQLITE_BLOB, let data = readData(stmt, column: column), data.count == 16 {
            let bytes = [UInt8](data)
            return UUID(
                uuid: (
                    bytes[0], bytes[1], bytes[2], bytes[3],
                    bytes[4], bytes[5], bytes[6], bytes[7],
                    bytes[8], bytes[9], bytes[10], bytes[11],
                    bytes[12], bytes[13], bytes[14], bytes[15]
                )
            )
        }
        if type == SQLITE_TEXT, let text = readString(stmt, column: column) {
            return UUID(uuidString: text)
        }
        return nil
    }

    private func lastErrorMessage(_ db: OpaquePointer) -> String {
        guard let cStr = sqlite3_errmsg(db) else { return "unknown SQLite error" }
        return String(cString: cStr)
    }

    private static func timelineOrder(
        _ lhs: JournalEntryRecord,
        _ rhs: JournalEntryRecord
    ) -> Bool {
        if lhs.occurredAt != rhs.occurredAt {
            return lhs.occurredAt > rhs.occurredAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}
