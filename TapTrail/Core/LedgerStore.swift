import Foundation
import SQLite3

struct LedgerStore: Sendable {
    let url: URL
    private static let applicationID: Int64 = 1_414_817_108
    private static let schemaVersion: Int64 = 5
    private static let legacyColumns = "id, date, card, merchant, amount, currency, location, transit, zero_confirmed, source, duplicate_review"
    private static let columns = "\(legacyColumns), category, tap_kind, automatic_tap"

    static func local() throws -> LedgerStore {
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("TapTrail", isDirectory: true)
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]
        #else
        let attributes: [FileAttributeKey: Any]? = nil
        #endif
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        return LedgerStore(url: directory.appendingPathComponent("Ledger.sqlite"))
    }

    func entries() throws -> [LedgerEntry] {
        try readEntries(from: open())
    }

    func merchantCategories() throws -> [String: LedgerEntry.Category] {
        try readMerchantCategories(from: open())
    }

    /// Returns the inserted row, or the existing row when a shortcut retries the same request.
    func capture(_ entry: LedgerEntry, learnCategory: Bool = false) throws -> LedgerEntry {
        let db = try open()
        return try db.transaction { try saveCapture(entry, id: entry.id, learnCategory: learnCategory, in: db).entry }
    }

    func captureShortcut(_ entry: LedgerEntry, time: CapturedPaymentTime, hasExplicitID: Bool) throws
        -> (entry: LedgerEntry, outcome: ShortcutCaptureLog.Outcome) {
        let replayID = hasExplicitID ? nil : ShortcutReplayKey(entry)?.recordID(for: time)
        let id = replayID ?? entry.id
        let db = try open()
        return try db.transaction {
            let tap = TransitTap(entry)
            if let retainedID = try retainedTransitID(for: id, in: db) {
                guard let retained = try readEntry(id: retainedID, in: db) else { throw LedgerError.deletedRecord }
                return (retained, .mergedTransit)
            }
            if let existing = try readEntry(id: id, in: db) {
                if replayID != nil, let tap, tap == TransitTap(existing), !existing.isTransit {
                    return (try recordTap(existing, supplement: entry, in: db), .mergedTransit)
                }
                return (existing, replayID == nil ? .reusedID : .matchedReplay)
            }
            guard try !isDeleted(id, in: db) else { throw LedgerError.deletedRecord }
            if tap != nil, let retained = try matchingTransitTap(entry, in: db) {
                if hasExplicitID || replayID != nil {
                    try saveTransitReplay(id: id, retainedID: retained.id, in: db)
                }
                if retained.tapKind == .regular && !retained.isTransit {
                    return (try recordTap(retained, supplement: entry, in: db), .mergedTransit)
                }
                return (try completeTap(retained, with: entry, in: db), .mergedTransit)
            }
            let result = try saveCapture(entry, id: id, learnCategory: false, in: db)
            if tap != nil, result.outcome == .inserted {
                let saved = try recordTap(result.entry, in: db)
                return (saved, .inserted)
            }
            return result
        }
    }

    private func saveCapture(_ entry: LedgerEntry, id: String, learnCategory: Bool, in db: SQLiteConnection) throws
        -> (entry: LedgerEntry, outcome: ShortcutCaptureLog.Outcome) {
        var recorded = entry
        let key = LedgerEntry.merchantKey(entry.merchant)
        if let key, !learnCategory, let category = try merchantCategory(for: key, in: db) {
            recorded = entry.categorized(as: category)
        }
        let inserted = try insert(recorded, into: db, overridingID: id)
        if inserted > 0, learnCategory, let key {
            try saveMerchantCategory(entry.category, for: key, overwrite: true, in: db)
        }
        guard let saved = try readEntry(id: id, in: db) else { throw LedgerError.deletedRecord }
        return (saved, inserted > 0 ? .inserted : .reusedID)
    }

    func update(_ entry: LedgerEntry, learnCategory: Bool = false) throws {
        let db = try open()
        try db.transaction {
            let statement = try db.prepare("""
                UPDATE ledger SET date = ?, card = ?, merchant = ?, amount = ?, currency = ?, location = ?,
                    transit = ?, zero_confirmed = ?, source = ?, duplicate_review = ?, category = ?,
                    tap_kind = ?, automatic_tap = ? WHERE id = ?
                """)
            try bindFields(entry, to: statement, startingAt: 1)
            try statement.bind(entry.id, at: 14)
            try statement.execute()
            guard db.changes == 1 else { throw LedgerError.invalidRecord }
            if learnCategory, let key = LedgerEntry.merchantKey(entry.merchant) {
                try saveMerchantCategory(entry.category, for: key, overwrite: true, in: db)
            }
        }
    }

    func delete(id: String) throws {
        let db = try open()
        try db.transaction {
            _ = try markDeleted(id, in: db)
        }
    }

    func revision() throws -> Int64 {
        try open().integer("SELECT revision FROM metadata WHERE id = 1")
    }

    /// Produces a standalone snapshot, including committed records that are still in the source WAL.
    func snapshot(to destination: URL) throws {
        let source = try open()
        let target = try SQLiteConnection(url: destination, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_EXCLUSIVE)
        guard let backup = sqlite3_backup_init(target.handle, "main", source.handle, "main") else {
            throw target.error()
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE, finish == SQLITE_OK else { throw target.error() }
        try target.execute("PRAGMA journal_mode = DELETE")
    }

    /// Restores missing IDs and propagates deletions; existing edits win for rows that remain active.
    func restore(from snapshot: URL) throws -> RestoreResult {
        let source = try SQLiteConnection(url: snapshot, flags: SQLITE_OPEN_READONLY)
        try source.execute("PRAGMA trusted_schema = OFF")
        let version = try source.integer("PRAGMA user_version")
        guard try source.integer("PRAGMA application_id") == Self.applicationID,
              (1...Self.schemaVersion).contains(version),
              try source.string("PRAGMA quick_check") == "ok" else { throw LedgerError.invalidBackup }
        let records = try readEntries(from: source, version: version)
        let deletedIDs = version >= 2 ? try readDeletedIDs(from: source) : []
        let merchantRules = version >= 3 ? try readMerchantCategories(from: source) : nil
        let transitReplays = version >= 4 ? try readTransitReplays(from: source) : [:]
        let db = try open()
        return try db.transaction {
            var removed = 0
            for id in deletedIDs {
                removed += try markDeleted(id, in: db)
            }
            var imported = 0
            for entry in records {
                imported += try insert(entry, into: db)
            }
            for (id, retainedID) in transitReplays {
                try saveTransitReplay(id: id, retainedID: retainedID, in: db)
            }
            if version < 4 {
                removed += try removeDuplicateTransitTaps(in: db)
            }
            if let merchantRules {
                for (key, category) in merchantRules {
                    try saveMerchantCategory(category, for: key, overwrite: false, in: db)
                }
            } else {
                try seedMerchantCategories(in: db)
            }
            return RestoreResult(inserted: imported, removed: removed)
        }
    }

    struct RestoreResult: Equatable, Sendable {
        let inserted: Int
        let removed: Int
    }

    private func open() throws -> SQLiteConnection {
        let db = try SQLiteConnection(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        if try db.integer("PRAGMA user_version") < Self.schemaVersion {
            try db.transaction {
                let originalVersion = try db.integer("PRAGMA user_version")
                switch originalVersion {
                case 0:
                    try createSchema(in: db)
                    fallthrough
                case 1:
                    guard try db.integer("PRAGMA application_id") == Self.applicationID else {
                        throw LedgerError.invalidBackup
                    }
                    try db.execute("""
                        ALTER TABLE ledger ADD COLUMN category TEXT;
                        CREATE TABLE deleted_ledger (id TEXT PRIMARY KEY NOT NULL);
                        CREATE TRIGGER ledger_tombstone AFTER INSERT ON deleted_ledger
                        BEGIN UPDATE metadata SET revision = revision + 1 WHERE id = 1; END;
                        UPDATE metadata SET revision = revision + 1 WHERE id = 1 AND revision > 0;
                        PRAGMA user_version = 2;
                        """)
                    fallthrough
                case 2:
                    guard try db.integer("PRAGMA application_id") == Self.applicationID else {
                        throw LedgerError.invalidBackup
                    }
                    try db.execute("""
                        CREATE TABLE merchant_categories (merchant_key TEXT PRIMARY KEY NOT NULL, category TEXT NOT NULL);
                        CREATE TRIGGER merchant_category_insert AFTER INSERT ON merchant_categories
                        BEGIN UPDATE metadata SET revision = revision + 1 WHERE id = 1; END;
                        CREATE TRIGGER merchant_category_update AFTER UPDATE ON merchant_categories
                        BEGIN UPDATE metadata SET revision = revision + 1 WHERE id = 1; END;
                        UPDATE metadata SET revision = revision + 1 WHERE id = 1 AND revision > 0;
                        PRAGMA user_version = 3;
                        """)
                    try seedMerchantCategories(in: db, version: 3)
                    fallthrough
                case 3:
                    guard try db.integer("PRAGMA application_id") == Self.applicationID else {
                        throw LedgerError.invalidBackup
                    }
                    try db.execute("""
                        CREATE TABLE transit_replays (id TEXT PRIMARY KEY NOT NULL, retained_id TEXT NOT NULL);
                        CREATE TRIGGER transit_replay_insert AFTER INSERT ON transit_replays
                        BEGIN UPDATE metadata SET revision = revision + 1 WHERE id = 1; END;
                        UPDATE metadata SET revision = revision + 1 WHERE id = 1 AND revision > 0;
                        PRAGMA user_version = 4;
                        """)
                    fallthrough
                case 4:
                    guard try db.integer("PRAGMA application_id") == Self.applicationID else {
                        throw LedgerError.invalidBackup
                    }
                    try db.execute("""
                        ALTER TABLE ledger ADD COLUMN tap_kind TEXT NOT NULL DEFAULT 'regular'
                            CHECK(tap_kind IN ('regular', 'tapIn', 'tapOut'));
                        ALTER TABLE ledger ADD COLUMN automatic_tap INTEGER NOT NULL DEFAULT 0
                            CHECK(automatic_tap IN (0, 1));
                        UPDATE metadata SET revision = revision + 1 WHERE id = 1 AND revision > 0;
                        PRAGMA user_version = 5;
                        """)
                    if originalVersion < 4 { _ = try removeDuplicateTransitTaps(in: db) }
                default:
                    break
                }
            }
        }
        guard try db.integer("PRAGMA application_id") == Self.applicationID,
              try db.integer("PRAGMA user_version") == Self.schemaVersion else { throw LedgerError.invalidBackup }
        if try db.string("PRAGMA journal_mode") != "wal" {
            try db.execute("PRAGMA journal_mode = WAL")
        }
        return db
    }

    private func seedMerchantCategories(in db: SQLiteConnection, version: Int64 = Self.schemaVersion) throws {
        var categoriesByMerchant: [String: Set<LedgerEntry.Category>] = [:]
        for entry in try readEntries(from: db, version: version) where entry.category != .uncategorized && entry.status != .excludedDuplicate {
            guard let key = LedgerEntry.merchantKey(entry.merchant) else { continue }
            categoriesByMerchant[key, default: []].insert(entry.category)
        }
        for (key, categories) in categoriesByMerchant where categories.count == 1 {
            if let category = categories.first {
                try saveMerchantCategory(category, for: key, overwrite: false, in: db)
            }
        }
    }

    private func merchantCategory(for key: String, in db: SQLiteConnection) throws -> LedgerEntry.Category? {
        let query = try db.prepare("SELECT category FROM merchant_categories WHERE merchant_key = ?")
        try query.bind(key, at: 1)
        return try query.next() ? query.text(at: 0).flatMap(LedgerEntry.Category.init(rawValue:)) : nil
    }

    private func readMerchantCategories(from db: SQLiteConnection) throws -> [String: LedgerEntry.Category] {
        let query = try db.prepare("SELECT merchant_key, category FROM merchant_categories")
        var categories: [String: LedgerEntry.Category] = [:]
        while try query.next() {
            guard let key = LedgerEntry.merchantKey(query.text(at: 0)),
                  let category = query.text(at: 1).flatMap(LedgerEntry.Category.init(rawValue:)) else { continue }
            categories[key] = category
        }
        return categories
    }

    private func saveMerchantCategory(
        _ category: LedgerEntry.Category, for key: String, overwrite: Bool, in db: SQLiteConnection
    ) throws {
        let conflict = overwrite ? "DO UPDATE SET category = excluded.category WHERE category <> excluded.category" : "DO NOTHING"
        let statement = try db.prepare("""
            INSERT INTO merchant_categories (merchant_key, category) VALUES (?, ?)
            ON CONFLICT(merchant_key) \(conflict)
            """)
        try statement.bind(key, at: 1)
        try statement.bind(category.rawValue, at: 2)
        try statement.execute()
    }

    private func createSchema(in db: SQLiteConnection) throws {
        try db.execute("""
            CREATE TABLE ledger (
                id TEXT PRIMARY KEY NOT NULL, date REAL NOT NULL, card TEXT, merchant TEXT,
                amount TEXT, currency TEXT, location TEXT, transit INTEGER NOT NULL CHECK(transit IN (0, 1)),
                zero_confirmed INTEGER NOT NULL CHECK(zero_confirmed IN (0, 1)),
                source TEXT NOT NULL CHECK(source IN ('shortcut', 'manual')),
                duplicate_review INTEGER NOT NULL CHECK(duplicate_review IN (0, 1, 2))
            );
            CREATE INDEX ledger_date ON ledger(date DESC, id);
            CREATE TABLE metadata (id INTEGER PRIMARY KEY CHECK(id = 1), revision INTEGER NOT NULL);
            INSERT INTO metadata VALUES (1, 0);
            CREATE TRIGGER ledger_insert AFTER INSERT ON ledger
            BEGIN UPDATE metadata SET revision = revision + 1 WHERE id = 1; END;
            CREATE TRIGGER ledger_update AFTER UPDATE ON ledger
            BEGIN UPDATE metadata SET revision = revision + 1 WHERE id = 1; END;
            PRAGMA application_id = \(Self.applicationID);
            """)
    }

    @discardableResult
    private func insert(_ entry: LedgerEntry, into db: SQLiteConnection, overridingID: String? = nil) throws -> Int {
        let id = overridingID ?? entry.id
        let statement = try db.prepare("""
            INSERT INTO ledger (\(Self.columns))
            SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
            WHERE NOT EXISTS (SELECT 1 FROM deleted_ledger WHERE id = ?)
                AND NOT EXISTS (SELECT 1 FROM transit_replays WHERE id = ?)
            ON CONFLICT(id) DO NOTHING
            """)
        try statement.bind(id, at: 1)
        try bindFields(entry, to: statement, startingAt: 2)
        try statement.bind(id, at: 15)
        try statement.bind(id, at: 16)
        try statement.execute()
        return db.changes
    }

    private func markDeleted(_ id: String, in db: SQLiteConnection) throws -> Int {
        let tombstone = try db.prepare("INSERT INTO deleted_ledger (id) VALUES (?) ON CONFLICT(id) DO NOTHING")
        try tombstone.bind(id, at: 1)
        try tombstone.execute()
        let remove = try db.prepare("DELETE FROM ledger WHERE id = ?")
        try remove.bind(id, at: 1)
        try remove.execute()
        return db.changes
    }

    private func readDeletedIDs(from db: SQLiteConnection) throws -> [String] {
        let query = try db.prepare("SELECT id FROM deleted_ledger")
        var ids: [String] = []
        while try query.next() {
            guard let id = query.text(at: 0), UUID(uuidString: id) != nil else { throw LedgerError.invalidBackup }
            ids.append(id)
        }
        return ids
    }

    private func readEntry(id: String, in db: SQLiteConnection) throws -> LedgerEntry? {
        let query = try db.prepare("SELECT \(Self.columns) FROM ledger WHERE id = ?")
        try query.bind(id, at: 1)
        return try query.next() ? readEntry(from: query) : nil
    }

    private func isDeleted(_ id: String, in db: SQLiteConnection) throws -> Bool {
        let query = try db.prepare("SELECT 1 FROM deleted_ledger WHERE id = ?")
        try query.bind(id, at: 1)
        return try query.next()
    }

    private func matchingTransitTap(_ entry: LedgerEntry, in db: SQLiteConnection) throws -> LedgerEntry? {
        let date = entry.date
        let query = try db.prepare("""
            SELECT \(Self.columns) FROM ledger
            WHERE date BETWEEN ? AND ? AND source = 'shortcut' AND duplicate_review = 0
            ORDER BY abs(date - ?), rowid
            """)
        try query.bind(date.addingTimeInterval(-TransitTap.duplicateWindow).timeIntervalSince1970, at: 1)
        try query.bind(date.addingTimeInterval(TransitTap.duplicateWindow).timeIntervalSince1970, at: 2)
        try query.bind(date.timeIntervalSince1970, at: 3)
        while try query.next() {
            let candidate = try readEntry(from: query)
            if TransitTap.matches(candidate, entry) { return candidate }
        }
        return nil
    }

    private func completeTap(_ entry: LedgerEntry, with other: LedgerEntry, in db: SQLiteConnection) throws -> LedgerEntry {
        guard (entry.merchant == nil && other.merchant != nil) ||
                (entry.location == nil && other.location != nil) else { return entry }
        let update = try db.prepare("UPDATE ledger SET merchant = COALESCE(merchant, ?), location = COALESCE(location, ?) WHERE id = ?")
        try update.bind(other.merchant, at: 1)
        try update.bind(other.location, at: 2)
        try update.bind(entry.id, at: 3)
        try update.execute()
        guard let saved = try readEntry(id: entry.id, in: db) else { throw LedgerError.invalidRecord }
        return saved
    }

    private func adjacentTap(to entry: LedgerEntry, earlier: Bool, in db: SQLiteConnection) throws -> LedgerEntry? {
        let bound = entry.date.addingTimeInterval(earlier ? -TransitTap.journeyWindow : TransitTap.journeyWindow)
        let order = earlier ? "DESC" : "ASC"
        let query = try db.prepare("""
            SELECT \(Self.columns) FROM ledger
            WHERE date BETWEEN ? AND ? AND date != ? AND tap_kind != 'regular' AND duplicate_review != 2
            ORDER BY date \(order), rowid
            """)
        try query.bind(min(bound, entry.date).timeIntervalSince1970, at: 1)
        try query.bind(max(bound, entry.date).timeIntervalSince1970, at: 2)
        try query.bind(entry.date.timeIntervalSince1970, at: 3)
        while try query.next() {
            let candidate = try readEntry(from: query)
            if TransitTap.sameJourneyAccount(entry, candidate) { return candidate }
        }
        return nil
    }

    /// Called inside the same immediate transaction as deduplication and insertion.
    private func recordTap(_ incoming: LedgerEntry, supplement: LedgerEntry? = nil, in db: SQLiteConnection) throws -> LedgerEntry {
        let entry = try supplement.map { try completeTap(incoming, with: $0, in: db) } ?? incoming
        let previous = try adjacentTap(to: entry, earlier: true, in: db)
        let exiting = previous?.tapKind == .tapIn
        // A lone blank transaction is ambiguous. A repeat or an open trip on this card supplies context.
        let matchesEntrance = entry.card != nil && exiting &&
            (entry.isPossibleTransit || LedgerEntry.merchantKey(entry.merchant) == LedgerEntry.merchantKey(previous?.merchant))
        guard entry.isTransit || supplement != nil || matchesEntrance else { return entry }
        let saved = try assignTap(entry, kind: exiting ? .tapOut : .tapIn, in: db)
        // A delayed Shortcut may arrive after the exit. Stop at manual corrections or a settled fare.
        var current = saved
        while let next = try adjacentTap(to: current, earlier: false, in: db),
              next.automaticTap, next.duplicateReview == .unreviewed {
            let expected: LedgerEntry.TapKind = current.tapKind == .tapIn ? .tapOut : .tapIn
            if next.tapKind == expected { break }
            current = try assignTap(next, kind: expected, in: db)
        }
        return saved
    }

    private func assignTap(_ entry: LedgerEntry, kind: LedgerEntry.TapKind, in db: SQLiteConnection) throws -> LedgerEntry {
        let update = try db.prepare("""
            UPDATE ledger SET transit = 1, tap_kind = ?, automatic_tap = 1, amount = NULL,
                category = CASE WHEN transit = 0 THEN 'transport' ELSE category END
            WHERE id = ? AND zero_confirmed = 0 AND (amount IS NULL OR amount = '0')
            """)
        try update.bind(kind.rawValue, at: 1)
        try update.bind(entry.id, at: 2)
        try update.execute()
        guard db.changes == 1, let updated = try readEntry(id: entry.id, in: db) else { throw LedgerError.invalidRecord }
        return updated
    }

    private func markAsTransit(_ entry: LedgerEntry, in db: SQLiteConnection) throws -> LedgerEntry {
        guard !entry.isTransit else { return entry }
        let update = try db.prepare("UPDATE ledger SET transit = 1, category = ? WHERE id = ?")
        try update.bind(LedgerEntry.Category.transport.rawValue, at: 1)
        try update.bind(entry.id, at: 2)
        try update.execute()
        guard let updated = try readEntry(id: entry.id, in: db) else { throw LedgerError.invalidRecord }
        return updated
    }

    private func removeDuplicateTransitTaps(in db: SQLiteConnection) throws -> Int {
        let query = try db.prepare("""
            SELECT \(Self.columns) FROM ledger
            WHERE source = 'shortcut' AND duplicate_review = 0 AND zero_confirmed = 0 AND tap_kind = 'regular'
                AND (merchant IS NULL OR transit = 1)
            ORDER BY date, rowid
            """)
        var retainedByTap: [TransitTap: LedgerEntry] = [:]
        var duplicates: [(entry: LedgerEntry, retained: LedgerEntry)] = []
        while try query.next() {
            let entry = try readEntry(from: query)
            guard let tap = TransitTap(entry) else { continue }
            if let retained = retainedByTap[tap], entry.date.timeIntervalSince(retained.date) <= TransitTap.incompleteWindow {
                duplicates.append((entry, retained))
            } else {
                retainedByTap[tap] = entry
            }
        }
        var removed = 0
        var marked: Set<String> = []
        for (entry, retained) in duplicates {
            if marked.insert(retained.id).inserted { _ = try markAsTransit(retained, in: db) }
            removed += try markDeleted(entry.id, in: db)
            let redirect = try db.prepare("UPDATE transit_replays SET retained_id = ? WHERE retained_id = ?")
            try redirect.bind(retained.id, at: 1)
            try redirect.bind(entry.id, at: 2)
            try redirect.execute()
            try saveTransitReplay(id: entry.id, retainedID: retained.id, in: db)
        }
        return removed
    }

    private func retainedTransitID(for id: String, in db: SQLiteConnection) throws -> String? {
        let query = try db.prepare("SELECT retained_id FROM transit_replays WHERE id = ?")
        try query.bind(id, at: 1)
        return try query.next() ? query.text(at: 0) : nil
    }

    private func saveTransitReplay(id: String, retainedID: String, in db: SQLiteConnection) throws {
        let target = try retainedTransitID(for: retainedID, in: db) ?? retainedID
        guard target != id else { return }
        let insert = try db.prepare("""
            INSERT INTO transit_replays (id, retained_id)
            SELECT ?, ? WHERE NOT EXISTS (SELECT 1 FROM ledger WHERE id = ?)
            ON CONFLICT(id) DO NOTHING
            """)
        try insert.bind(id, at: 1)
        try insert.bind(target, at: 2)
        try insert.bind(id, at: 3)
        try insert.execute()
    }

    private func readTransitReplays(from db: SQLiteConnection) throws -> [String: String] {
        let query = try db.prepare("SELECT id, retained_id FROM transit_replays")
        var replays: [String: String] = [:]
        while try query.next() {
            guard let id = query.text(at: 0), UUID(uuidString: id) != nil,
                  let retained = query.text(at: 1), UUID(uuidString: retained) != nil, id != retained else {
                throw LedgerError.invalidBackup
            }
            replays[id] = retained
        }
        return replays
    }

    private func bindFields(_ entry: LedgerEntry, to query: SQLiteStatement, startingAt index: Int32) throws {
        try query.bind(entry.date.timeIntervalSince1970, at: index)
        try query.bind(entry.card, at: index + 1)
        try query.bind(entry.merchant, at: index + 2)
        try query.bind(entry.amount.map(LedgerEntry.text(for:)), at: index + 3)
        try query.bind(entry.currency, at: index + 4)
        try query.bind(entry.location, at: index + 5)
        try query.bind(entry.isTransit, at: index + 6)
        try query.bind(entry.zeroConfirmed, at: index + 7)
        try query.bind(entry.source.rawValue, at: index + 8)
        try query.bind(entry.duplicateReview.rawValue, at: index + 9)
        try query.bind(entry.category.rawValue, at: index + 10)
        try query.bind(entry.tapKind.rawValue, at: index + 11)
        try query.bind(entry.automaticTap, at: index + 12)
    }

    private func readEntries(from db: SQLiteConnection, version: Int64 = Self.schemaVersion) throws -> [LedgerEntry] {
        let category = version >= 2 ? "category" : "NULL AS category"
        let columns = version >= 5 ? Self.columns : "\(Self.legacyColumns), \(category), 'regular', 0"
        let query = try db.prepare("SELECT \(columns) FROM ledger ORDER BY date DESC, id")
        var entries: [LedgerEntry] = []
        while try query.next() {
            entries.append(try readEntry(from: query))
        }
        return entries
    }

    private func readEntry(from query: SQLiteStatement) throws -> LedgerEntry {
        guard let id = query.text(at: 0), UUID(uuidString: id) != nil,
              let source = query.text(at: 9).flatMap(LedgerEntry.Source.init(rawValue:)),
              let reviewValue = Int32(exactly: query.integer(at: 10)),
              let duplicateReview = LedgerEntry.DuplicateReview(rawValue: reviewValue),
              let kind = query.text(at: 12).flatMap(LedgerEntry.TapKind.init(rawValue:)) else {
            throw LedgerError.invalidRecord
        }
        let rawAmount = query.text(at: 4)
        let amount = rawAmount.flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }
        guard rawAmount == nil || amount != nil else { throw LedgerError.invalidRecord }
        return LedgerEntry(
            id: id, date: Date(timeIntervalSince1970: query.double(at: 1)),
            card: query.text(at: 2), merchant: query.text(at: 3), amount: amount,
            currency: query.text(at: 5), location: query.text(at: 6),
            isTransit: query.integer(at: 7) == 1, zeroConfirmed: query.integer(at: 8) == 1,
            source: source, duplicateReview: duplicateReview,
            category: query.text(at: 11).flatMap(LedgerEntry.Category.init(rawValue:)),
            tapKind: kind, automaticTap: query.integer(at: 13) == 1
        )
    }
}

