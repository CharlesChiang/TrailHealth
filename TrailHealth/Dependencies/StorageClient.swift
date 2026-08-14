import Foundation
import CoreLocation
import Dependencies
import DependenciesMacros
import SQLite3

// All on-device persistence, backed by SQLite (iOS SDK's libsqlite3).
//
// SQLite was chosen over JSON files because a hiking session appends a GPS point
// every 1–5 seconds. With a JSON document that means read → decode → append →
// encode → rewrite on every fix, which is O(n²) over a session. Here each append
// is a single INSERT: O(1), and a crash mid-hike loses at most the last fix.
//
// This store also backs the offline tile cache (see TileCacheClient), so the map
// tiles and the hike data share one transactional store and one disk budget.
@DependencyClient
struct StorageClient: Sendable {
    // Sessions
    var loadSessions: @Sendable () async throws -> [HikingSession]
    var loadSession: @Sendable (_ id: UUID) async throws -> HikingSession?
    /// Writes the session row only. Track points arrive incrementally during a hike
    /// via `appendLocationPoint`, so this deliberately does not touch them.
    var saveSession: @Sendable (_ session: HikingSession) async throws -> Void
    /// Writes a complete session — header, track points, and heart-rate samples — in one
    /// transaction. Used for imported files, whose points all exist up front and would
    /// otherwise be dropped by `saveSession`.
    var importSession: @Sendable (_ session: HikingSession) async throws -> Void
    var deleteSession: @Sendable (_ id: UUID) async throws -> Void
    var appendLocationPoint: @Sendable (_ sessionID: UUID, _ point: LocationPoint) async throws -> Void
    var appendHeartRateSample: @Sendable (_ sessionID: UUID, _ sample: HeartRateSample) async throws -> Void
    var updateSessionEnergy: @Sendable (_ sessionID: UUID, _ kilocalories: Double) async throws -> Void
    var finishSession: @Sendable (_ sessionID: UUID, _ endDate: Date) async throws -> Void

    // Tile blobs — used by TileCacheClient for offline map persistence
    var loadTile: @Sendable (_ key: String) async throws -> Data?
    var saveTile: @Sendable (_ key: String, _ data: Data) async throws -> Void
    var tileExists: @Sendable (_ key: String) async throws -> Bool
    var tileCacheBytes: @Sendable () async throws -> Int
    var clearTileCache: @Sendable () async throws -> Void
}

// MARK: - DependencyKey

extension StorageClient: DependencyKey {
    static let liveValue: StorageClient = {
        let db = SQLiteStore.shared
        return StorageClient(
            loadSessions: { try await db.loadSessions() },
            loadSession: { try await db.loadSession(id: $0) },
            saveSession: { try await db.saveSession($0) },
            importSession: { try await db.importSession($0) },
            deleteSession: { try await db.deleteSession(id: $0) },
            appendLocationPoint: { try await db.appendLocationPoint(sessionID: $0, point: $1) },
            appendHeartRateSample: { try await db.appendHeartRate(sessionID: $0, sample: $1) },
            updateSessionEnergy: { try await db.updateEnergy(sessionID: $0, kcal: $1) },
            finishSession: { try await db.finishSession(sessionID: $0, endDate: $1) },
            loadTile: { try await db.loadTile(key: $0) },
            saveTile: { try await db.saveTile(key: $0, data: $1) },
            tileExists: { try await db.tileExists(key: $0) },
            tileCacheBytes: { try await db.tileCacheBytes() },
            clearTileCache: { try await db.clearTiles() }
        )
    }()

    static let previewValue = StorageClient(
        loadSessions: { [.mockCompleted] },
        loadSession: { _ in .mockCompleted },
        saveSession: { _ in },
        importSession: { _ in },
        deleteSession: { _ in },
        appendLocationPoint: { _, _ in },
        appendHeartRateSample: { _, _ in },
        updateSessionEnergy: { _, _ in },
        finishSession: { _, _ in },
        loadTile: { _ in nil },
        saveTile: { _, _ in },
        tileExists: { _ in false },
        tileCacheBytes: { 0 },
        clearTileCache: { }
    )

