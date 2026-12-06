import Foundation
import SQLite3

@main
enum LedgerChecks {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = LedgerStore(url: root.appendingPathComponent("source.sqlite"))
        let zeroFare = entry(merchant: "BUS/MRT", amount: .zero, transit: true)
        let blankFare = entry(merchant: "SimplyGo", amount: nil, transit: true)
        let coffee = entry(merchant: "Cafe, \"Daily\"", amount: Decimal(string: "12.35"), category: .food)

        try require(LedgerEntry.looksLikeTransit("TL SimplyGo"), "Recognize the transit merchant")
        try require(!LedgerEntry.looksLikeTransit("Martin's Cafe"), "Ordinary merchant stays ordinary")
        try require(LedgerEntry.parseAmount("12,35", locale: Locale(identifier: "fr_FR")) == Decimal(string: "12.35"),
                    "Localized manual amount")
        try require(LedgerEntry.parseAmount("12.35abc", locale: .current) == nil, "Reject partial amounts")
        try require(try store.capture(zeroFare).status == .transitPending, "Zero MRT fare remains pending")
        try require(try store.capture(blankFare).amount == nil, "Blank MRT fare stays distinct from zero")
        try require(try store.capture(coffee).status == .posted, "Ordinary amount posts")
        _ = try store.capture(coffee)
        try require(try store.revision() == 3, "Retried request does not add or modify a row")
        try require(try store.entries().contains(coffee), "Round-trip amount, date, location, card, and merchant")

        let duplicate = entry(merchant: "Cafe, \"Daily\"", amount: Decimal(string: "12.35"))
        try require(LedgerEntry.suspectedDuplicates(in: [coffee, duplicate, zeroFare]).count == 2,
                    "Close, matching purchases are flagged for review")
        let excluded = LedgerEntry(id: duplicate.id, date: duplicate.date, card: duplicate.card,
                                   merchant: duplicate.merchant, amount: duplicate.amount, currency: "SGD",
                                   location: duplicate.location, isTransit: false, source: .shortcut, duplicateReview: .exclude)
        try require(excluded.status == .excludedDuplicate, "Confirmed duplicate is excluded from totals")
        try require(LedgerEntry.suspectedDuplicates(in: [coffee, excluded]).isEmpty, "Reviewed duplicate stops raising flags")

        let snapshot = root.appendingPathComponent("backup.sqlite")
        try store.snapshot(to: snapshot)
        let restored = LedgerStore(url: root.appendingPathComponent("new-device.sqlite"))
        let settled = LedgerEntry(id: zeroFare.id, date: zeroFare.date, card: zeroFare.card,
                                  merchant: zeroFare.merchant, amount: Decimal(string: "2.03"),
                                  currency: "SGD", location: zeroFare.location, isTransit: true, source: .shortcut)
        _ = try restored.capture(zeroFare)
        try restored.update(settled)
        try require(try restored.restore(from: snapshot) == .init(inserted: 2, removed: 0), "Restore merges exactly the missing IDs")
        try require(try restored.restore(from: snapshot) == .init(inserted: 0, removed: 0), "Importing twice is safe")
        let restoredEntries = try restored.entries()
        try require(restoredEntries.contains(settled), "Local fare correction survives restore")
        try require(restoredEntries.contains(blankFare), "Pending data survives restore")
        try require(restoredEntries.contains(coffee), "Unrelated transactions survive restore")
        try require(LedgerCSV.export(restoredEntries).contains("\"Cafe, \"\"Daily\"\"\""), "CSV preserves punctuation")

        let unrelated = root.appendingPathComponent("unrelated.sqlite")
        try Data("wrong file".utf8).write(to: unrelated)
        do {
            _ = try restored.restore(from: unrelated)
            throw CheckFailure(message: "Unrelated data was accepted as a backup")
        } catch is LedgerError {
            try require(try restored.entries() == restoredEntries, "Invalid restore leaves the ledger untouched")
        }

        try store.delete(id: coffee.id)
        let deletionRevision = try store.revision()
        try store.delete(id: coffee.id)
        try require(try store.revision() == deletionRevision, "Deleting the same record twice is safe")
        try require(try store.restore(from: snapshot) == .init(inserted: 0, removed: 0),
                    "An older snapshot cannot resurrect a locally deleted record")
        do {
            _ = try store.capture(coffee)
            throw CheckFailure(message: "A shortcut retried a deleted ID successfully")
        } catch LedgerError.deletedRecord {}

