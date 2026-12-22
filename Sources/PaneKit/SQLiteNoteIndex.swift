import Darwin
import Foundation
import SQLite3

/// Disposable SQLite-backed note index cache (decision 227; PLAN-0.8.0 D1–D3, D5).
///
/// Lives under `~/Library/Caches/<build profile>/index-<vault id>.sqlite`, never inside the vault.
/// Holds only data derived from the files on disk: metadata, bounded title/preview, normalized
/// body, an FTS5 trigram index for 3+ character queries, and a compact FTS5 1- and 2-character
/// index for short Latin and CJK queries so no query ever scans every body.
///
/// Owned exclusively by `VaultService`'s serial `indexQueue` (just like `NoteIndex`), so no
/// internal locking is needed. Deleting the cache file costs a background rebuild and nothing else.
public final class SQLiteNoteIndex {

    public enum IndexError: Error {
        case openFailed(Int32, String)
        case corrupt(Int32, String)
        case sqlFailed(Int32, String)
        case invalidCacheDirectory(String)
        case closed

        public var isCorruption: Bool {
            if case .corrupt = self { return true }
            return false
        }
    }

    public static func isCorruptionError(_ rc: Int32) -> Bool {
        let primary = rc & 0xFF
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB
    }

    /// Bumped to 2 when FTS5 `secure-delete = 1` became permanent at schema creation (227).
    public static let schemaVersion: Int32 = 2

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let exactBodyScoreThreshold = 256
    // Smaller FTS blocks shorten the secure-delete commit on each edit (232).
    private static let ftsBlockSize = 480

    // MARK: - Cache path helpers (D1)

    /// Standard disposable cache folder for the active `BuildProfile`:
    /// `~/Library/Caches/Pane` (release) or `~/Library/Caches/Pane (Debug)` (scratch).
    public static func standardCacheDirectory(
        appName: String = BuildProfile.current.cachesDirectoryName,
        fileManager: FileManager = .default
    ) throws -> URL {
        let base = try fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base.appendingPathComponent(appName, isDirectory: true)
    }

    /// Stable cache file URL for `vault` inside `directory`: `index-<16-hex-vault-id>.sqlite`.
    public static func cacheURL(for vault: URL, in directory: URL) -> URL {
        let canonical = vault.standardizedFileURL
            .resolvingSymlinksInPath()
            .path
            .precomposedStringWithCanonicalMapping
        let hash = ContentHash.of(Data(canonical.utf8))
        let vaultID = String(hash.prefix(16))
        return directory.appendingPathComponent("index-\(vaultID).sqlite")
    }