extension LedgerStore {
    private var captureLogURL: URL { url.deletingPathExtension().appendingPathExtension("captures.sqlite") }

    func saveCaptureLog(_ event: ShortcutCaptureLog) throws {
        var logURL = captureLogURL
        let db = try SQLiteConnection(url: logURL, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        #if os(iOS)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try? logURL.setResourceValues(attributes)
        #endif
        let data = try JSONEncoder().encode(event)
        try db.transaction {
            try db.execute("""
                CREATE TABLE IF NOT EXISTS capture_log (
                    id TEXT PRIMARY KEY NOT NULL, received REAL NOT NULL, details TEXT NOT NULL
                )
                """)
            let statement = try db.prepare("""
                INSERT INTO capture_log VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET details = excluded.details
                """)
            try statement.bind(event.id.uuidString, at: 1)
            try statement.bind(event.receivedAt.timeIntervalSince1970, at: 2)
            try statement.bind(String(decoding: data, as: UTF8.self), at: 3)
            try statement.execute()
            try db.execute("""
                DELETE FROM capture_log WHERE id IN (
                    SELECT id FROM capture_log ORDER BY received DESC, id LIMIT -1 OFFSET \(ShortcutCaptureLog.retentionLimit)
                )
                """)
        }
    }

    func captureHistory() throws -> [ShortcutCaptureLog] {
        guard FileManager.default.fileExists(atPath: captureLogURL.path) else { return [] }
        let db = try SQLiteConnection(url: captureLogURL, flags: SQLITE_OPEN_READONLY)
        guard try db.string("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'capture_log'") != nil else {
            return []
        }
        let query = try db.prepare("SELECT details FROM capture_log ORDER BY received DESC, id")
        let decoder = JSONDecoder()
        var events: [ShortcutCaptureLog] = []
        while try query.next() {
            if let details = query.text(at: 0), let event = try? decoder.decode(ShortcutCaptureLog.self, from: Data(details.utf8)) {
                events.append(event)
            }
        }
        return events
    }
}

enum LedgerError: LocalizedError {
    case database(String)
    case invalidBackup
    case invalidRecord
    case deletedRecord

