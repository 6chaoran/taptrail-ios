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
        try checkMerchantCategories(in: root)
        try checkSpendingSummary()
        try checkCapturedPaymentTimes()
        try await checkTransitCaptures(in: root)
        try checkTransitUpgrade(in: root)
        try await checkJourneys(in: root)
        try checkCaptureHistory(in: root)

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
        print("Passed ledger checks for capture, transit replays, capture history, categories, migration, backups, deletion, time zones, and spending totals.")
    }

    private static func checkTransitCaptures(in root: URL) async throws {
        let store = LedgerStore(url: root.appendingPathComponent("transit.sqlite"))
        let formatter = ISO8601DateFormatter()
        let tapIn = formatter.date(from: "2026-12-07T06:55:18+08:00")!
        let tapOut = formatter.date(from: "2026-12-07T07:21:42+08:00")!
        let rounded = formatter.date(from: "2026-12-07T07:22:00+08:00")!

        @Sendable func tap(_ date: Date, card: String? = nil, merchant: String? = nil, transit: Bool = false) -> LedgerEntry {
            LedgerEntry(date: date, card: card, merchant: merchant, amount: nil, currency: "SGD",
                        location: nil, isTransit: transit, source: .shortcut)
        }

        let time = CapturedPaymentTime(date: tapIn, source: .shortcutDate)
        let incoming = tap(tapIn)
        try require(incoming.isPossibleTransit && incoming.status == .needsAmount, "Blank merchant and fare suggest transit without confirming it")
        try require(!tap(tapIn, merchant: "Cafe").isPossibleTransit, "An ordinary merchant with a missing amount is not a transit clue")
        try require(tap(tapIn, merchant: "MRT", transit: true).status == .transitPending, "Confirmed MRT stays pending")

        let outcomes = try await withThrowingTaskGroup(of: ShortcutCaptureLog.Outcome.self) { group in
            for _ in 0..<8 {
                group.addTask { try store.captureShortcut(tap(tapIn), time: time, hasExplicitID: false).outcome }
            }
            var outcomes: [ShortcutCaptureLog.Outcome] = []
            for try await outcome in group { outcomes.append(outcome) }
            return outcomes
        }
        try require(outcomes.filter { $0 == .inserted }.count == 1 && outcomes.filter { $0 == .mergedTransit }.count == 1 &&
                    outcomes.filter { $0 == .matchedReplay }.count == 6,
                    "Concurrent deliveries with the same original timestamp yield one row")
        let initial = try store.captureShortcut(incoming, time: time, hasExplicitID: false).entry
        try require(initial.isTransit && initial.category == .transport && initial.status == .tapIn,
                    "A repeated incomplete capture becomes a tap in")
        let corrected = LedgerEntry(id: initial.id, date: initial.date, card: initial.card, merchant: "MRT",
                                    amount: 2, currency: "SGD", location: nil, isTransit: true, source: .shortcut)
        try store.update(corrected)
        try require(try store.captureShortcut(tap(tapIn), time: time, hasExplicitID: false).entry == corrected,
                    "An exact replay preserves a fare and merchant entered after capture")

        let exit = try store.captureShortcut(tap(tapOut), time: .init(date: tapOut, source: .iso8601), hasExplicitID: false)
        let otherCard = try store.captureShortcut(tap(tapIn, card: "Other card"), time: time, hasExplicitID: false)
        try require(exit.outcome == .inserted && otherCard.outcome == .inserted, "Different tap times or payment fields stay separate")

        let minuteOnly = CapturedPaymentTime(date: rounded, source: .shortcutDate)
        let roundedFirst = try store.captureShortcut(tap(rounded), time: minuteOnly, hasExplicitID: false)
        let roundedSecond = try store.captureShortcut(tap(rounded), time: minuteOnly, hasExplicitID: false)
        try require(roundedFirst.entry.id == roundedSecond.entry.id && roundedSecond.entry.isTransit,
                    "Minute-aligned events also merge when their effective times match")
        let atLimit = rounded.addingTimeInterval(5)
        let zeroPlaceholder = LedgerEntry(date: atLimit, card: nil, merchant: nil, amount: .zero, currency: "SGD",
                                          location: "Near station", isTransit: false, source: .shortcut)
        let atLimitTime = CapturedPaymentTime(date: atLimit, source: .iso8601)
        let merged = try store.captureShortcut(zeroPlaceholder, time: atLimitTime, hasExplicitID: true)
        try require(merged.entry.id == roundedFirst.entry.id && merged.outcome == .mergedTransit && merged.entry.amount == nil,
                    "A five-second repeat merges without replacing the earlier amount")
        let beyondLimit = rounded.addingTimeInterval(5.001)
        let distinct = try store.captureShortcut(tap(beyondLimit), time: .init(date: beyondLimit, source: .iso8601), hasExplicitID: false)
        try require(distinct.outcome == .inserted && distinct.entry.id != merged.entry.id,
                    "The window ends after five seconds and is anchored to the retained tap")

        let snapshot = root.appendingPathComponent("transit-window-backup.sqlite")
        try store.snapshot(to: snapshot)
        let restored = LedgerStore(url: root.appendingPathComponent("transit-window-restored.sqlite"))
        _ = try restored.restore(from: snapshot)
        let settled = LedgerEntry(id: merged.entry.id, date: rounded, card: nil, merchant: "MRT", amount: 2, currency: "SGD",
                                  location: nil, isTransit: true, source: .shortcut)
        try restored.update(settled)
        try require(try restored.captureShortcut(zeroPlaceholder, time: atLimitTime, hasExplicitID: true).entry == settled,
                    "A merged ID survives backup and reuses the edited fare")

        let fallback = CapturedPaymentTime(date: tapIn, source: .received)
        let fallbackFirst = try store.captureShortcut(tap(tapIn), time: fallback, hasExplicitID: false)
        let fallbackSecond = try store.captureShortcut(tap(tapIn), time: fallback, hasExplicitID: false)
        try require(fallbackFirst.entry.id == fallbackSecond.entry.id && fallbackSecond.entry.isTransit,
                    "Receipt time works for near-duplicate captures without an original time")
        let explicitPayment = tap(tapIn, merchant: "Cafe")
        let explicit = try store.captureShortcut(explicitPayment, time: time, hasExplicitID: true)
        try require(explicit.entry.id == explicitPayment.id && explicit.outcome == .inserted, "Record an ordinary capture normally")
        try require(try store.captureShortcut(explicitPayment, time: time, hasExplicitID: true).outcome == .reusedID,
                    "A repeated explicit Record ID reports reuse")
        let otherCafe = try store.captureShortcut(tap(tapIn, merchant: "Cafe"), time: time, hasExplicitID: false)
        try require(otherCafe.outcome == .inserted && !otherCafe.entry.isTransit, "A named ordinary merchant is not merged as transit")

        try store.delete(id: initial.id)
        do {
            _ = try store.captureShortcut(tap(tapIn), time: time, hasExplicitID: false)
            throw CheckFailure(message: "A repeated delivery recreated a deleted tap")
        } catch LedgerError.deletedRecord {}
    }

    private static func checkJourneys(in root: URL) async throws {
        let store = LedgerStore(url: root.appendingPathComponent("journeys.sqlite"))
        let start = ISO8601DateFormatter().date(from: "2026-12-06T23:55:30+08:00")!
        @Sendable func ride(_ offset: TimeInterval, card: String? = "Test card", merchant: String? = "BUS/MRT",
                            amount: Decimal? = nil, transit: Bool = true, currency: String = "SGD") -> LedgerEntry {
            LedgerEntry(date: start.addingTimeInterval(offset), card: card, merchant: merchant, amount: amount,
                        currency: currency, location: nil, isTransit: transit, source: .shortcut)
        }
        @Sendable func deliver(_ entry: LedgerEntry, to ledger: LedgerStore = store) throws -> LedgerEntry {
            try ledger.captureShortcut(entry, time: .init(date: entry.date, source: .shortcutDate), hasExplicitID: true).entry
        }
        let first = try deliver(ride(0, merchant: nil))
        try require(first.tapKind == .tapIn && first.status == .tapIn && first.amount == nil && !first.status.needsAttention,
                    "A Shortcut transit flag without a merchant starts an unpriced trip")
        let duplicate = ride(28, card: " TEST  Card ", amount: 0)
        let retained = try deliver(duplicate)
        try require(retained.id == first.id && retained.merchant == "BUS/MRT" && retained.date == start,
                    "A delayed zero callback with a merchant enriches the blank original without changing the time")
        try require(try deliver(ride(90, merchant: "SimplyGo")).id == first.id, "Known MRT aliases merge up to 90 seconds")
        try require(try deliver(ride(40, card: "Second")).tapKind == .tapIn, "A different card starts its own trip")
        try require(try deliver(ride(40, currency: "USD")).tapKind == .tapIn, "Different currencies stay separate")
        try require(try deliver(ride(60, amount: 3)).status == .posted, "A real fare is never swallowed")
        try require(try deliver(ride(200, merchant: "Cafe", amount: 5, transit: false)).status == .posted,
                    "An ordinary purchase does not end an open trip")
        let exit = try deliver(ride(900, merchant: "SMRT", amount: 0))
        try require(exit.tapKind == .tapOut && exit.status == .farePending && exit.amount == nil,
                    "After midnight only the exit needs a fare")
        try require(try deliver(ride(908, merchant: nil, transit: false)).id == exit.id,
                    "A missing merchant and flag do not create a second exit")
        let interval = DateInterval(start: start, duration: 1800)
        let pending = SpendingSummary(entries: [retained, exit], interval: interval)
        try require(pending.totals.isEmpty && pending.categories.isEmpty && pending.pendingCount == 1,
                    "No phantom spending or open fare for an entrance")
        let csv = LedgerCSV.export([retained, exit])
        try require(csv.contains("Tap In") && csv.contains("Tap Out") && csv.contains("车费待确认"), "Export the tap direction and state")
        let settled = LedgerEntry(id: exit.id, date: exit.date, card: exit.card, merchant: exit.merchant, amount: 2.05,
                                  currency: "SGD", location: nil, isTransit: true, source: .shortcut, tapKind: .tapOut)
        try store.update(settled)
        let paid = SpendingSummary(entries: [retained, settled], interval: interval)
        try require(paid.totals == [.init(currency: "SGD", amount: 2.05)] && paid.pendingCount == 0,
                    "Only the confirmed exit contributes to spending")
        try require(try deliver(ride(1200)).tapKind == .tapIn, "A settled exit closes the trip")
        try require(try deliver(ride(1500, merchant: nil, transit: false)).tapKind == .tapOut,
                    "Use the previous entrance to recognize a blank exit on this card")
        try require(try deliver(ride(1800, merchant: "Cafe", transit: false)).status == .needsAmount,
                    "Named non-transit merchants with missing amounts remain ordinary")
        try require(try deliver(ride(11_000, card: "Second")).tapKind == .tapIn, "An old unmatched entrance expires")
        let mixed = try deliver(ride(12, card: "Third", merchant: "Rail", amount: 0, transit: false))
        let flagged = try deliver(ride(44, card: "Third", merchant: "Rail"))
        try require(mixed.id == flagged.id && flagged.status == .tapIn,
                    "Only the blank amount triggered the user's transit rule, and it arrived second")
        let anonymous = try deliver(ride(50, card: nil, merchant: nil))
        try require(try deliver(ride(65, card: nil, merchant: nil, amount: 0)).id == anonymous.id,
                    "Explicitly flagged taps can merge even without merchant or card fields")
        try require(try deliver(ride(1000, card: nil, merchant: nil)).status == .farePending,
                    "An explicitly flagged anonymous exit can close an anonymous entrance")
        let snapshot = root.appendingPathComponent("journeys-backup.sqlite")
        try store.snapshot(to: snapshot)
        let restored = LedgerStore(url: root.appendingPathComponent("journeys-restored.sqlite"))
        _ = try restored.restore(from: snapshot)
        try require(try restored.entries() == store.entries(), "Backup restores directions, amounts and automatic flags")
        try require(try deliver(duplicate, to: restored).id == first.id, "Merged IDs survive restore")
        try require(try deliver(ride(11_300, card: "Second"), to: restored).status == .farePending,
                    "Continue a journey on a restored device")

        let delayed = LedgerStore(url: root.appendingPathComponent("delayed.sqlite"))
        let later = try deliver(ride(600), to: delayed)
        _ = try deliver(ride(0), to: delayed)
        try require(try delayed.entries().first { $0.id == later.id }?.status == .farePending,
                    "A delayed entrance corrects a previously inferred direction")
        let corrected = LedgerEntry(id: later.id, date: later.date, card: later.card, merchant: later.merchant,
                                    amount: nil, currency: "SGD", location: nil, isTransit: true,
                                    source: .shortcut, tapKind: .tapIn)
        try delayed.update(corrected)
        _ = try deliver(ride(230), to: delayed)
        try require(try delayed.entries().contains(corrected), "A manual direction is never overwritten by a late arrival")
        try require(try deliver(ride(800), to: delayed).tapKind == .tapOut, "The next tap respects a manually corrected entrance")

        let parallel = LedgerStore(url: root.appendingPathComponent("concurrent-taps.sqlite"))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for offset in [0, 14, 20, 720, 730, 734] {
                group.addTask {
                    _ = try deliver(ride(Double(offset), merchant: offset == 14 ? nil : "MRT",
                                         amount: offset.isMultiple(of: 3) ? .zero : nil), to: parallel)
                }
            }
            try await group.waitForAll()
        }
        try require(try parallel.entries().map(\.status) == [.farePending, .tapIn],
                    "Concurrent callbacks with independent UUIDs leave exactly one entrance and one exit")

        let legacy = LedgerStore(url: root.appendingPathComponent("journeys-v4.sqlite"))
        let old = [ride(0), ride(22, merchant: nil), ride(630)]
        for item in old { _ = try legacy.capture(item) }
        var handle: OpaquePointer?
        try require(sqlite3_open(legacy.url.path, &handle) == SQLITE_OK, "Open a version-four fixture")
        defer { sqlite3_close(handle) }
        try require(sqlite3_exec(handle, """
            ALTER TABLE ledger DROP COLUMN tap_kind;
            ALTER TABLE ledger DROP COLUMN automatic_tap;
            PRAGMA user_version = 4;
            """, nil, nil, nil) == SQLITE_OK, "Prepare a version-four fixture")
        let upgraded = LedgerStore(url: root.appendingPathComponent("restored-v4.sqlite"))
        _ = try upgraded.restore(from: legacy.url)
        for ledger in [upgraded, legacy] {
            let rows = try ledger.entries()
            try require(rows == old.reversed() && LedgerEntry.suspectedDuplicates(in: rows) == Set(old.prefix(2).map(\.id)),
                        "Upgrading v4 preserves historical amounts and flags ambiguous duplicates for review")
        }
    }

    private static func checkTransitUpgrade(in root: URL) throws {
        let legacy = LedgerStore(url: root.appendingPathComponent("transit-version-three.sqlite"))
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        func tap(_ offset: TimeInterval, amount: Decimal? = nil, source: LedgerEntry.Source = .shortcut,
                 review: LedgerEntry.DuplicateReview = .unreviewed) -> LedgerEntry {
            LedgerEntry(date: start.addingTimeInterval(offset), card: nil, merchant: nil, amount: amount, currency: "SGD",
                        location: nil, isTransit: false, source: source, duplicateReview: review)
        }
        let first = tap(0)
        let second = tap(4)
        let differentTap = tap(8)
        let manuallyKept = tap(2, review: .keep)
        let manuallyEntered = tap(2, source: .manual)
        let paid = tap(1, amount: 3)
        for entry in [first, second, differentTap, manuallyKept, manuallyEntered, paid] {
            _ = try legacy.capture(entry)
        }
        var handle: OpaquePointer?
        let opened = sqlite3_open(legacy.url.path, &handle)
        defer { sqlite3_close(handle) }
        try require(opened == SQLITE_OK, "Open the version-three fixture")
        let downgraded = sqlite3_exec(handle, "ALTER TABLE ledger DROP COLUMN tap_kind; ALTER TABLE ledger DROP COLUMN automatic_tap; DROP TABLE transit_replays; PRAGMA user_version = 3;", nil, nil, nil)
        try require(downgraded == SQLITE_OK, "Prepare the version-three fixture")
        let restored = LedgerStore(url: root.appendingPathComponent("transit-from-v3.sqlite"))
        _ = try restored.restore(from: legacy.url)
        for store in [legacy, restored] {
            let rows = try store.entries()
            try require(Set(rows.map(\.id)) == [first.id, differentTap.id, manuallyKept.id, manuallyEntered.id, paid.id],
                        "Upgrade and restore remove only the later matching pending capture")
            try require(rows.first { $0.id == first.id }?.status == .transitPending,
                        "Upgrade and restore classify the retained tap as pending transit")
            let replay = try store.captureShortcut(second, time: .init(date: second.date, source: .shortcutDate), hasExplicitID: true)
            try require(replay.entry.id == first.id, "The removed duplicate's ID points to the retained tap")
        }
    }

    private static func checkCaptureHistory(in root: URL) throws {
        let store = LedgerStore(url: root.appendingPathComponent("history.sqlite"))
        try require(try store.captureHistory().isEmpty, "An install with no captures starts with empty history")
        let runID = UUID()
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        for offset in 0...ShortcutCaptureLog.retentionLimit {
            var event = ShortcutCaptureLog(id: UUID(), runID: runID, receivedAt: base.addingTimeInterval(Double(offset)),
                                          transactionTime: base, timeSource: .shortcutDate, inputs: [.date],
                                          transitEvidence: .missingMerchantAndFare)
            try store.saveCaptureLog(event)
            event.outcome = .matchedReplay
            try store.saveCaptureLog(event)
        }
        let events = try store.captureHistory()
        try require(events.count == ShortcutCaptureLog.retentionLimit && events.last?.receivedAt == base.addingTimeInterval(1),
                    "History keeps the latest invocations, counting each once")
        try require(events.allSatisfy { $0.runID == runID && $0.outcome == .matchedReplay && $0.inputs == [.date] },
                    "History retains the run ID, present fields, and final result")
        let snapshot = root.appendingPathComponent("history-backup.sqlite")
        try store.snapshot(to: snapshot)
        let restored = LedgerStore(url: root.appendingPathComponent("history-restored.sqlite"))
        _ = try restored.restore(from: snapshot)
        try require(try restored.captureHistory().isEmpty, "Capture diagnostics stay out of ledger backups")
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

    private static func checkMerchantCategories(in root: URL) throws {
        let store = LedgerStore(url: root.appendingPathComponent("categories.sqlite"))
        let first = entry(merchant: "Common Man Coffee", amount: 12, category: .food)
        _ = try store.capture(first, learnCategory: true)
        let next = entry(merchant: "  COMMON  MAN coffee  ", amount: 15)
        try require(try store.capture(next).category == .food, "Apply an explicit rule to a normalized merchant name")
        try require(try store.capture(entry(merchant: "Common Man Coffee - East", amount: 8)).category == .uncategorized,
                    "Merchant branches keep separate rules")

        try store.update(first.categorized(as: .shopping), learnCategory: true)
        try store.update(next.categorized(as: .food))
        _ = try store.capture(first, learnCategory: true)
        try require(try store.entries().first { $0.id == next.id }?.category == .food,
                    "Changing the default does not rewrite older entries")
        let future = entry(merchant: "Common Man Coffee", amount: 3)
        try require(try store.capture(future).category == .shopping,
                    "Untouched edits and retried captures do not replace the latest explicit choice")

        let backup = root.appendingPathComponent("category-backup.sqlite")
        try store.snapshot(to: backup)
        let restored = LedgerStore(url: root.appendingPathComponent("category-restored.sqlite"))
        _ = try restored.restore(from: backup)
        try require(try restored.capture(entry(merchant: "Common Man Coffee", amount: 5)).category == .shopping,
                    "Backup retains the rule even when older entries have conflicting categories")

        let legacyURL = root.appendingPathComponent("categories-version-two.sqlite")
        let legacy = LedgerStore(url: legacyURL)
        _ = try legacy.capture(entry(merchant: "Cafe", amount: 2, category: .food))
        _ = try legacy.capture(entry(merchant: "CAFE ", amount: 3, category: .food))
        _ = try legacy.capture(entry(merchant: "Mixed Store", amount: 10, category: .shopping))
        _ = try legacy.capture(entry(merchant: "Mixed Store", amount: 5, category: .groceries))
        var handle: OpaquePointer?
        let opened = sqlite3_open(legacyURL.path, &handle)
        defer { sqlite3_close(handle) }
        try require(opened == SQLITE_OK, "Open the version-two fixture")
        let downgraded = sqlite3_exec(handle, "ALTER TABLE ledger DROP COLUMN tap_kind; ALTER TABLE ledger DROP COLUMN automatic_tap; DROP TABLE transit_replays; DROP TABLE merchant_categories; PRAGMA user_version = 2;",
                                      nil, nil, nil)
        try require(downgraded == SQLITE_OK, "Prepare a version-two database without stored rules")
        let fromV2 = LedgerStore(url: root.appendingPathComponent("categories-v2-restored.sqlite"))
        _ = try fromV2.restore(from: legacyURL)
        for candidate in [legacy, fromV2] {
            try require(try candidate.merchantCategories() == ["cafe": .food],
                        "Migration and older backups seed matching categories and skip conflicts")
        }
    }

    private static func checkCapturedPaymentTimes() throws {
        let formatter = ISO8601DateFormatter()
        let minuteBefore = formatter.date(from: "2026-12-06T12:22:00+08:00")!
        let evening = formatter.date(from: "2026-12-06T23:22:00+08:00")!
        let received = formatter.date(from: "2026-12-06T12:23:00+08:00")!

        let fallback = CapturedPaymentTime.resolve(iso8601: nil, shortcutDate: evening, receivedAt: received)
        try require(fallback == .init(date: received, source: .received),
                    "23:22 received at 12:23 uses the receipt time as a fallback without guessing the hour")

        for transaction in [minuteBefore, received] {
            let resolved = CapturedPaymentTime.resolve(iso8601: nil, shortcutDate: transaction, receivedAt: received)
            try require(resolved == .init(date: transaction, source: .shortcutDate),
                        "Valid 12:22 and 12:23 dates keep their original instant and source")
        }

        let explicitOffset = CapturedPaymentTime.resolve(
            iso8601: "2026-12-06T12:22:00.125+08:00", shortcutDate: evening, receivedAt: received
        )
        try require(explicitOffset == .init(date: minuteBefore.addingTimeInterval(0.125), source: .iso8601),
                    "A valid explicit offset takes priority over an invalid date")

        let futureISO = CapturedPaymentTime.resolve(
            iso8601: "2026-12-06T23:22:00+08:00", shortcutDate: minuteBefore, receivedAt: received
        )
        try require(futureISO == .init(date: minuteBefore, source: .shortcutDate),
                    "A future ISO string cannot override a valid transaction date")

        let validEvening = CapturedPaymentTime.resolve(
            iso8601: nil, shortcutDate: evening, receivedAt: evening.addingTimeInterval(60)
        )
        try require(validEvening == .init(date: evening, source: .shortcutDate), "A valid evening transaction keeps its original time")

        let missingOffset = CapturedPaymentTime.resolve(
            iso8601: "2026-12-06T12:22:00", shortcutDate: nil, receivedAt: received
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
        let ranked = SpendingSummary(entries: records + [
            entry(merchant: "Shop", amount: 15, date: first, category: .shopping),
            entry(merchant: "Bus Refund", amount: -7, date: first, category: .transport)
        ], interval: todayOnly)
        try require(ranked.rankedCategories(currency: "SGD") == [
            .init(category: .shopping, amount: 15), .init(category: .food, amount: 10),
            .init(category: .transport, amount: -7)
        ], "Bars rank net spending descending and keep currencies separate")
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