    /// Removes the SQLite file and its WAL/SHM sidecars if present.
    public static func removeCacheFiles(at dbURL: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? fm.removeItem(atPath: dbURL.path + suffix)
        }
    }

    // MARK: - In-memory lightweight title list (D2: ~1 MiB at 10k, no bodies or previews in RAM)

    private struct MetaEntry {
        var id: Int64
        var filename: String
        var canonicalKey: String
        var size: Int64
        var mtimeNs: Int64
        var availability: NoteAvailability
        var indexed: Bool
        var title: String
        var textFlags: NoteSearch.TextFlags
        var hasBody: Bool

        var modified: Date {
            Date(timeIntervalSince1970: Double(mtimeNs) / 1_000_000_000.0)
        }
    }

    private struct FrozenItem {
        let id: Int64
        let filename: String
        let title: String
        let activity: Date
        let pinned: Bool
    }

    private enum FrozenBacking {
        /// Fast zero-ARC backing for `.modified` empty queries once every row has a SQLite rowid.
        case ids([Int64], pinnedIDs: Set<Int64>)
        case items([FrozenItem])

        var count: Int {
            switch self {
            case .ids(let ids, _): return ids.count
            case .items(let items): return items.count
            }
        }
    }

    private struct FrozenQuery {
        let generation: Int
        let query: String
        let backing: FrozenBacking
        let banded: Bool
        let totalNotes: Int
        let indexedNotes: Int
        let current: String?
        let formatContext: NoteOrdering.FormatContext
    }

    public struct ReconcilePlan {
        fileprivate struct WorkItem {
            var meta: VaultIO.FileMetadata
            var needsBodyRead: Bool
        }
        fileprivate var pending: [WorkItem]
        fileprivate var cursor: Int = 0
        public internal(set) var writesInPass: Int = 0
        public var totalNotes: Int
        public var isComplete: Bool { cursor >= pending.count }
    }

    public let dbURL: URL
    private let isCaseSensitiveVolume: Bool
    private var db: OpaquePointer?
    /// Set when any read or write observes `SQLITE_CORRUPT` / `SQLITE_NOTADB` (227).
    public private(set) var corrupted = false

    // Contiguous metadata storage + O(1) lookups by canonical key and SQLite rowid.
    private var entries: [MetaEntry] = []
    private var slotByCanonical: [String: Int] = [:]
    private var slotByID: [Int64: Int] = [:]
    private var indexedCount = 0
    private var frozen: FrozenQuery?
    /// Cached rowids sorted by `(mtimeNs DESC, filename DESC)` for O(1) ⌘P opens; cleared on any mutation.
    private var sortedIDsByModified: [Int64]?

    // Reusable ASCII bitsets for zero-allocation short-token extraction on pure-ASCII notes.
    private var ascii2Bitset = [UInt64](repeating: 0, count: 256)
    private var asciiTokenBuf: [UInt8] = []

    // Prepared statements (owned and finalized before sqlite3_close_v2).
    private var stmtInsertNote: OpaquePointer?
    private var stmtUpdateNote: OpaquePointer?
    private var stmtUpdateFilename: OpaquePointer?
    private var stmtUpdateMetaOnly: OpaquePointer?
    private var stmtClearBodyForUpdate: OpaquePointer?
    private var stmtDeleteNote: OpaquePointer?
    private var stmtSelectBody: OpaquePointer?
    private var stmtInsertFts: OpaquePointer?
    private var stmtDeleteFts: OpaquePointer?
    private var stmtInsertShort: OpaquePointer?
    private var stmtDeleteShort: OpaquePointer?
    private var stmtSearchTrigram: OpaquePointer?
    private var stmtSearchShort: OpaquePointer?

    public init(vault: URL, cacheDirectory: URL) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: cacheDirectory.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw IndexError.invalidCacheDirectory(cacheDirectory.path)
            }
        } else {
            try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        }

        let volumeValues = try? vault.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        self.isCaseSensitiveVolume = volumeValues?.volumeSupportsCaseSensitiveNames ?? false
        self.dbURL = Self.cacheURL(for: vault, in: cacheDirectory)
        self.asciiTokenBuf.reserveCapacity(4096)

        let openedExisting = try openOrRebuild()
        do {
            try prepareStatements()
            try loadMetadataFromDisk()
        } catch let error as IndexError where openedExisting && error.isCorruption {
            // Corrupt table encountered right after fast open: silently rebuild empty cache (227).
            try rebuildEmpty()
        }
    }

    deinit {
        close()
    }

    public var totalNotes: Int { entries.count }
    public var indexedNotes: Int { indexedCount }
    public var filenames: Set<String> { Set(entries.map(\.filename)) }

    public func title(for filename: String) -> String? {
        guard let slot = slotByCanonical[canonicalKey(for: filename)] else { return nil }
        return entries[slot].title
    }

    public func hasIndexedEntry(for filename: String) -> Bool {
        guard let slot = slotByCanonical[canonicalKey(for: filename)] else { return false }
        return entries[slot].indexed
    }

    /// Drops the current cache files and opens a fresh empty SQLite database with the same URL (227).
    public func rebuildEmpty() throws {
        finalizeStatements()
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
        Self.removeCacheFiles(at: dbURL)
        entries.removeAll(keepingCapacity: false)
        slotByCanonical.removeAll(keepingCapacity: false)
        slotByID.removeAll(keepingCapacity: false)
        indexedCount = 0
        frozen = nil
        sortedIDsByModified = nil
        corrupted = false

        _ = try createFreshDatabase()
        try prepareStatements()
    }

    // MARK: - Open / schema / corruption recovery (D1)

    /// Opens an existing cache (checking only `user_version` and schema tables — no whole-file
    /// `quick_check` at launch, 227) or creates a fresh database. Returns `true` if an existing
    /// database was reused.
    private func openOrRebuild() throws -> Bool {
        let existed = FileManager.default.fileExists(atPath: dbURL.path)
        if existed {
            if let handle = try? openHandle(at: dbURL) {
                if validateExistingDatabase(handle) {
                    self.db = handle
                    do {
                        try applyRuntimePragmas(handle)
                        return true
                    } catch {
                        self.db = nil
                        sqlite3_close_v2(handle)
                    }
                } else {
                    sqlite3_close_v2(handle)
                }
            }
            // Corrupt header/schema or version mismatch: silently drop cache files and rebuild (D1).
            Self.removeCacheFiles(at: dbURL)
        }

        _ = try createFreshDatabase()
        return false
    }

    private func createFreshDatabase() throws -> OpaquePointer {
        let handle = try openHandle(at: dbURL)
        do {
            // `auto_vacuum = INCREMENTAL` must be set before any table is created.
            try exec(handle, "PRAGMA auto_vacuum = INCREMENTAL;")
            try applyRuntimePragmas(handle)
            try createSchema(handle)
            self.db = handle
            return handle
        } catch {
            sqlite3_close_v2(handle)
            Self.removeCacheFiles(at: dbURL)
            throw error
        }
    }

    private func openHandle(at url: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let handle { sqlite3_close_v2(handle) }
            throw IndexError.openFailed(rc, msg)
        }
        return handle
    }

    private func applyRuntimePragmas(_ handle: OpaquePointer) throws {
        try exec(handle, """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA cache_size = -2000;
            PRAGMA temp_store = MEMORY;
            PRAGMA secure_delete = ON;
            PRAGMA busy_timeout = 2000;
            """)
    }

    private func validateExistingDatabase(_ handle: OpaquePointer) -> Bool {
        guard let version = queryInt32(handle, "PRAGMA user_version;"),
              version == Self.schemaVersion else {
            return false
        }
        // Skip whole-file `PRAGMA quick_check` at launch (0.93 s at 10k); runtime SQLITE_CORRUPT
        // in any query or write silently drops and rebuilds the cache instead (227).
        let required = ["meta", "notes", "notes_fts", "notes_short_fts"]
        for name in required {
            let found = queryString(
                handle,
                "SELECT name FROM sqlite_master WHERE name = '\(name)' LIMIT 1;"
            )
            if found != name { return false }
        }
        return true
    }

    private func createSchema(_ handle: OpaquePointer) throws {
        try exec(handle, """
            CREATE TABLE meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE notes (
                id INTEGER PRIMARY KEY,
                filename TEXT NOT NULL UNIQUE,
                canonical_key TEXT NOT NULL UNIQUE,
                size INTEGER NOT NULL,
                mtime_ns INTEGER NOT NULL,
                availability INTEGER NOT NULL,
                indexed INTEGER NOT NULL,
                title TEXT NOT NULL,
                preview TEXT NOT NULL,
                body TEXT,
                text_flags INTEGER NOT NULL DEFAULT 0
            );
            CREATE VIRTUAL TABLE notes_fts USING fts5(
                body,
                content='',
                tokenize='trigram'
            );
            CREATE VIRTUAL TABLE notes_short_fts USING fts5(
                tokens,
                content='',
                detail=none,
                columnsize=0,
                tokenize='ascii'
            );
            INSERT INTO notes_fts(notes_fts, rank) VALUES('secure-delete', 1);
            INSERT INTO notes_short_fts(notes_short_fts, rank) VALUES('secure-delete', 1);
            INSERT INTO notes_fts(notes_fts, rank) VALUES('pgsz', \(Self.ftsBlockSize));
            INSERT INTO notes_short_fts(notes_short_fts, rank) VALUES('pgsz', \(Self.ftsBlockSize));
            PRAGMA user_version = \(Self.schemaVersion);
            """)
    }

    private func prepareStatements() throws {
        guard let db else { throw IndexError.closed }
        stmtInsertNote = try prepare(
            db,
            """
            INSERT INTO notes(filename, canonical_key, size, mtime_ns, availability, indexed, title, preview, body, text_flags)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        )
        stmtUpdateNote = try prepare(
            db,
            """
            UPDATE notes
            SET filename = ?, size = ?, mtime_ns = ?, availability = ?, indexed = ?, title = ?, preview = ?, body = ?, text_flags = ?
            WHERE id = ?
            """
        )
        stmtUpdateFilename = try prepare(db, "UPDATE notes SET filename = ? WHERE id = ?")
        stmtUpdateMetaOnly = try prepare(
            db,
            "UPDATE notes SET filename = ?, size = ?, mtime_ns = ?, availability = ?, indexed = ? WHERE id = ?"
        )
        stmtClearBodyForUpdate = try prepare(db, "UPDATE notes SET indexed = 0, body = NULL WHERE id = ?")
        stmtDeleteNote = try prepare(db, "DELETE FROM notes WHERE id = ?")
        stmtSelectBody = try prepare(db, "SELECT body FROM notes WHERE id = ?")
        stmtInsertFts = try prepare(db, "INSERT INTO notes_fts(rowid, body) VALUES(?, ?)")
        stmtDeleteFts = try prepare(db, "INSERT INTO notes_fts(notes_fts, rowid, body) VALUES('delete', ?, ?)")
        stmtInsertShort = try prepare(db, "INSERT INTO notes_short_fts(rowid, tokens) VALUES(?, ?)")
        stmtDeleteShort = try prepare(
            db, "INSERT INTO notes_short_fts(notes_short_fts, rowid, tokens) VALUES('delete', ?, ?)"
        )
        stmtSearchTrigram = try prepare(db, "SELECT rowid FROM notes_fts WHERE notes_fts MATCH ?")
        stmtSearchShort = try prepare(db, "SELECT rowid FROM notes_short_fts WHERE notes_short_fts MATCH ?")
    }

    private func finalizeStatements() {
        let stmts = [
            stmtInsertNote, stmtUpdateNote, stmtUpdateFilename, stmtUpdateMetaOnly,
            stmtClearBodyForUpdate, stmtDeleteNote, stmtSelectBody,
            stmtInsertFts, stmtDeleteFts, stmtInsertShort, stmtDeleteShort,
            stmtSearchTrigram, stmtSearchShort,
        ]
        for s in stmts {
            if let s { sqlite3_finalize(s) }
        }
        stmtInsertNote = nil
        stmtUpdateNote = nil
        stmtUpdateFilename = nil
        stmtUpdateMetaOnly = nil
        stmtClearBodyForUpdate = nil
        stmtDeleteNote = nil
        stmtSelectBody = nil
        stmtInsertFts = nil
        stmtDeleteFts = nil
        stmtInsertShort = nil
        stmtDeleteShort = nil
        stmtSearchTrigram = nil
        stmtSearchShort = nil
    }

    private func loadMetadataFromDisk() throws {
        guard let db else { throw IndexError.closed }
        entries.removeAll(keepingCapacity: true)
        slotByCanonical.removeAll(keepingCapacity: true)
        slotByID.removeAll(keepingCapacity: true)
        indexedCount = 0
        sortedIDsByModified = nil

        let stmt = try prepare(
            db,
            "SELECT id, filename, canonical_key, size, mtime_ns, availability, indexed, title, text_flags, body IS NOT NULL FROM notes"
        )
        defer { sqlite3_finalize(stmt) }

        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                let msg = String(cString: sqlite3_errmsg(db))
                if Self.isCorruptionError(rc) {
                    corrupted = true
                    throw IndexError.corrupt(rc, msg)
                }
                throw IndexError.sqlFailed(rc, msg)
            }
            let id = sqlite3_column_int64(stmt, 0)
            let filename = columnText(stmt, 1)
            let canonical = columnText(stmt, 2)
            let size = sqlite3_column_int64(stmt, 3)
            let mtimeNs = sqlite3_column_int64(stmt, 4)
            let availCode = sqlite3_column_int(stmt, 5)
            let indexed = sqlite3_column_int(stmt, 6) != 0
            let title = columnText(stmt, 7)
            let flagsRaw = UInt8(truncatingIfNeeded: sqlite3_column_int(stmt, 8))
            let hasBody = sqlite3_column_int(stmt, 9) != 0

            let availability: NoteAvailability = availCode == 1
                ? .evicted(logicalSize: Int(size))
                : .available

            let slot = entries.count
            let entry = MetaEntry(
                id: id,
                filename: filename,
                canonicalKey: canonical == filename ? filename : canonical,
                size: size,
                mtimeNs: mtimeNs,
                availability: availability,
                indexed: indexed,
                title: title,
                textFlags: NoteSearch.TextFlags(rawValue: flagsRaw),
                hasBody: hasBody
            )
            entries.append(entry)
            slotByCanonical[entry.canonicalKey] = slot
            slotByID[id] = slot
            if indexed { indexedCount += 1 }
        }
    }

    /// Closes SQLite cleanly with a fast WAL truncate checkpoint (no `VACUUM` or `optimize` at
    /// quit — deleted text is already removed at delete time via FTS5 `secure-delete`, 227).
    public func close() {
        guard let db else { return }
        finalizeStatements()
        if !corrupted {
            _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        }
        sqlite3_close_v2(db)
        self.db = nil
    }

    private func checkpointTruncate() {
        guard let db, !corrupted else { return }
        _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
    }

    // MARK: - Canonical filename identity (D3)

    private func canonicalKey(for filename: String) -> String {
        let isPureASCII = filename.utf8.allSatisfy { $0 < 0x80 }
        if isPureASCII {
            if isCaseSensitiveVolume { return filename }
            let alreadyLower = filename.utf8.allSatisfy { $0 < 0x41 || $0 > 0x5A }
            return alreadyLower ? filename : filename.lowercased()
        }
        let nfc = filename.precomposedStringWithCanonicalMapping
        return isCaseSensitiveVolume ? nfc : nfc.lowercased()
    }

    // MARK: - FTS normalization & short-query tokenization (D2)

    /// NFC-normalizes text so canonically equivalent Unicode forms (`Cafe\u{0301}` vs `café`,
    /// `か\u{3099}` vs `が`, `豈` vs `豈`, `K` vs `K`) match identically to Swift `NoteSearch`.
    static func normalizeForTrigram(_ text: String) -> String {
        let isASCII = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            for b in buf where b >= 0x80 { return false }
            return true
        } ?? text.utf8.allSatisfy { $0 < 0x80 }
        if isASCII { return text }
        return text.precomposedStringWithCanonicalMapping
    }

    @inline(__always)
    private static func isAsciiTokenScalar(_ v: UInt32) -> Bool {
        if v >= 0x80 { return true }
        return (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x7A)
    }

    @inline(__always)
    private static func isAsciiTokenByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x7A)
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func appendHex(_ bytes: some Sequence<UInt8>, to out: inout [UInt8]) {
        for b in bytes {
            out.append(hexDigits[Int(b >> 4)])
            out.append(hexDigits[Int(b & 0x0F)])
        }
    }

    static func encodeShort1(_ c: Character) -> String {
        let s = String(c)
        if s.unicodeScalars.count == 1, let sc = s.unicodeScalars.first, isAsciiTokenScalar(sc.value) {
            return "u" + s
        }
        var out: [UInt8] = [0x70] // 'p'
        appendHex(s.utf8, to: &out)
        return String(decoding: out, as: UTF8.self)
    }

    static func encodeShort2(_ a: Character, _ b: Character) -> String {
        let sa = String(a)
        let sb = String(b)
        if sa.unicodeScalars.count == 1, sb.unicodeScalars.count == 1,
           let sca = sa.unicodeScalars.first, let scb = sb.unicodeScalars.first,
           isAsciiTokenScalar(sca.value), isAsciiTokenScalar(scb.value) {
            return "b" + sa + sb
        }
        var out: [UInt8] = [0x71] // 'q'
        appendHex(sa.utf8, to: &out)
        out.append(0x7A) // 'z'
        appendHex(sb.utf8, to: &out)
        return String(decoding: out, as: UTF8.self)
    }

    /// Cuts deduplicated 1- and 2-character tokens for `notes_short_fts` (Latin, CJK, punctuation,
    /// emoji). Pure ASCII without `\r` runs a zero-allocation bitset pass; Unicode / CRLF falls
    /// back to exact grapheme-cluster iteration after NFC + lowercasing.
    private func extractShortTokens(_ text: String) -> String {
        let fastResult: String?? = text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            for i in 0..<n {
                let b = buf[i]
                if b >= 0x80 || b == 0x0D { return nil }
            }
            if n == 0 { return "" }

            var seen1Lo: UInt64 = 0
            var seen1Hi: UInt64 = 0
            // Clear only touched words on exit via a tiny dirty list or reset the 256 words (2 KiB).
            for w in 0..<256 { ascii2Bitset[w] = 0 }

            var prev: UInt8 = 0
            var hasPrev = false
            for i in 0..<n {
                let raw = buf[i]
                let b = (raw >= 0x41 && raw <= 0x5A) ? (raw | 0x20) : raw
                if b < 64 {
                    seen1Lo |= (1 &<< UInt64(b))
                } else {
                    seen1Hi |= (1 &<< UInt64(b - 64))
                }
                if hasPrev {
                    let pair = (Int(prev) << 7) | Int(b)
                    ascii2Bitset[pair >> 6] |= (1 &<< UInt64(pair & 63))
                }
                prev = b
                hasPrev = true
            }

            asciiTokenBuf.removeAll(keepingCapacity: true)
            func emitSep() {
                if !asciiTokenBuf.isEmpty { asciiTokenBuf.append(0x20) }
            }

            // Emit 1-char tokens
            for half in 0..<2 {
                var bits = half == 0 ? seen1Lo : seen1Hi
                let base = half * 64
                while bits != 0 {
                    let tz = bits.trailingZeroBitCount
                    bits &= bits - 1
                    let b = UInt8(base + tz)
                    emitSep()
                    if Self.isAsciiTokenByte(b) {
                        asciiTokenBuf.append(0x75) // 'u'
                        asciiTokenBuf.append(b)
                    } else {
                        asciiTokenBuf.append(0x70) // 'p'
                        asciiTokenBuf.append(Self.hexDigits[Int(b >> 4)])
                        asciiTokenBuf.append(Self.hexDigits[Int(b & 0x0F)])
                    }
                }
            }

            // Emit 2-char tokens
            for w in 0..<256 {
                var bits = ascii2Bitset[w]
                if bits == 0 { continue }
                let wordBase = w << 6
                while bits != 0 {
                    let tz = bits.trailingZeroBitCount
                    bits &= bits - 1
                    let pair = wordBase + tz
                    let a = UInt8(pair >> 7)
                    let b = UInt8(pair & 0x7F)
                    emitSep()
                    if Self.isAsciiTokenByte(a) && Self.isAsciiTokenByte(b) {
                        asciiTokenBuf.append(0x62) // 'b'
                        asciiTokenBuf.append(a)
                        asciiTokenBuf.append(b)
                    } else {
                        asciiTokenBuf.append(0x71) // 'q'
                        asciiTokenBuf.append(Self.hexDigits[Int(a >> 4)])
                        asciiTokenBuf.append(Self.hexDigits[Int(a & 0x0F)])
                        asciiTokenBuf.append(0x7A) // 'z'
                        asciiTokenBuf.append(Self.hexDigits[Int(b >> 4)])
                        asciiTokenBuf.append(Self.hexDigits[Int(b & 0x0F)])
                    }
                }
            }

            return String(decoding: asciiTokenBuf, as: UTF8.self)
        }
        if let fastResult, let fast = fastResult { return fast }

        let lowered = Self.normalizeForTrigram(text).lowercased()
        var seen1 = Set<Character>()
        var seen2 = Set<String>()
        var tokens: [String] = []
        seen1.reserveCapacity(128)
        seen2.reserveCapacity(512)
        tokens.reserveCapacity(640)

        var prev: Character? = nil
        for ch in lowered {
            if seen1.insert(ch).inserted {
                tokens.append(Self.encodeShort1(ch))
            }
            if let p = prev {
                var pair = String(p)
                pair.append(ch)
                if seen2.insert(pair).inserted {
                    tokens.append(Self.encodeShort2(p, ch))
                }
            }
            prev = ch
        }
        return tokens.joined(separator: " ")
    }

    // MARK: - Layer 1: Pane's own writes (D3)

    /// Updates or inserts one note immediately after Pane writes/creates/loads it.
    ///
    /// When replacing an existing indexed body, splits FTS deletion and insertion across two
    /// transactions so `detail=none` + `secure-delete` (SQLite `[e1f939f473]`) and 128-191 B
    /// poslist updates (`[e86d303796]`) never combine delete+insert on the same token in one
    /// transaction, then truncates WAL so replaced bytes leave disk immediately (227).
    public func upsertFromWrite(
        filename: String,
        text: String,
        size: Int64,
        mtimeNs: Int64
    ) throws {
        guard let db else { throw IndexError.closed }
        let replaced = try upsertAvailableTwoTxn(db: db, filename: filename, text: text, size: size, mtimeNs: mtimeNs)
        if replaced { checkpointTruncate() }
    }

    /// Moves a note inside the index after Pane renames it.
    public func rename(
        from oldFilename: String,
        to newFilename: String,
        text: String,
        size: Int64,
        mtimeNs: Int64
    ) throws {
        guard let db else { throw IndexError.closed }
        let oldKey = canonicalKey(for: oldFilename)
        let newKey = canonicalKey(for: newFilename)
        var removedAny = false
        if oldKey != newKey, slotByCanonical[oldKey] != nil {
            try inTransaction(db) {
                try deleteByCanonicalLocked(oldKey)
            }
            removedAny = true
        }
        let replaced = try upsertAvailableTwoTxn(db: db, filename: newFilename, text: text, size: size, mtimeNs: mtimeNs)
        if removedAny || replaced { checkpointTruncate() }
    }

    /// Removes a note from the index and immediately flushes zeroed pages + truncates WAL so
    /// deleted text leaves `.sqlite` and `-wal` at delete time rather than at quit (227).
    public func forget(_ filename: String) throws {
        guard let db else { throw IndexError.closed }
        let key = canonicalKey(for: filename)
        guard slotByCanonical[key] != nil else { return }
        try inTransaction(db) {
            try deleteByCanonicalLocked(key)
        }
        checkpointTruncate()
    }

    // MARK: - Layer 2: Single-path FSEvents re-check (D3)

    /// Re-checks one path on disk without reading meaning into FSEvent flags, never materialising
    /// an evicted file.
    public func reconcilePath(
        _ filename: String,
        in vault: URL,
        availabilityOf: (URL) -> NoteAvailability = VaultIO.availability(of:)
    ) throws {
        guard let db else { throw IndexError.closed }
        let url = vault.appendingPathComponent(filename)
        let key = canonicalKey(for: filename)

        guard let meta = VaultIO.fileMetadata(of: url) else {
            if slotByCanonical[key] != nil {
                try inTransaction(db) {
                    try deleteByCanonicalLocked(key)
                }
                checkpointTruncate()
            }
            return
        }

        let availability = availabilityOf(url)
        if case .missing = availability {
            if slotByCanonical[key] != nil {
                try inTransaction(db) {
                    try deleteByCanonicalLocked(key)
                }
                checkpointTruncate()
            }
            return
        }

        if let slot = slotByCanonical[key] {
            let existing = entries[slot]
            if existing.indexed,
               existing.size == meta.size,
               existing.mtimeNs == meta.mtimeNs,
               existing.availability == availability {
                if existing.filename != meta.filename {
                    try inTransaction(db) {
                        try updateSpellingLocked(slot: slot, newFilename: meta.filename)
                    }
                }
                return
            }
        }

        switch availability {
        case .missing:
            if slotByCanonical[key] != nil {
                try inTransaction(db) { try deleteByCanonicalLocked(key) }
                checkpointTruncate()
            }
        case .available:
            guard let text = try? VaultIO.loadTextForIndexing(url) else { return }
            let replaced = try upsertAvailableTwoTxn(
                db: db, filename: meta.filename, text: text, size: meta.size, mtimeNs: meta.mtimeNs
            )
            if replaced { checkpointTruncate() }
        case .evicted:
            try inTransaction(db) {
                try upsertEvictedLocked(
                    filename: meta.filename,
                    size: meta.size,
                    mtimeNs: meta.mtimeNs,
                    availability: availability
                )
            }
        }
    }

    // MARK: - Layer 3: Cooperative background full reconcile (D3 + D5)

    /// Lists the vault directory via `opendir` + `fstatat` (~20 ms at 10k, zero file reads),
    /// drops notes removed while closed, updates case-only spelling changes, inserts listed-only
    /// rows for new files so ⌘P is immediately usable, and returns a batched work plan.
    public func beginReconcile(vault: URL) throws -> ReconcilePlan {
        guard let db else { throw IndexError.closed }
        let listed = try VaultIO.listNotesWithMetadata(in: vault)

        var seenKeys = Set<String>()
        seenKeys.reserveCapacity(listed.count)

        var priorityWork: [ReconcilePlan.WorkItem] = []
        var verifyWork: [ReconcilePlan.WorkItem] = []
        var spellingFixes: [(slot: Int, newFilename: String)] = []
        var newEntries: [VaultIO.FileMetadata] = []

        for meta in listed {
            let key = canonicalKey(for: meta.filename)
            guard seenKeys.insert(key).inserted else { continue }

            if let slot = slotByCanonical[key] {
                let existing = entries[slot]
                if existing.filename != meta.filename {
                    spellingFixes.append((slot, meta.filename))
                }
                if !existing.indexed || existing.size != meta.size || existing.mtimeNs != meta.mtimeNs {
                    priorityWork.append(ReconcilePlan.WorkItem(meta: meta, needsBodyRead: true))
                } else {
                    // Size and exact whole-nanosecond mtime match: still verify availability off-main
                    // so an offline iCloud evict or download is never missed (LAB 2026-12-07).
                    verifyWork.append(ReconcilePlan.WorkItem(meta: meta, needsBodyRead: false))
                }
            } else {
                newEntries.append(meta)
                priorityWork.append(ReconcilePlan.WorkItem(meta: meta, needsBodyRead: true))
            }
        }

        // Remove entries that no longer exist on disk (complete listing just succeeded — D3).
        let removedKeys = entries.compactMap { entry in
            seenKeys.contains(entry.canonicalKey) ? nil : entry.canonicalKey
        }

        if !removedKeys.isEmpty || !spellingFixes.isEmpty {
            try inTransaction(db) {
                for key in removedKeys {
                    try deleteByCanonicalLocked(key)
                }
                for fix in spellingFixes {
                    if let slot = slotByCanonical[canonicalKey(for: fix.newFilename)] {
                        try updateSpellingLocked(slot: slot, newFilename: fix.newFilename)
                    }
                }
            }
            if !removedKeys.isEmpty {
                checkpointTruncate()
            }
        }

        // Insert brand-new files as lightweight listed-only in-memory rows immediately (D5) so ⌘P
        // lists all N notes right away while bodies index in batches behind it.
        if !newEntries.isEmpty {
            sortedIDsByModified = nil
            for meta in newEntries {
                let key = canonicalKey(for: meta.filename)
                guard slotByCanonical[key] == nil else { continue }
                let fallbackTitle = NoteFilename.title(from: meta.filename) ?? ""
                let slot = entries.count
                entries.append(MetaEntry(
                    id: 0,
                    filename: meta.filename,
                    canonicalKey: key == meta.filename ? meta.filename : key,
                    size: meta.size,
                    mtimeNs: meta.mtimeNs,
                    availability: .available,
                    indexed: false,
                    title: fallbackTitle,
                    textFlags: [],
                    hasBody: false
                ))
                slotByCanonical[entries[slot].canonicalKey] = slot
            }
        }

        // Index newest notes first so the top of ⌘P gets real titles and previews in the first batch.
        priorityWork.sort {
            if $0.meta.mtimeNs != $1.meta.mtimeNs { return $0.meta.mtimeNs > $1.meta.mtimeNs }
            return $0.meta.filename > $1.meta.filename
        }

        return ReconcilePlan(
            pending: priorityWork + verifyWork,
            cursor: 0,
            writesInPass: 0,
            totalNotes: entries.count
        )
    }

    /// Processes up to `batchSize` items from `plan` in one transaction, never materialising
    /// evicted files. Runs FTS5 `optimize` + `incremental_vacuum` at the end of a large build.
    public func stepReconcile(
        _ plan: inout ReconcilePlan,
        vault: URL,
        batchSize: Int,
        availabilityOf: (URL) -> NoteAvailability = VaultIO.availability(of:)
    ) throws -> (done: Bool, indexed: Int, total: Int) {
        guard let db else { throw IndexError.closed }
        let limit = min(plan.pending.count, plan.cursor + max(1, batchSize))

        var inTxn = false
        var purgedAny = false
        func ensureTxn() throws {
            if !inTxn {
                try exec(db, "BEGIN;")
                inTxn = true
            }
        }
        func flushTxn() throws {
            if inTxn {
                try exec(db, "COMMIT;")
                inTxn = false
            }
        }

        do {
            while plan.cursor < limit {
                let item = plan.pending[plan.cursor]
                plan.cursor += 1
                let meta = item.meta
                let key = canonicalKey(for: meta.filename)
                let url = vault.appendingPathComponent(meta.filename)

                // Re-check current metadata if a Layer 1 write already indexed a newer version on disk.
                let avail = availabilityOf(url)
                if case .missing = avail {
                    if slotByCanonical[key] != nil {
                        try ensureTxn()
                        try deleteByCanonicalLocked(key)
                        plan.writesInPass += 1
                        purgedAny = true
                    }
                    continue
                }

                if let slot = slotByCanonical[key] {
                    let existing = entries[slot]
                    if existing.indexed,
                       existing.size == meta.size,
                       existing.mtimeNs == meta.mtimeNs,
                       existing.availability == avail {
                        continue
                    }
                    // If a Layer 1 write updated this note after `beginReconcile` listed the folder,
                    // re-stat to avoid overwriting the newer write with an older snapshot.
                    if existing.indexed, existing.mtimeNs > meta.mtimeNs {
                        if let freshMeta = VaultIO.fileMetadata(of: url),
                           existing.size == freshMeta.size,
                           existing.mtimeNs == freshMeta.mtimeNs,
                           existing.availability == avail {
                            continue
                        }
                    }
                }

                // Re-stat right before reading to capture exact size + whole-nanosecond mtime.
                let freshMeta = VaultIO.fileMetadata(of: url) ?? meta
                if case .available = avail,
                   let slot = slotByCanonical[key],
                   entries[slot].id > 0,
                   entries[slot].hasBody {
                    // Existing indexed row changed on disk: commit the batch first and run a
                    // two-transaction FTS delete + insert so delete and insert never share a txn (227).
                    guard let text = try? VaultIO.loadTextForIndexing(url) else { continue }
                    try flushTxn()
                    _ = try upsertAvailableTwoTxn(
                        db: db, filename: freshMeta.filename, text: text,
                        size: freshMeta.size, mtimeNs: freshMeta.mtimeNs
                    )
                    plan.writesInPass += 1
                    purgedAny = true
                } else {
                    try ensureTxn()
                    try applyDiskFileLocked(meta: freshMeta, availability: avail, vault: vault)
                    plan.writesInPass += 1
                }
            }

            try flushTxn()
        } catch {
            if inTxn { _ = try? exec(db, "ROLLBACK;") }
            throw error
        }

        let done = plan.cursor >= plan.pending.count
        if done && plan.writesInPass >= 200 {
            try optimizeFTS()
        } else if purgedAny {
            checkpointTruncate()
        }
        plan.totalNotes = entries.count
        return (done: done, indexed: indexedCount, total: entries.count)
    }

    /// Merges FTS5 segments, reclaims freed pages, and truncates the WAL after a bulk build (D2).
    public func optimizeFTS() throws {
        guard let db else { throw IndexError.closed }
        try exec(db, "INSERT INTO notes_fts(notes_fts) VALUES('optimize');")
        try exec(db, "INSERT INTO notes_short_fts(notes_short_fts) VALUES('optimize');")
        try exec(db, "PRAGMA incremental_vacuum;")
        _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
    }

    /// Runs a full blocking reconcile in one shot (convenience for `panekit-bench` and tests).
    public func reconcileAll(
        vault: URL,
        batchSize: Int = 250,
        availabilityOf: (URL) -> NoteAvailability = VaultIO.availability(of:)
    ) throws {
        var plan = try beginReconcile(vault: vault)
        while !plan.isComplete {
            _ = try stepReconcile(&plan, vault: vault, batchSize: batchSize, availabilityOf: availabilityOf)
        }
    }

    // MARK: - Search & Pagination (D2 + D6)

    public func beginQuery(
        query: String,
        generation: Int,
        state: AppState,
        current: String?,
        order: Settings.NoteOrder = .modified,
        pageSize: Int = NoteIndex.pageSize,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current,
        shouldCancel: () -> Bool = { false }
    ) -> NoteIndex.Page? {
        guard db != nil else { return nil }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let cap = max(1, pageSize)
        let fmt = NoteOrdering.FormatContext(now: now, calendar: calendar, locale: locale)

        if trimmed.isEmpty {
            frozen = nil
            let hasState = !state.notes.isEmpty
            let pinnedSet: Set<String> = hasState
                ? Set(state.notes.compactMap { $0.value.isPinned ? $0.key : nil })
                : []
            let hasPins = !pinnedSet.isEmpty

            let backing: FrozenBacking
            if order == .modified && indexedCount == entries.count {
                // Fast path for the default sort mode once all entries have persisted rowids:
                // reuse cached `[Int64]` ordering (zero sort, zero String ARC traffic on ⌘P open).
                let baseIDs: [Int64]
                if let cached = sortedIDsByModified {
                    baseIDs = cached
                } else {
                    var orderBuf: [(slot: Int, id: Int64, mtimeNs: Int64)] = []
                    orderBuf.reserveCapacity(entries.count)
                    for (idx, entry) in entries.enumerated() {
                        if (idx & 0x3FF) == 0, shouldCancel() { return nil }
                        orderBuf.append((idx, entry.id, entry.mtimeNs))
                    }
                    if shouldCancel() { return nil }
                    orderBuf.sort { a, b in
                        if a.mtimeNs != b.mtimeNs { return a.mtimeNs > b.mtimeNs }
                        return entries[a.slot].filename > entries[b.slot].filename
                    }
                    if shouldCancel() { return nil }
                    let computed = orderBuf.map(\.id)
                    sortedIDsByModified = computed
                    baseIDs = computed
                }
                if !hasPins {
                    backing = .ids(baseIDs, pinnedIDs: [])
                } else {
                    var pinnedIDs = Set<Int64>()
                    pinnedIDs.reserveCapacity(pinnedSet.count)
                    for name in pinnedSet {
                        if let slot = slotByCanonical[canonicalKey(for: name)] {
                            let entry = entries[slot]
                            if entry.filename == name && entry.id > 0 {
                                pinnedIDs.insert(entry.id)
                            }
                        }
                    }
                    if pinnedIDs.isEmpty {
                        backing = .ids(baseIDs, pinnedIDs: [])
                    } else {
                        var ordered: [Int64] = []
                        ordered.reserveCapacity(baseIDs.count)
                        for id in baseIDs where pinnedIDs.contains(id) { ordered.append(id) }
                        for id in baseIDs where !pinnedIDs.contains(id) { ordered.append(id) }
                        backing = .ids(ordered, pinnedIDs: pinnedIDs)
                    }
                }
            } else if order == .modified {
                var orderBuf: [(slot: Int, pinned: Bool, mtimeNs: Int64)] = []
                orderBuf.reserveCapacity(entries.count)
                for (idx, entry) in entries.enumerated() {
                    if (idx & 0x3FF) == 0, shouldCancel() { return nil }
                    let pinned = hasPins && pinnedSet.contains(entry.filename)
                    orderBuf.append((idx, pinned, entry.mtimeNs))
                }
                if shouldCancel() { return nil }
                orderBuf.sort { a, b in
                    if a.pinned != b.pinned { return a.pinned }
                    if a.mtimeNs != b.mtimeNs { return a.mtimeNs > b.mtimeNs }
                    return entries[a.slot].filename > entries[b.slot].filename
                }
                if shouldCancel() { return nil }
                backing = .items(orderBuf.map { item in
                    let entry = entries[item.slot]
                    return FrozenItem(
                        id: entry.id,
                        filename: entry.filename,
                        title: entry.title,
                        activity: entry.modified,
                        pinned: item.pinned
                    )
                })
            } else {
                var orderBuf: [(slot: Int, pinned: Bool, activity: Date)] = []
                orderBuf.reserveCapacity(entries.count)
                for (idx, entry) in entries.enumerated() {
                    if (idx & 0x3FF) == 0, shouldCancel() { return nil }
                    let noteState = hasState ? state.notes[entry.filename] : nil
                    let activity = NoteOrdering.activity(
                        order,
                        filename: entry.filename,
                        modified: entry.modified,
                        lastOpened: noteState?.lastOpened
                    )
                    orderBuf.append((idx, noteState?.isPinned ?? false, activity))
                }
                if shouldCancel() { return nil }
                orderBuf.sort { a, b in
                    if a.pinned != b.pinned { return a.pinned }
                    if a.activity != b.activity { return a.activity > b.activity }
                    return entries[a.slot].filename > entries[b.slot].filename
                }
                if shouldCancel() { return nil }
                backing = .items(orderBuf.map { item in
                    let entry = entries[item.slot]
                    return FrozenItem(
                        id: entry.id,
                        filename: entry.filename,
                        title: entry.title,
                        activity: item.activity,
                        pinned: item.pinned
                    )
                })
            }
            let banded = backing.count >= NoteOrdering.groupingThreshold
            let snapshot = FrozenQuery(
                generation: generation,
                query: query,
                backing: backing,
                banded: banded,
                totalNotes: entries.count,
                indexedNotes: indexedCount,
                current: current,
                formatContext: fmt
            )
            frozen = snapshot
            return sliceEmptyPage(from: snapshot, offset: 0, pageSize: cap)
        }

        // Non-empty query: clear frozen empty-query list.
        frozen = nil
        let prepared = NoteSearch.PreparedQuery(trimmed)

        // 1. Fuzzy title and filename matching in Swift over the lightweight in-memory title list.
        struct RankedHit {
            var slot: Int
            var score: Int
            var activity: Date
            var pinned: Bool
            var bodyRange: Range<String.Index>?
            var bodyText: String?
        }

        var titleHits: [RankedHit] = []
        var matchedIDs = Set<Int64>()
        for (slot, entry) in entries.enumerated() {
            if (slot & 0x3FF) == 0, shouldCancel() { return nil }
            let score: Int?
            if let t = NoteSearch.fuzzyScore(candidate: entry.title, prepared: prepared) {
                score = 1_000 + t
            } else if let n = NoteSearch.fuzzyScore(candidate: entry.filename, prepared: prepared) {
                score = 500 + n
            } else {
                score = nil
            }
            if let score {
                let noteState = state.note(entry.filename)
                let activity = NoteOrdering.activity(
                    order,
                    filename: entry.filename,
                    modified: entry.modified,
                    lastOpened: noteState.lastOpened
                )
                titleHits.append(RankedHit(
                    slot: slot,
                    score: score,
                    activity: activity,
                    pinned: noteState.isPinned,
                    bodyRange: nil,
                    bodyText: nil
                ))
                if entry.id > 0 { matchedIDs.insert(entry.id) }
            }
        }
        if shouldCancel() { return nil }

        // 2. Body candidates from SQLite FTS (no query ever reads every body — D2).
        let normQuery = Self.normalizeForTrigram(trimmed)
        let normLowerChars = Array(normQuery.lowercased())
        let isShortQuery = normLowerChars.count <= 2
        let rawBodyIDs: [Int64]
        if isShortQuery {
            let token: String
            if normLowerChars.count == 1 {
                token = Self.encodeShort1(normLowerChars[0])
            } else {
                token = Self.encodeShort2(normLowerChars[0], normLowerChars[1])
            }
            rawBodyIDs = searchShortFTS(token: token)
        } else {
            let quoted = "\"" + normQuery.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            rawBodyIDs = searchTrigramFTS(quotedQuery: quoted)
        }
        if shouldCancel() { return nil }

        // Filter out rows already matched by title or filename (which strictly outscore body hits).
        var bodySlots: [Int] = []
        bodySlots.reserveCapacity(rawBodyIDs.count)
        for id in rawBodyIDs {
            if matchedIDs.contains(id) { continue }
            guard let slot = slotByID[id] else { continue }
            bodySlots.append(slot)
        }

        // Determine if FTS5 trigram can have false positives for this query (e.g., leading `\n` or
        // trailing `\r` splitting CRLF, or non-ASCII/non-CJK scripts where SQLite case folding can
        // differ from Swift's). Short-query FTS is cut by Swift itself after NFC+lowercasing so it
        // has zero false positives.
        let needsVerify = !isShortQuery && Self.trigramNeedsVerification(trimmed)

        var finalHits: [RankedHit] = []
        var cachedPreviews: [Int64: String] = [:]
        let totalMatches: Int

        if bodySlots.isEmpty {
            titleHits.sort { a, b in
                if a.score != b.score { return a.score > b.score }
                if a.activity != b.activity { return a.activity > b.activity }
                return entries[a.slot].filename > entries[b.slot].filename
            }
            totalMatches = titleHits.count
            finalHits = Array(titleHits.prefix(cap))
        } else if bodySlots.count <= Self.exactBodyScoreThreshold || needsVerify {
            // Selective query (<= 256 body candidates) or rare edge-case verification:
            // fetch candidate bodies + previews in one batched SQL query and score with `NoteSearch`.
            let fetched = fetchBodiesAndPreviews(forSlots: bodySlots)
            cachedPreviews = fetched.previews
            var verifiedBodyHits: [RankedHit] = []
            verifiedBodyHits.reserveCapacity(bodySlots.count)
            for slot in bodySlots {
                if shouldCancel() { return nil }
                let entry = entries[slot]
                guard let body = fetched.bodies[entry.id],
                      let hit = NoteSearch.bodyMatch(in: body, query: prepared, flags: entry.textFlags)
                else { continue }
                let noteState = state.note(entry.filename)
                let activity = NoteOrdering.activity(
                    order,
                    filename: entry.filename,
                    modified: entry.modified,
                    lastOpened: noteState.lastOpened
                )
                verifiedBodyHits.append(RankedHit(
                    slot: slot,
                    score: hit.score,
                    activity: activity,
                    pinned: noteState.isPinned,
                    bodyRange: hit.range,
                    bodyText: body
                ))
            }
            var combined = titleHits
            combined.append(contentsOf: verifiedBodyHits)
            combined.sort { a, b in
                if a.score != b.score { return a.score > b.score }
                if a.activity != b.activity { return a.activity > b.activity }
                return entries[a.slot].filename > entries[b.slot].filename
            }
            totalMatches = combined.count
            finalHits = Array(combined.prefix(cap))
        } else {
            // High-cardinality match (> 256 body hits, e.g., a word in all 10,000 notes):
            // never read every body (D2). Title/filename hits always rank ahead of body hits;
            // select only the top `remaining` body rows by recency (partial top-K, never sorting
            // all N candidates) and fetch bodies + previews in one batched SQL query.
            totalMatches = titleHits.count + bodySlots.count
            titleHits.sort { a, b in
                if a.score != b.score { return a.score > b.score }
                if a.activity != b.activity { return a.activity > b.activity }
                return entries[a.slot].filename > entries[b.slot].filename
            }
            finalHits = Array(titleHits.prefix(cap))
            let remaining = cap - finalHits.count
            if remaining > 0 {
                let chosenSlots: [(slot: Int, activity: Date)] = selectTopBodySlots(
                    bodySlots, limit: remaining, order: order, state: state, shouldCancel: shouldCancel
                )
                if shouldCancel() { return nil }
                let fetched = fetchBodiesAndPreviews(forSlots: chosenSlots.map(\.slot))
                cachedPreviews = fetched.previews
                for item in chosenSlots {
                    let entry = entries[item.slot]
                    let body = fetched.bodies[entry.id]
                    let hit = body.flatMap { NoteSearch.bodyMatch(in: $0, query: prepared, flags: entry.textFlags) }
                    finalHits.append(RankedHit(
                        slot: item.slot,
                        score: hit?.score ?? 100,
                        activity: item.activity,
                        pinned: state.note(entry.filename).isPinned,
                        bodyRange: hit?.range,
                        bodyText: body
                    ))
                }
            }
        }

        if shouldCancel() { return nil }

        // Fetch any missing previews (title hits) in one batched query (matching `NoteIndex` field-for-field).
        let missingPreviewIDs = finalHits.compactMap { item -> Int64? in
            let id = entries[item.slot].id
            guard id > 0, cachedPreviews[id] == nil else { return nil }
            return id
        }
        if !missingPreviewIDs.isEmpty {
            for (id, preview) in fetchPreviews(forIDs: missingPreviewIDs) {
                cachedPreviews[id] = preview
            }
        }

        let rows: [SwitcherRow] = finalHits.map { item in
            let entry = entries[item.slot]
            let match: SwitcherRow.Match? = item.bodyRange.flatMap { range in
                item.bodyText.map { NoteSearch.snippet(in: $0, range: range) }
            }
            return SwitcherRow(
                filename: entry.filename,
                title: entry.title,
                time: fmt.relativeTime(item.activity),
                preview: cachedPreviews[entry.id] ?? "",
                band: nil,
                pinned: item.pinned ? true : nil,
                current: entry.filename == current ? true : nil,
                match: match,
                titleHits: match == nil ? NoteSearch.titleHits(in: entry.title, query: trimmed) : nil
            )
        }

        return NoteIndex.Page(
            generation: generation,
            query: query,
            rows: rows,
            totalMatches: totalMatches,
            totalNotes: entries.count,
            indexedNotes: indexedCount,
            offset: 0,
            hasMore: false
        )
    }

    public func nextPage(
        generation: Int,
        offset: Int,
        pageSize: Int = NoteIndex.pageSize
    ) -> NoteIndex.Page? {
        guard let snapshot = frozen, snapshot.generation == generation else { return nil }
        return sliceEmptyPage(from: snapshot, offset: max(0, offset), pageSize: max(1, pageSize))
    }

    private func sliceEmptyPage(from snapshot: FrozenQuery, offset: Int, pageSize: Int) -> NoteIndex.Page {
        let count = snapshot.backing.count
        guard offset < count else {
            return NoteIndex.Page(
                generation: snapshot.generation,
                query: snapshot.query,
                rows: [],
                totalMatches: count,
                totalNotes: snapshot.totalNotes,
                indexedNotes: snapshot.indexedNotes,
                offset: offset,
                hasMore: false
            )
        }
        let end = min(count, offset + pageSize)
        let fmt = snapshot.formatContext
        let rows: [SwitcherRow]
        switch snapshot.backing {
        case .ids(let ids, let pinnedIDs):
            let slice = ids[offset..<end]
            let previews = fetchPreviews(forIDs: Array(slice))
            var out: [SwitcherRow] = []
            out.reserveCapacity(slice.count)
            for id in slice {
                guard let slot = slotByID[id] else { continue }
                let entry = entries[slot]
                let activity = entry.modified
                let pinned = pinnedIDs.contains(id)
                let band: String? = snapshot.banded
                    ? fmt.label(for: fmt.band(modified: activity, isPinned: pinned))
                    : nil
                out.append(SwitcherRow(
                    filename: entry.filename,
                    title: entry.title,
                    time: fmt.relativeTime(activity),
                    preview: previews[id] ?? "",
                    band: band,
                    pinned: pinned ? true : nil,
                    current: entry.filename == snapshot.current ? true : nil,
                    match: nil
                ))
            }
            rows = out

        case .items(let items):
            let slice = items[offset..<end]
            let previews = fetchPreviews(forIDs: slice.map(\.id))
            rows = slice.map { item in
                let band: String? = snapshot.banded
                    ? fmt.label(for: fmt.band(modified: item.activity, isPinned: item.pinned))
                    : nil
                return SwitcherRow(
                    filename: item.filename,
                    title: item.title,
                    time: fmt.relativeTime(item.activity),
                    preview: previews[item.id] ?? "",
                    band: band,
                    pinned: item.pinned ? true : nil,
                    current: item.filename == snapshot.current ? true : nil,
                    match: nil
                )
            }
        }
        return NoteIndex.Page(
            generation: snapshot.generation,
            query: snapshot.query,
            rows: rows,
            totalMatches: count,
            totalNotes: snapshot.totalNotes,
            indexedNotes: snapshot.indexedNotes,
            offset: offset,
            hasMore: end < count
        )
    }

    /// True only when FTS5's trigram tokenizer can return a false positive relative to Swift's
    /// grapheme-cluster case-insensitive `NoteSearch.bodyMatch` (leading `\n` or trailing `\r`
    /// splitting CRLF, or non-ASCII/non-CJK scripts with special case folding).
    private static func trigramNeedsVerification(_ trimmed: String) -> Bool {
        if trimmed.contains("\n") || trimmed.contains("\r") { return true }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v < 0x80 { continue }
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) { continue }
            // Non-ASCII, non-CJK (accented Latin, Greek, Turkish, combining marks, etc.):
            // verify candidates so differential parity holds 100%.
            return true
        }
        return false
    }

    // MARK: - Internal DB mutations (caller holds transaction)

    private func applyDiskFileLocked(
        meta: VaultIO.FileMetadata,
        availability: NoteAvailability,
        vault: URL
    ) throws {
        let url = vault.appendingPathComponent(meta.filename)
        switch availability {
        case .missing:
            try deleteByCanonicalLocked(canonicalKey(for: meta.filename))

        case .available:
            guard let text = try? VaultIO.loadTextForIndexing(url) else { return }
            try upsertAvailableLocked(
                filename: meta.filename,
                text: text,
                size: meta.size,
                mtimeNs: meta.mtimeNs
            )

        case .evicted:
            try upsertEvictedLocked(
                filename: meta.filename,
                size: meta.size,
                mtimeNs: meta.mtimeNs,
                availability: availability
            )
        }
    }

    /// Updates or inserts an available note, splitting FTS deletion and FTS insertion into two
    /// separate transactions whenever replacing an existing indexed body (avoids SQLite FTS5
    /// `secure-delete` same-transaction bugs `[e1f939f473]` and `[e86d303796]`). Returns `true`
    /// if an existing body was replaced.
    private func upsertAvailableTwoTxn(
        db: OpaquePointer,
        filename: String,
        text: String,
        size: Int64,
        mtimeNs: Int64
    ) throws -> Bool {
        let key = canonicalKey(for: filename)
        var replaced = false
        if let slot = slotByCanonical[key], entries[slot].id > 0, entries[slot].hasBody {
            let existing = entries[slot]
            let rowID = existing.id
            let oldBody = selectSingleText(stmtSelectBody, id: rowID)
            if corrupted { throw IndexError.corrupt(SQLITE_CORRUPT, "corrupt body read") }
            // Opening an unchanged note needs no FTS rewrite (231). A matching timestamp
            // can hide an edit, and Swift String equality can hide a change of spelling.
            if existing.indexed, existing.availability == .available,
               existing.size == size, existing.mtimeNs == mtimeNs,
               existing.filename.utf8.elementsEqual(filename.utf8),
               let oldBody, oldBody.utf8.elementsEqual(text.utf8) {
                return false
            }
            try inTransaction(db) {
                if let oldBody {
                    try deleteFTSLocked(rowID: rowID, oldBody: oldBody)
                }
                if let stmt = stmtClearBodyForUpdate {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_int64(stmt, 1, rowID)
                    try stepDone(stmt)
                }
            }
            if entries[slot].indexed { indexedCount -= 1 }
            entries[slot].indexed = false
            entries[slot].hasBody = false
            replaced = true
        }
        try inTransaction(db) {
            try upsertAvailableLocked(filename: filename, text: text, size: size, mtimeNs: mtimeNs)
        }
        return replaced
    }

    private func upsertAvailableLocked(
        filename: String,
        text: String,
        size: Int64,
        mtimeNs: Int64
    ) throws {
        sortedIDsByModified = nil
        let key = canonicalKey(for: filename)
        let summary = MarkdownDocument.summary(of: text)
        let flags = NoteSearch.TextFlags.scan(text)
        let normBody = Self.normalizeForTrigram(text)
        let shortTokens = extractShortTokens(text)

        if let slot = slotByCanonical[key], entries[slot].id > 0 {
            let existing = entries[slot]
            let rowID = existing.id

            // Delete old FTS entries if still present (callers replacing an existing body normally
            // clear them in a prior transaction via `upsertAvailableTwoTxn`).
            if existing.hasBody {
                let oldBody = selectSingleText(stmtSelectBody, id: rowID)
                if corrupted { throw IndexError.corrupt(SQLITE_CORRUPT, "corrupt body read") }
                if let oldBody {
                    try deleteFTSLocked(rowID: rowID, oldBody: oldBody)
                }
            }

            try bindAndStepUpdateNote(
                id: rowID,
                filename: filename,
                size: size,
                mtimeNs: mtimeNs,
                availabilityCode: 0,
                indexed: 1,
                title: summary.title,
                preview: summary.preview,
                body: text,
                textFlags: Int32(flags.rawValue)
            )
            try insertFTSLocked(rowID: rowID, normBody: normBody, shortTokens: shortTokens)

            if !existing.indexed { indexedCount += 1 }
            entries[slot].filename = filename
            entries[slot].size = size
            entries[slot].mtimeNs = mtimeNs
            entries[slot].availability = .available
            entries[slot].indexed = true
            entries[slot].title = summary.title
            entries[slot].textFlags = flags
            entries[slot].hasBody = true
        } else {
            let rowID = try bindAndStepInsertNote(
                filename: filename,
                canonicalKey: key,
                size: size,
                mtimeNs: mtimeNs,
                availabilityCode: 0,
                indexed: 1,
                title: summary.title,
                preview: summary.preview,
                body: text,
                textFlags: Int32(flags.rawValue)
            )
            try insertFTSLocked(rowID: rowID, normBody: normBody, shortTokens: shortTokens)

            if let existingSlot = slotByCanonical[key] {
                // Upgrade a listed-only in-memory placeholder (`id == 0`) to a persisted row.
                if !entries[existingSlot].indexed { indexedCount += 1 }
                entries[existingSlot].id = rowID
                entries[existingSlot].filename = filename
                entries[existingSlot].size = size
                entries[existingSlot].mtimeNs = mtimeNs
                entries[existingSlot].availability = .available
                entries[existingSlot].indexed = true
                entries[existingSlot].title = summary.title
                entries[existingSlot].textFlags = flags
                entries[existingSlot].hasBody = true
                slotByID[rowID] = existingSlot
            } else {
                let slot = entries.count
                entries.append(MetaEntry(
                    id: rowID,
                    filename: filename,
                    canonicalKey: key == filename ? filename : key,
                    size: size,
                    mtimeNs: mtimeNs,
                    availability: .available,
                    indexed: true,
                    title: summary.title,
                    textFlags: flags,
                    hasBody: true
                ))
                slotByCanonical[entries[slot].canonicalKey] = slot
                slotByID[rowID] = slot
                indexedCount += 1
            }
        }
    }

    private func upsertEvictedLocked(
        filename: String,
        size: Int64,
        mtimeNs: Int64,
        availability: NoteAvailability
    ) throws {
        sortedIDsByModified = nil
        let key = canonicalKey(for: filename)
        if let slot = slotByCanonical[key], entries[slot].id > 0 {
            let existing = entries[slot]
            // Previously read note evicted by iCloud: keep its cached title, preview, body, and FTS
            // entries so it stays searchable rather than silently dropping out (decision 13).
            try bindAndStepUpdateMetaOnly(
                id: existing.id,
                filename: filename,
                size: size,
                mtimeNs: mtimeNs,
                availabilityCode: 1,
                indexed: 1
            )
            if !existing.indexed { indexedCount += 1 }
            entries[slot].filename = filename
            entries[slot].size = size
            entries[slot].mtimeNs = mtimeNs
            entries[slot].availability = availability
            entries[slot].indexed = true
            return
        }

        // Never-read evicted note: title falls back to filename, no body, never materialised.
        let fallbackTitle = NoteFilename.title(from: filename) ?? ""
        let rowID = try bindAndStepInsertNote(
            filename: filename,
            canonicalKey: key,
            size: size,
            mtimeNs: mtimeNs,
            availabilityCode: 1,
            indexed: 1,
            title: fallbackTitle,
            preview: "",
            body: nil,
            textFlags: 0
        )

        if let existingSlot = slotByCanonical[key] {
            if !entries[existingSlot].indexed { indexedCount += 1 }
            entries[existingSlot].id = rowID
            entries[existingSlot].filename = filename
            entries[existingSlot].size = size
            entries[existingSlot].mtimeNs = mtimeNs
            entries[existingSlot].availability = availability
            entries[existingSlot].indexed = true
            entries[existingSlot].title = fallbackTitle
            entries[existingSlot].textFlags = []
            entries[existingSlot].hasBody = false
            slotByID[rowID] = existingSlot
        } else {
            let slot = entries.count
            entries.append(MetaEntry(
                id: rowID,
                filename: filename,
                canonicalKey: key == filename ? filename : key,
                size: size,
                mtimeNs: mtimeNs,
                availability: availability,
                indexed: true,
                title: fallbackTitle,
                textFlags: [],
                hasBody: false
            ))
            slotByCanonical[entries[slot].canonicalKey] = slot
            slotByID[rowID] = slot
            indexedCount += 1
        }
    }

    private func updateSpellingLocked(slot: Int, newFilename: String) throws {
        sortedIDsByModified = nil
        let entry = entries[slot]
        if entry.id > 0, let stmt = stmtUpdateFilename {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            bindText(stmt, 1, newFilename)
            sqlite3_bind_int64(stmt, 2, entry.id)
            try stepDone(stmt)
        }
        entries[slot].filename = newFilename
    }

    private func deleteByCanonicalLocked(_ key: String) throws {
        guard let slot = slotByCanonical[key] else { return }
        sortedIDsByModified = nil
        let removed = entries[slot]

        if removed.id > 0 {
            if removed.hasBody {
                let oldBody = selectSingleText(stmtSelectBody, id: removed.id)
                if corrupted { throw IndexError.corrupt(SQLITE_CORRUPT, "corrupt body read") }
                if let oldBody {
                    try deleteFTSLocked(rowID: removed.id, oldBody: oldBody)
                }
            }
            if let stmt = stmtDeleteNote {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, removed.id)
                try stepDone(stmt)
            }
            slotByID.removeValue(forKey: removed.id)
        }

        if removed.indexed { indexedCount -= 1 }
        slotByCanonical.removeValue(forKey: key)

        // Swap-remove in O(1) from contiguous metadata array.
        let lastIndex = entries.count - 1
        if slot != lastIndex {
            let moved = entries[lastIndex]
            entries[slot] = moved
            slotByCanonical[moved.canonicalKey] = slot
            if moved.id > 0 { slotByID[moved.id] = slot }
        }
        entries.removeLast()
    }

    private func insertFTSLocked(rowID: Int64, normBody: String, shortTokens: String) throws {
        if let stmt = stmtInsertFts {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_int64(stmt, 1, rowID)
            bindText(stmt, 2, normBody)
            try stepDone(stmt)
        }
        if !shortTokens.isEmpty, let stmt = stmtInsertShort {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_int64(stmt, 1, rowID)
            bindText(stmt, 2, shortTokens)
            try stepDone(stmt)
        }
    }

    private func deleteFTSLocked(rowID: Int64, oldBody: String) throws {
        let normOld = Self.normalizeForTrigram(oldBody)
        let shortOld = extractShortTokens(oldBody)
        if let stmt = stmtDeleteFts {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_int64(stmt, 1, rowID)
            bindText(stmt, 2, normOld)
            try stepDone(stmt)
        }
        if !shortOld.isEmpty, let stmt = stmtDeleteShort {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_int64(stmt, 1, rowID)
            bindText(stmt, 2, shortOld)
            try stepDone(stmt)
        }
    }

    /// Selects the top `limit` body-hit slots in O(N log K) without sorting all N candidates.
    private func selectTopBodySlots(
        _ bodySlots: [Int],
        limit: Int,
        order: Settings.NoteOrder,
        state: AppState,
        shouldCancel: () -> Bool
    ) -> [(slot: Int, activity: Date)] {
        guard limit > 0 else { return [] }
        // Min-heap of size `limit`: root is the weakest kept candidate so most items are rejected
        // in O(1) against heap[0].
        if order == .modified {
            struct Item {
                var slot: Int
                var mtimeNs: Int64
            }
            @inline(__always)
            func isBetter(_ a: Item, than b: Item) -> Bool {
                if a.mtimeNs != b.mtimeNs { return a.mtimeNs > b.mtimeNs }
                return entries[a.slot].filename > entries[b.slot].filename
            }
            var heap: [Item] = []
            heap.reserveCapacity(limit)

            func siftUp(_ start: Int) {
                var idx = start
                while idx > 0 {
                    let parent = (idx - 1) >> 1
                    if isBetter(heap[parent], than: heap[idx]) {
                        heap.swapAt(idx, parent)
                        idx = parent
                    } else {
                        break
                    }
                }
            }
            func siftDown(_ start: Int) {
                var idx = start
                let n = heap.count
                while true {
                    let left = (idx << 1) + 1
                    if left >= n { break }
                    let right = left + 1
                    var worst = left
                    if right < n && isBetter(heap[left], than: heap[right]) {
                        worst = right
                    }
                    if isBetter(heap[idx], than: heap[worst]) {
                        heap.swapAt(idx, worst)
                        idx = worst
                    } else {
                        break
                    }
                }
            }

            for (i, slot) in bodySlots.enumerated() {
                if (i & 0x3FF) == 0, shouldCancel() { return [] }
                let cand = Item(slot: slot, mtimeNs: entries[slot].mtimeNs)
                if heap.count < limit {
                    heap.append(cand)
                    siftUp(heap.count - 1)
                } else if isBetter(cand, than: heap[0]) {
                    heap[0] = cand
                    siftDown(0)
                }
            }
            heap.sort { isBetter($0, than: $1) }
            return heap.map { ($0.slot, entries[$0.slot].modified) }
        }

        struct GeneralItem {
            var slot: Int
            var activity: Date
        }
        @inline(__always)
        func isBetter(_ a: GeneralItem, than b: GeneralItem) -> Bool {
            if a.activity != b.activity { return a.activity > b.activity }
            return entries[a.slot].filename > entries[b.slot].filename
        }
        let hasState = !state.notes.isEmpty
        var heap: [GeneralItem] = []
        heap.reserveCapacity(limit)

        func siftUp(_ start: Int) {
            var idx = start
            while idx > 0 {
                let parent = (idx - 1) >> 1
                if isBetter(heap[parent], than: heap[idx]) {
                    heap.swapAt(idx, parent)
                    idx = parent
                } else {
                    break
                }
            }
        }
        func siftDown(_ start: Int) {
            var idx = start
            let n = heap.count
            while true {
                let left = (idx << 1) + 1
                if left >= n { break }
                let right = left + 1
                var worst = left
                if right < n && isBetter(heap[left], than: heap[right]) {
                    worst = right
                }
                if isBetter(heap[idx], than: heap[worst]) {
                    heap.swapAt(idx, worst)
                    idx = worst
                } else {
                    break
                }
            }
        }

        for (i, slot) in bodySlots.enumerated() {
            if (i & 0x3FF) == 0, shouldCancel() { return [] }
            let entry = entries[slot]
            let lastOpened = hasState ? state.notes[entry.filename]?.lastOpened : nil
            let activity = NoteOrdering.activity(
                order, filename: entry.filename, modified: entry.modified, lastOpened: lastOpened
            )
            let cand = GeneralItem(slot: slot, activity: activity)
            if heap.count < limit {
                heap.append(cand)
                siftUp(heap.count - 1)
            } else if isBetter(cand, than: heap[0]) {
                heap[0] = cand
                siftDown(0)
            }
        }
        heap.sort { isBetter($0, than: $1) }
        return heap.map { ($0.slot, $0.activity) }
    }

    // MARK: - SQLite read queries

    private func searchTrigramFTS(quotedQuery: String) -> [Int64] {
        guard let stmt = stmtSearchTrigram else { return [] }
        defer { sqlite3_reset(stmt) }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        bindText(stmt, 1, quotedQuery)
        var ids: [Int64] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                ids.append(sqlite3_column_int64(stmt, 0))
            } else {
                if rc != SQLITE_DONE, Self.isCorruptionError(rc) { corrupted = true }
                break
            }
        }
        return ids
    }

    private func searchShortFTS(token: String) -> [Int64] {
        guard let stmt = stmtSearchShort else { return [] }
        defer { sqlite3_reset(stmt) }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        bindText(stmt, 1, "\"\(token)\"")
        var ids: [Int64] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                ids.append(sqlite3_column_int64(stmt, 0))
            } else {
                if rc != SQLITE_DONE, Self.isCorruptionError(rc) { corrupted = true }
                break
            }
        }
        return ids
    }

    private func fetchBodiesAndPreviews(forSlots slots: [Int]) -> (bodies: [Int64: String], previews: [Int64: String]) {
        guard let db, !slots.isEmpty else { return ([:], [:]) }
        var ids: [Int64] = []
        ids.reserveCapacity(slots.count)
        for slot in slots {
            let id = entries[slot].id
            if id > 0 { ids.append(id) }
        }
        guard !ids.isEmpty else { return ([:], [:]) }
        ids.sort()

        var bodies: [Int64: String] = [:]
        var previews: [Int64: String] = [:]
        bodies.reserveCapacity(ids.count)
        previews.reserveCapacity(ids.count)

        for start in stride(from: 0, to: ids.count, by: 500) {
            let end = min(start + 500, ids.count)
            let idList = ids[start..<end].map(String.init).joined(separator: ",")
            let sql = "SELECT id, preview, body FROM notes WHERE id IN (\(idList))"
            var stmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard prepRC == SQLITE_OK, let stmt else {
                if Self.isCorruptionError(prepRC) { corrupted = true }
                continue
            }
            defer { sqlite3_finalize(stmt) }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    let id = sqlite3_column_int64(stmt, 0)
                    if sqlite3_column_type(stmt, 1) != SQLITE_NULL {
                        previews[id] = columnText(stmt, 1)
                    }
                    if sqlite3_column_type(stmt, 2) != SQLITE_NULL {
                        bodies[id] = columnText(stmt, 2)
                    }
                } else {
                    if rc != SQLITE_DONE, Self.isCorruptionError(rc) { corrupted = true }
                    break
                }
            }
        }
        return (bodies, previews)
    }

    private func fetchPreviews(forIDs rawIDs: [Int64]) -> [Int64: String] {
        guard let db, !rawIDs.isEmpty else { return [:] }
        var ids = rawIDs.filter { $0 > 0 }
        guard !ids.isEmpty else { return [:] }
        ids.sort()

        var out: [Int64: String] = [:]
        out.reserveCapacity(ids.count)

        for start in stride(from: 0, to: ids.count, by: 500) {
            let end = min(start + 500, ids.count)
            let idList = ids[start..<end].map(String.init).joined(separator: ",")
            let sql = "SELECT id, preview FROM notes WHERE id IN (\(idList))"
            var stmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard prepRC == SQLITE_OK, let stmt else {
                if Self.isCorruptionError(prepRC) { corrupted = true }
                continue
            }
            defer { sqlite3_finalize(stmt) }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    let id = sqlite3_column_int64(stmt, 0)
                    if sqlite3_column_type(stmt, 1) != SQLITE_NULL {
                        out[id] = columnText(stmt, 1)
                    }
                } else {
                    if rc != SQLITE_DONE, Self.isCorruptionError(rc) { corrupted = true }
                    break
                }
            }
        }
        return out
    }

    // MARK: - Low-level SQLite helpers

    private func bindAndStepInsertNote(
        filename: String,
        canonicalKey: String,
        size: Int64,
        mtimeNs: Int64,
        availabilityCode: Int32,
        indexed: Int32,
        title: String,
        preview: String,
        body: String?,
        textFlags: Int32
    ) throws -> Int64 {
        guard let db, let stmt = stmtInsertNote else { throw IndexError.closed }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        bindText(stmt, 1, filename)
        bindText(stmt, 2, canonicalKey)
        sqlite3_bind_int64(stmt, 3, size)
        sqlite3_bind_int64(stmt, 4, mtimeNs)
        sqlite3_bind_int(stmt, 5, availabilityCode)
        sqlite3_bind_int(stmt, 6, indexed)
        bindText(stmt, 7, title)
        bindText(stmt, 8, preview)
        if let body {
            bindText(stmt, 9, body)
        } else {
            sqlite3_bind_null(stmt, 9)
        }
        sqlite3_bind_int(stmt, 10, textFlags)
        try stepDone(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    private func bindAndStepUpdateNote(
        id: Int64,
        filename: String,
        size: Int64,
        mtimeNs: Int64,
        availabilityCode: Int32,
        indexed: Int32,
        title: String,
        preview: String,
        body: String?,
        textFlags: Int32
    ) throws {
        guard let stmt = stmtUpdateNote else { throw IndexError.closed }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        bindText(stmt, 1, filename)
        sqlite3_bind_int64(stmt, 2, size)
        sqlite3_bind_int64(stmt, 3, mtimeNs)
        sqlite3_bind_int(stmt, 4, availabilityCode)
        sqlite3_bind_int(stmt, 5, indexed)
        bindText(stmt, 6, title)
        bindText(stmt, 7, preview)
        if let body {
            bindText(stmt, 8, body)
        } else {
            sqlite3_bind_null(stmt, 8)
        }
        sqlite3_bind_int(stmt, 9, textFlags)
        sqlite3_bind_int64(stmt, 10, id)
        try stepDone(stmt)
    }

    private func bindAndStepUpdateMetaOnly(
        id: Int64,
        filename: String,
        size: Int64,
        mtimeNs: Int64,
        availabilityCode: Int32,
        indexed: Int32
    ) throws {
        guard let stmt = stmtUpdateMetaOnly else { throw IndexError.closed }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        bindText(stmt, 1, filename)
        sqlite3_bind_int64(stmt, 2, size)
        sqlite3_bind_int64(stmt, 3, mtimeNs)
        sqlite3_bind_int(stmt, 4, availabilityCode)
        sqlite3_bind_int(stmt, 5, indexed)
        sqlite3_bind_int64(stmt, 6, id)
        try stepDone(stmt)
    }

    private func selectSingleText(_ stmt: OpaquePointer?, id: Int64) -> String? {
        guard let stmt else { return nil }
        defer { sqlite3_reset(stmt) }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        sqlite3_bind_int64(stmt, 1, id)
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_ROW {
            if rc != SQLITE_DONE, Self.isCorruptionError(rc) { corrupted = true }
            return nil
        }
        guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return columnText(stmt, 0)
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        var copy = value
        copy.withUTF8 { buf in
            // Pass explicit UTF-8 byte length so embedded NUL bytes never truncate indexed text
            // (and pass a non-nil empty C string for zero-length strings so SQLite binds TEXT `""`
            // rather than SQL NULL).
            if buf.isEmpty {
                _ = sqlite3_bind_text(stmt, idx, "", 0, Self.sqliteTransient)
            } else if let base = buf.baseAddress {
                let ptr = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
                _ = sqlite3_bind_text(stmt, idx, ptr, Int32(buf.count), Self.sqliteTransient)
            }
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
        let len = Int(sqlite3_column_bytes(stmt, idx))
        if len == 0 { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    private func prepare(_ handle: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            let msg = String(cString: sqlite3_errmsg(handle))
            if Self.isCorruptionError(rc) {
                corrupted = true
                throw IndexError.corrupt(rc, msg)
            }
            throw IndexError.sqlFailed(rc, msg)
        }
        return stmt
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            if Self.isCorruptionError(rc) {
                corrupted = true
                throw IndexError.corrupt(rc, msg)
            }
            throw IndexError.sqlFailed(rc, msg)
        }
    }

    private func exec(_ handle: OpaquePointer, _ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "rc=\(rc)"
            if let err { sqlite3_free(err) }
            if Self.isCorruptionError(rc) {
                corrupted = true
                throw IndexError.corrupt(rc, msg)
            }
            throw IndexError.sqlFailed(rc, msg)
        }
    }

    private func inTransaction(_ handle: OpaquePointer, _ body: () throws -> Void) throws {
        try exec(handle, "BEGIN;")
        do {
            try body()
            try exec(handle, "COMMIT;")
        } catch {
            _ = try? exec(handle, "ROLLBACK;")
            throw error
        }
    }

    private func queryInt32(_ handle: OpaquePointer, _ sql: String) -> Int32? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int(stmt, 0)
    }

    private func queryString(_ handle: OpaquePointer, _ sql: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnText(stmt, 0)
    }
}