    var errorDescription: String? {
        switch self {
        case .database(let message): "SQLite 保存或读取失败：\(message)"
        case .invalidBackup: "请选择由兼容版本的滴账生成的 SQLite 备份。"
        case .invalidRecord: "有一笔记录无法读取或已经不存在。"
        case .deletedRecord: "这笔记录已经删除。"
        }
    }
}

private final class SQLiteConnection {
    let handle: OpaquePointer

    init(url: URL, flags: Int32) throws {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &connection, flags, nil)
        guard result == SQLITE_OK, let connection else {
            if let connection { sqlite3_close(connection) }
            throw LedgerError.database(String(cString: sqlite3_errstr(result)))
        }
        handle = connection
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit { sqlite3_close(handle) }

    var changes: Int { Int(sqlite3_changes(handle)) }

    func error() -> LedgerError {
        LedgerError.database(String(cString: sqlite3_errmsg(handle)))
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw error()
        }
        return SQLiteStatement(handle: statement, connection: self)
    }

    func integer(_ sql: String) throws -> Int64 {
        let statement = try prepare(sql)
        guard try statement.next() else { throw error() }
        return statement.integer(at: 0)
    }

    func string(_ sql: String) throws -> String? {
        let statement = try prepare(sql)
        return try statement.next() ? statement.text(at: 0) : nil
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}

private final class SQLiteStatement {
    let handle: OpaquePointer
    private let connection: SQLiteConnection
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(handle: OpaquePointer, connection: SQLiteConnection) {
        self.handle = handle
        self.connection = connection
    }