    static let testValue = StorageClient()
}

extension DependencyValues {
    var storageClient: StorageClient {
        get { self[StorageClient.self] }
        set { self[StorageClient.self] = newValue }
    }
}

// MARK: - SQLite implementation

enum StorageError: LocalizedError {
    case openFailed(String)
    case statementFailed(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let m):     return "Could not open the local database: \(m)"
        case .statementFailed(let m): return "Database operation failed: \(m)"
        }
    }
}

private actor SQLiteStore {
    static let shared = SQLiteStore()

    private var handle: OpaquePointer?
    private var isOpen = false

    // sqlite3_bind_text/blob need to copy the buffer, not retain a dangling pointer.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private var databaseURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("trailhealth.sqlite")
    }

    private func open() throws {
        guard !isOpen else { return }
        var db: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path, &db,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil
        ) == SQLITE_OK else {
            throw StorageError.openFailed(String(cString: sqlite3_errmsg(db)))
        }
        handle = db
        isOpen = true
        // WAL keeps readers non-blocking while a hike appends points.
        try exec("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA foreign_keys=ON;")
        try createSchema()
    }

    private func createSchema() throws {
        try exec("""
            CREATE TABLE IF NOT EXISTS sessions (
                id              TEXT PRIMARY KEY,
                start_date      REAL NOT NULL,
                end_date        REAL,
                status          TEXT NOT NULL,
                active_calories REAL NOT NULL DEFAULT 0,
                trail_id        TEXT
            );
            """)
        try exec("""
            CREATE TABLE IF NOT EXISTS location_points (
                session_id          TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
                timestamp           REAL NOT NULL,
                latitude            REAL NOT NULL,
                longitude           REAL NOT NULL,
                altitude            REAL NOT NULL,
                horizontal_accuracy REAL NOT NULL,
                speed               REAL NOT NULL
            );
            """)
        try exec("CREATE INDEX IF NOT EXISTS idx_lp ON location_points(session_id, timestamp);")
        try exec("""
            CREATE TABLE IF NOT EXISTS heart_rate_samples (
                session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
                timestamp  REAL NOT NULL,
                bpm        REAL NOT NULL
            );
            """)
        try exec("CREATE INDEX IF NOT EXISTS idx_hr ON heart_rate_samples(session_id, timestamp);")
        try exec("""
            CREATE TABLE IF NOT EXISTS tiles (
                key        TEXT PRIMARY KEY,
                data       BLOB NOT NULL,
                byte_count INTEGER NOT NULL,
                created_at REAL NOT NULL
            );
            """)
    }

    // MARK: Low-level helpers

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw StorageError.statementFailed(String(cString: sqlite3_errmsg(handle)))
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StorageError.statementFailed(String(cString: sqlite3_errmsg(handle)))
        }
        return stmt
    }

    private func run(_ sql: String, bind: (OpaquePointer) -> Void) throws {
        try open()
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw StorageError.statementFailed(String(cString: sqlite3_errmsg(handle)))
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, Self.transient)
    }

    // MARK: Sessions

    func saveSession(_ session: HikingSession) throws {
        try open()
        try run("""
            INSERT INTO sessions (id, start_date, end_date, status, active_calories, trail_id)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                end_date = excluded.end_date,
                status = excluded.status,
                active_calories = excluded.active_calories;
            """) { stmt in
            bindText(stmt, 1, session.id.uuidString)
            sqlite3_bind_double(stmt, 2, session.startDate.timeIntervalSince1970)
            if let end = session.endDate {
                sqlite3_bind_double(stmt, 3, end.timeIntervalSince1970)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            bindText(stmt, 4, session.status.rawValue)
            sqlite3_bind_double(stmt, 5, session.activeCalories)
            if let trailID = session.trailID {
                bindText(stmt, 6, trailID)
            } else {
                sqlite3_bind_null(stmt, 6)
            }
        }
    }

    /// Inserts a whole session atomically. Wrapped in a transaction so a failure
    /// part-way through cannot leave a header with a half-written track behind it.
    func importSession(_ session: HikingSession) throws {
        try open()
        try exec("BEGIN TRANSACTION;")
        do {
            try saveSession(session)
            for point in session.locationPoints {
                try appendLocationPoint(sessionID: session.id, point: point)
            }
            for sample in session.heartRateSamples {
                try appendHeartRate(sessionID: session.id, sample: sample)
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    func finishSession(sessionID: UUID, endDate: Date) throws {
        try run("UPDATE sessions SET end_date = ?, status = ? WHERE id = ?;") { stmt in
            sqlite3_bind_double(stmt, 1, endDate.timeIntervalSince1970)
            bindText(stmt, 2, HikingSession.Status.completed.rawValue)
            bindText(stmt, 3, sessionID.uuidString)
        }
    }

    func updateEnergy(sessionID: UUID, kcal: Double) throws {
        try run("UPDATE sessions SET active_calories = ? WHERE id = ?;") { stmt in
            sqlite3_bind_double(stmt, 1, kcal)
            bindText(stmt, 2, sessionID.uuidString)
        }
    }

    func deleteSession(id: UUID) throws {
        try run("DELETE FROM sessions WHERE id = ?;") { bindText($0, 1, id.uuidString) }
    }

    func appendLocationPoint(sessionID: UUID, point: LocationPoint) throws {
        try run("""
            INSERT INTO location_points
                (session_id, timestamp, latitude, longitude, altitude, horizontal_accuracy, speed)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """) { stmt in
            bindText(stmt, 1, sessionID.uuidString)
            sqlite3_bind_double(stmt, 2, point.timestamp.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 3, point.latitude)
            sqlite3_bind_double(stmt, 4, point.longitude)
            sqlite3_bind_double(stmt, 5, point.altitude)
            sqlite3_bind_double(stmt, 6, point.horizontalAccuracy)
            sqlite3_bind_double(stmt, 7, point.speed)
        }
    }

    func appendHeartRate(sessionID: UUID, sample: HeartRateSample) throws {
        try run("INSERT INTO heart_rate_samples (session_id, timestamp, bpm) VALUES (?, ?, ?);") { stmt in
            bindText(stmt, 1, sessionID.uuidString)
            sqlite3_bind_double(stmt, 2, sample.timestamp.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 3, sample.bpm)
        }
    }

    func loadSessions() throws -> [HikingSession] {
        try open()
        let stmt = try prepare("SELECT id FROM sessions ORDER BY start_date DESC;")
        defer { sqlite3_finalize(stmt) }
        var ids: [UUID] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cString = sqlite3_column_text(stmt, 0),
               let id = UUID(uuidString: String(cString: cString)) {
                ids.append(id)
            }
        }
        return try ids.compactMap { try loadSession(id: $0) }
    }

    func loadSession(id: UUID) throws -> HikingSession? {
        try open()

        let head = try prepare("""
            SELECT start_date, end_date, status, active_calories, trail_id
            FROM sessions WHERE id = ?;
            """)
        defer { sqlite3_finalize(head) }
        bindText(head, 1, id.uuidString)
        guard sqlite3_step(head) == SQLITE_ROW else { return nil }

        var session = HikingSession(
            id: id,
            startDate: Date(timeIntervalSince1970: sqlite3_column_double(head, 0))
        )
        if sqlite3_column_type(head, 1) != SQLITE_NULL {
            session.endDate = Date(timeIntervalSince1970: sqlite3_column_double(head, 1))
        }
        if let raw = sqlite3_column_text(head, 2),
           let status = HikingSession.Status(rawValue: String(cString: raw)) {
            session.status = status
        }
        session.activeCalories = sqlite3_column_double(head, 3)
        if sqlite3_column_type(head, 4) != SQLITE_NULL, let raw = sqlite3_column_text(head, 4) {
            session.trailID = String(cString: raw)
        }

        session.locationPoints = try loadPoints(sessionID: id)
        session.heartRateSamples = try loadHeartRates(sessionID: id)
        return session
    }

    private func loadPoints(sessionID: UUID) throws -> [LocationPoint] {
        let stmt = try prepare("""
            SELECT timestamp, latitude, longitude, altitude, horizontal_accuracy, speed
            FROM location_points WHERE session_id = ? ORDER BY timestamp ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sessionID.uuidString)
        var points: [LocationPoint] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            points.append(LocationPoint(
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                latitude: sqlite3_column_double(stmt, 1),
                longitude: sqlite3_column_double(stmt, 2),
                altitude: sqlite3_column_double(stmt, 3),
                horizontalAccuracy: sqlite3_column_double(stmt, 4),
                speed: sqlite3_column_double(stmt, 5)
            ))
        }
        return points
    }

    private func loadHeartRates(sessionID: UUID) throws -> [HeartRateSample] {
        let stmt = try prepare("""
            SELECT timestamp, bpm FROM heart_rate_samples
            WHERE session_id = ? ORDER BY timestamp ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sessionID.uuidString)
        var samples: [HeartRateSample] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            samples.append(HeartRateSample(
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                bpm: sqlite3_column_double(stmt, 1)
            ))
        }
        return samples
    }

    // MARK: Tiles

    func saveTile(key: String, data: Data) throws {
        try open()
        try run("""
            INSERT INTO tiles (key, data, byte_count, created_at) VALUES (?, ?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET
                data = excluded.data,
                byte_count = excluded.byte_count,
                created_at = excluded.created_at;
            """) { stmt in
            bindText(stmt, 1, key)
            _ = data.withUnsafeBytes { buffer in
                sqlite3_bind_blob(stmt, 2, buffer.baseAddress, Int32(data.count), Self.transient)
            }
            sqlite3_bind_int64(stmt, 3, Int64(data.count))
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        }
    }

    func loadTile(key: String) throws -> Data? {
        try open()
        let stmt = try prepare("SELECT data FROM tiles WHERE key = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
    }

    func tileExists(key: String) throws -> Bool {
        try open()
        let stmt = try prepare("SELECT 1 FROM tiles WHERE key = ? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    func tileCacheBytes() throws -> Int {
        try open()
        let stmt = try prepare("SELECT COALESCE(SUM(byte_count), 0) FROM tiles;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func clearTiles() throws {
        try open()
        try exec("DELETE FROM tiles;")
    }
}

// MARK: - Preview fixture

extension HikingSession {
    /// A fixed fixture rather than a computed one: as a `var` built from `.now` and a
    /// fresh `UUID()`, every access produced a different session, which made any test
    /// comparing two reads of it fail on identity and timestamps.
    static let mockCompleted: HikingSession = {
        let start = Date(timeIntervalSince1970: 1_699_000_000)
        var session = HikingSession(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000FE")!,
            startDate: start
        )
        session.endDate = start.addingTimeInterval(5 * 3600)
        session.status = .completed
        session.activeCalories = 1_450
        session.locationPoints = Trail.mockZugspitz.coordinates.enumerated().map { index, coord in
            LocationPoint(
                timestamp: start.addingTimeInterval(Double(index) * 60),
                latitude: coord[1],
                longitude: coord[0],
                altitude: coord.count > 2 ? coord[2] : 1_000,
                horizontalAccuracy: 8,
                speed: 1.1
            )
        }
        session.heartRateSamples = stride(from: 0, to: 100, by: 2).map { index in
            HeartRateSample(
                timestamp: start.addingTimeInterval(Double(index) * 60),
                bpm: 95 + 45 * sin(Double(index) / 12)
            )
        }
        return session
    }()
}