        let afterDeletion = root.appendingPathComponent("after-deletion.sqlite")
        try store.snapshot(to: afterDeletion)
        try require(try restored.restore(from: afterDeletion) == .init(inserted: 0, removed: 1),
                    "Restoring a new snapshot removes the deleted row from the other device")
        try require(try restored.entries().contains(settled), "Applying deletions preserves unrelated local edits")

        try checkLegacyLedger(at: root.appendingPathComponent("legacy.sqlite"), andRestoreTo: store)
        try checkSpendingSummary()
        try checkCapturedPaymentTimes()

        let concurrent = LedgerStore(url: root.appendingPathComponent("concurrent.sqlite"))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<30 {
                group.addTask {
                    _ = try concurrent.capture(index.isMultiple(of: 2) ? coffee : entry(merchant: "Independent payment", amount: 1))
                }
            }
            try await group.waitForAll()
        }
        try require(try concurrent.entries().count == 16, "Concurrent writes keep all distinct payments and deduplicate retries")
        print("Passed ledger checks for payment capture, deletion, migration, backups, time zones, and spending totals.")
    }

    private static func checkLegacyLedger(at url: URL, andRestoreTo destination: LedgerStore) throws {
        let oldID = uuidForLegacyEntry
        var handle: OpaquePointer?
        let status = sqlite3_open(url.path, &handle)
        defer { sqlite3_close(handle) }
        try require(status == SQLITE_OK, "Create the version-one fixture")
        let result = sqlite3_exec(handle, """
            PRAGMA application_id = 1414817108;
            PRAGMA user_version = 1;
            CREATE TABLE ledger (id TEXT PRIMARY KEY, date REAL NOT NULL, card TEXT, merchant TEXT, amount TEXT,
                currency TEXT, location TEXT, transit INTEGER, zero_confirmed INTEGER, source TEXT, duplicate_review INTEGER);
            CREATE TABLE metadata (id INTEGER PRIMARY KEY, revision INTEGER NOT NULL);
            INSERT INTO metadata VALUES (1, 1);
            INSERT INTO ledger VALUES ('\(oldID)', 1790000000, 'Card', 'MRT', '2.30', 'SGD', NULL, 1, 0, 'shortcut', 0);
            """, nil, nil, nil)
        try require(result == SQLITE_OK, "Populate the version-one fixture")

        try require(try destination.restore(from: url) == .init(inserted: 1, removed: 0), "Read a version-one backup")
        let upgraded = LedgerStore(url: url)
        let retained = try upgraded.entries()
        try require(retained.count == 1 && retained.first?.category == .transport, "Upgrade legacy transit records in place")
        try require(retained.first?.date.timeIntervalSince1970 == 1_790_000_000, "Migration preserves absolute dates")
        try upgraded.delete(id: oldID)
        try require(try upgraded.entries().isEmpty && upgraded.revision() > 1, "Deleting the last transaction still marks the backup as changed")
    }

    private static let uuidForLegacyEntry = "0FC8684E-93F0-4EA7-8ECF-3D6E77C632E1"

    private static func checkCapturedPaymentTimes() throws {
        let formatter = ISO8601DateFormatter()
        let morning = formatter.date(from: "2026-12-06T11:22:00+08:00")!
        let evening = formatter.date(from: "2026-12-06T23:22:00+08:00")!
        let received = formatter.date(from: "2026-12-06T12:23:00+08:00")!
        let calendar = LedgerTimeZone.singapore.calendar

        let repair = CapturedPaymentTime.resolve(iso8601: nil, shortcutDate: evening, receivedAt: received, calendar: calendar)
        try require(repair == .init(date: morning, source: .correctedAMPM), "Correct 23:22 to 11:22 when received at 12:23")

        let offset = CapturedPaymentTime.resolve(
            iso8601: "2026-12-06T03:22:00.125Z", shortcutDate: evening, receivedAt: received, calendar: calendar
        )
        try require(offset == .init(date: morning.addingTimeInterval(0.125), source: .iso8601),
                    "An explicit offset and fractional seconds take priority over a misparsed date")
        let localOffset = CapturedPaymentTime.resolve(
            iso8601: "2026-12-06T11:22:00+08:00", shortcutDate: nil, receivedAt: received, calendar: calendar
        )
        try require(localOffset == .init(date: morning, source: .iso8601), "An explicit +08:00 timestamp resolves to the intended instant")

        let validEvening = CapturedPaymentTime.resolve(
            iso8601: nil, shortcutDate: evening, receivedAt: evening.addingTimeInterval(60), calendar: calendar
        )
        try require(validEvening == .init(date: evening, source: .shortcutDate), "A valid evening transaction keeps its original time")

        let distant = formatter.date(from: "2026-12-06T16:22:00+08:00")!
        let fallback = CapturedPaymentTime.resolve(
            iso8601: nil, shortcutDate: distant, receivedAt: received, calendar: calendar
        )
        try require(fallback == .init(date: received, source: .received), "An ambiguous future timestamp falls back to receipt time")
        let missingOffset = CapturedPaymentTime.resolve(
            iso8601: "2026-12-06T11:22:00", shortcutDate: nil, receivedAt: received, calendar: calendar
        )
        try require(missingOffset == .init(date: received, source: .received), "Do not treat an offset-free string as an explicit time")
    }

    private static func checkSpendingSummary() throws {
        let timestamp = ISO8601DateFormatter()
        let before = timestamp.date(from: "2026-11-30T15:59:59Z")!
        let first = timestamp.date(from: "2026-11-30T16:00:00Z")!
        let last = timestamp.date(from: "2026-12-01T15:59:59Z")!
        let after = timestamp.date(from: "2026-12-01T16:00:00Z")!
        let calendar = LedgerTimeZone.singapore.calendar
        let todayOnly = SpendingSummary.days(from: first, through: last, calendar: calendar)
        let meals = entry(merchant: "Cafe", amount: 12, date: first, category: .food)
        let refund = entry(merchant: "Cafe", amount: -2, date: last, category: .food)
        let trip = entry(merchant: "Ride", amount: 5, date: first, currency: "USD", category: .transport)
        let pending = entry(merchant: "MRT", amount: nil, transit: true, date: first)
        let records = [
            meals, refund, trip, pending,
            entry(merchant: "Before", amount: 40, date: before, category: .food),
            entry(merchant: "After", amount: 40, date: after, category: .food)
        ]
        let report = SpendingSummary(entries: records, interval: todayOnly)
        try require(report.totals == [.init(currency: "SGD", amount: 10), .init(currency: "USD", amount: 5)],
                    "UTC+8 starts and ends the selected day, and currencies remain separate")
        try require(report.categories.map(\.category) == [.food, .transport] && report.pendingCount == 1,
                    "Totals group categories and count pending records separately")
        let food = SpendingSummary(entries: records, interval: todayOnly, category: .food)
        try require(food.totals == [.init(currency: "SGD", amount: 10)] && food.pendingCount == 0,
                    "Filtering by category applies to totals and pending records")
        let month = calendar.dateInterval(of: .month, for: first)
        try require(month?.start == first, "UTC+8 December begins at 16:00 UTC on November 30")
        let csv = LedgerCSV.export([meals], timeZone: calendar.timeZone)
        try require(csv.contains("2026-12-01T00:00:00.000+08:00") && csv.contains("2026-11-30T16:00:00.000Z"),
                    "CSV includes both UTC and the ledger time with an explicit offset")

        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let springForward = timestamp.date(from: "2026-03-08T15:00:00Z")!
        try require(SpendingSummary.days(from: springForward, through: springForward, calendar: pacific)?.duration == 23 * 3_600,
                    "A custom date range follows local calendar days over daylight saving time")
    }

    private static func entry(
        merchant: String,
        amount: Decimal?,
        transit: Bool = false,
        date: Date = Date(timeIntervalSince1970: 1_789_000_000),
        currency: String = "SGD",
        category: LedgerEntry.Category? = nil
    ) -> LedgerEntry {
        LedgerEntry(date: date, card: "Test card", merchant: merchant, amount: amount,
                    currency: currency, location: "1.2837, 103.8607", isTransit: transit,
                    source: .shortcut, category: category)
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw CheckFailure(message: message) }
    }
}

private struct CheckFailure: Error {
    let message: String
}