    deinit { sqlite3_finalize(handle) }

    func bind(_ value: String?, at index: Int32) throws {
        if let value {
            let bytes = value.utf8CString
            guard let count = Int32(exactly: bytes.count - 1) else { throw LedgerError.invalidRecord }
            let result = bytes.withUnsafeBufferPointer {
                sqlite3_bind_text(handle, index, $0.baseAddress, count, Self.transient)
            }
            guard result == SQLITE_OK else { throw connection.error() }
        } else {
            guard sqlite3_bind_null(handle, index) == SQLITE_OK else { throw connection.error() }
        }
    }

    func bind(_ value: Double, at index: Int32) throws {
        guard sqlite3_bind_double(handle, index, value) == SQLITE_OK else { throw connection.error() }
    }

    func bind(_ value: Bool, at index: Int32) throws {
        try bind(Int32(value ? 1 : 0), at: index)
    }

    func bind(_ value: Int32, at index: Int32) throws {
        guard sqlite3_bind_int(handle, index, value) == SQLITE_OK else { throw connection.error() }
    }

    func integer(at index: Int32) -> Int64 { sqlite3_column_int64(handle, index) }
    func double(at index: Int32) -> Double { sqlite3_column_double(handle, index) }

    func text(at index: Int32) -> String? {
        guard let text = sqlite3_column_text(handle, index) else { return nil }
        let bytes = UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(handle, index)))
        return String(decoding: bytes, as: UTF8.self)
    }

    func next() throws -> Bool {
        switch sqlite3_step(handle) {
        case SQLITE_ROW: true
        case SQLITE_DONE: false
        default: throw connection.error()
        }
    }

    func execute() throws {
        guard try !next() else { throw connection.error() }
    }
}
