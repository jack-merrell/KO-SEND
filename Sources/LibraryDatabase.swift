import Foundation
import SQLite3

actor LibraryDatabase {
    private let directory: URL?
    private var connection: Connection?

    init(directory: URL?) {
        self.directory = directory
    }

    func snapshot() throws -> (folders: [LibraryFolder], rows: [LibraryRow], manualOrder: [UUID]) {
        let db = try database()
        var folders: [LibraryFolder] = []
        var rows: [LibraryRow] = []
        let decoder = JSONDecoder()
        try db.run("SELECT payload FROM folders") {
            folders.append(try decoder.decode(LibraryFolder.self, from: Self.data($0, 0)))
        }
        try db.run("""
            SELECT tracks.payload, analysis.payload FROM tracks
            LEFT JOIN analysis ON analysis.id = tracks.id AND analysis.revision = tracks.revision AND analysis.version = ?
            """, [.integer(LibraryAnalysis.version)]) {
            let track = try decoder.decode(LibraryTrack.self, from: Self.data($0, 0))
            let analysis = sqlite3_column_type($0, 1) == SQLITE_NULL ? nil
                : try decoder.decode(LibraryAnalysis.self, from: Self.data($0, 1))
            rows.append(LibraryRow(track: track, analysis: analysis))
        }
        var manualOrder: [UUID] = []
        try db.run("SELECT payload FROM manual_order WHERE id = 1") {
            manualOrder = try decoder.decode([UUID].self, from: Self.data($0, 0))
        }
        return (folders, rows, manualOrder)
    }

    func saveManualOrder(_ order: [UUID]) throws {
        try database().run("""
            INSERT INTO manual_order(id, payload) VALUES (1, ?)
            ON CONFLICT(id) DO UPDATE SET payload = excluded.payload
            """, [.blob(try JSONEncoder().encode(order))])
    }

    func save(_ folder: LibraryFolder) throws {
        try save(folder, in: database(), encoder: JSONEncoder())
    }

    func saveScan(folders: [LibraryFolder], tracks: [LibraryTrack]) throws {
        let db = try database()
        let encoder = JSONEncoder()
        try db.run("BEGIN IMMEDIATE")
        do {
            for folder in folders { try save(folder, in: db, encoder: encoder) }
            try db.run("DELETE FROM current_scan")
            for track in tracks {
                let id = Value.text(track.id.uuidString)
                try db.run("INSERT INTO current_scan(id) VALUES (?)", [id])
                try db.run("""
                    INSERT INTO tracks(id, revision, payload) VALUES (?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET revision = excluded.revision, payload = excluded.payload
                    """, [id, .text(track.revision.key), .blob(try encoder.encode(track))])
            }
            try db.run("DELETE FROM tracks WHERE id NOT IN (SELECT id FROM current_scan)")
            try db.run("DELETE FROM analysis WHERE NOT EXISTS (SELECT 1 FROM tracks WHERE tracks.id = analysis.id AND tracks.revision = analysis.revision)")
            try db.run("COMMIT")
        } catch {
            try? db.run("ROLLBACK")
            throw error
        }
    }

    func save(_ analysis: LibraryAnalysis, peaks: [Float], for track: LibraryTrack) throws {
        let data = peaks.withUnsafeBytes { Data($0) }
        try database().run("""
            INSERT INTO analysis(id, revision, version, payload, waveform)
            SELECT ?, ?, ?, ?, ? FROM tracks WHERE id = ? AND revision = ?
            ON CONFLICT(id) DO UPDATE SET revision = excluded.revision, version = excluded.version,
              payload = excluded.payload, waveform = excluded.waveform
            """, [
                .text(track.id.uuidString), .text(track.revision.key), .integer(LibraryAnalysis.version),
                .blob(try JSONEncoder().encode(analysis)), .blob(data),
                .text(track.id.uuidString), .text(track.revision.key)
            ])
    }

    func peaks(for track: LibraryTrack) throws -> [Float]? {
        var peaks: [Float]?
        try database().run("SELECT waveform FROM analysis WHERE id = ? AND revision = ? AND version = ?", [
            .text(track.id.uuidString), .text(track.revision.key), .integer(LibraryAnalysis.version)
        ]) {
            let data = Self.data($0, 0)
            guard data.count.isMultiple(of: MemoryLayout<Float>.stride) else { return }
            var result = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.stride)
            _ = result.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            peaks = result
        }
        return peaks
    }

    private func save(_ folder: LibraryFolder, in db: Connection, encoder: JSONEncoder) throws {
        try db.run("""
            INSERT INTO folders(id, payload) VALUES (?, ?)
            ON CONFLICT(id) DO UPDATE SET payload = excluded.payload
            """, [.text(folder.id.uuidString), .blob(try encoder.encode(folder))])
    }

    private func database() throws -> Connection {
        if let connection { return connection }
        let dir = try directory ?? FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Track Library", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try (dir as NSURL).setResourceValue(true, forKey: .isExcludedFromBackupKey)
        let db = try Connection(path: dir.appendingPathComponent("Catalog.sqlite").path)
        try db.run("PRAGMA journal_mode = WAL")
        try db.run("CREATE TABLE IF NOT EXISTS folders(id TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        try db.run("CREATE TABLE IF NOT EXISTS tracks(id TEXT PRIMARY KEY, revision TEXT NOT NULL, payload BLOB NOT NULL)")
        try db.run("CREATE TABLE IF NOT EXISTS manual_order(id INTEGER PRIMARY KEY, payload BLOB NOT NULL)")
        try db.run("""
            CREATE TABLE IF NOT EXISTS analysis(
                id TEXT PRIMARY KEY, revision TEXT NOT NULL, version INTEGER NOT NULL,
                payload BLOB NOT NULL, waveform BLOB NOT NULL
            )
            """)
        try db.run("CREATE TEMP TABLE current_scan(id TEXT PRIMARY KEY)")
        connection = db
        // Earlier builds copied loaded tracks into this disposable cache.
        if directory == nil, let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: cache.appendingPathComponent("DualDeckTracks", isDirectory: true))
        }
        return db
    }

    private static func data(_ statement: OpaquePointer, _ index: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(statement, index))
        guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    private enum Value {
        case text(String), integer(Int), blob(Data)
    }

    private final class Connection {
        private let handle: OpaquePointer
        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(path: String) throws {
            var handle: OpaquePointer?
            let status = sqlite3_open(path, &handle)
            guard status == SQLITE_OK, let handle else {
                if let handle { sqlite3_close(handle) }
                throw LibraryError.catalog("SQLite error \(status).")
            }
            self.handle = handle
        }

        deinit { sqlite3_close(handle) }

        func run(_ sql: String, _ parameters: [Value] = [], row: (OpaquePointer) throws -> Void = { _ in }) throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw error
            }
            defer { sqlite3_finalize(statement) }
            for (offset, value) in parameters.enumerated() {
                let index = Int32(offset + 1)
                let status: Int32
                switch value {
                case .text(let text):
                    status = sqlite3_bind_text(statement, index, text, -1, Self.transient)
                case .integer(let number):
                    status = sqlite3_bind_int64(statement, index, Int64(number))
                case .blob(let data):
                    status = data.isEmpty ? sqlite3_bind_zeroblob(statement, index, 0)
                        : data.withUnsafeBytes {
                            sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient)
                        }
                }
                guard status == SQLITE_OK else { throw error }
            }
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                try row(statement)
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE else { throw error }
        }

        private var error: LibraryError {
            LibraryError.catalog(String(cString: sqlite3_errmsg(handle)))
        }
    }
}
