import Foundation

@main
enum LedgerChecks {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = LedgerStore(url: root.appendingPathComponent("source.sqlite"))
        let zeroFare = entry(merchant: "BUS/MRT", amount: .zero, transit: true)
        let blankFare = entry(merchant: "SimplyGo", amount: nil, transit: true)
        let coffee = entry(merchant: "Cafe, \"Daily\"", amount: Decimal(string: "12.35"))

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
        try require(try restored.restore(from: snapshot) == 2, "Restore merges exactly the missing IDs")
        try require(try restored.restore(from: snapshot) == 0, "Importing twice is safe")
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
        print("Passed ledger checks for amounts, MRT, concurrent capture, SQLite snapshot and restore, and CSV.")
    }

    private static func entry(merchant: String, amount: Decimal?, transit: Bool = false) -> LedgerEntry {
        LedgerEntry(date: Date(timeIntervalSince1970: 1_789_000_000), card: "Test card", merchant: merchant,
                    amount: amount, currency: "SGD", location: "1.2837, 103.8607",
                    isTransit: transit, source: .shortcut)
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw CheckFailure(message: message) }
    }
}

private struct CheckFailure: Error {
    let message: String
}
