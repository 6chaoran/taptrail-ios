import Foundation

enum LedgerTimeZone: String, CaseIterable {
    case system, singapore

    static let settingsKey = "ledgerTimeZone"

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .singapore: "新加坡（UTC+8）"
        }
    }

    var timeZone: TimeZone {
        switch self {
        case .system: .autoupdatingCurrent
        case .singapore: TimeZone(identifier: "Asia/Singapore") ?? TimeZone(secondsFromGMT: 8 * 3_600) ?? .gmt
        }
    }

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    static func offsetLabel(for date: Date, in timeZone: TimeZone) -> String {
        let offset = timeZone.secondsFromGMT(for: date)
        let minutes = abs(offset) / 60
        return String(format: "UTC%@%02d:%02d", offset < 0 ? "-" : "+", minutes / 60, minutes % 60)
    }
}

extension Date.FormatStyle {
    func using(_ calendar: Calendar) -> Self {
        var style = self
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return style
    }
}

struct SpendingSummary {
    struct Total: Identifiable, Equatable {
        let currency: String
        let amount: Decimal

        var id: String { currency }
    }

    struct CategoryTotal: Identifiable, Equatable {
        let category: LedgerEntry.Category
        let totals: [Total]

        var id: LedgerEntry.Category { category }
    }

    struct RankedCategory: Identifiable, Equatable {
        let category: LedgerEntry.Category
        let amount: Decimal

        var id: LedgerEntry.Category { category }
    }

    let totals: [Total]
    let categories: [CategoryTotal]
    let pendingCount: Int

    init(entries: [LedgerEntry], interval: DateInterval?, category: LedgerEntry.Category? = nil) {
        var totals: [String: Decimal] = [:]
        var grouped: [LedgerEntry.Category: [String: Decimal]] = [:]
        var pendingCount = 0
        if let interval {
            for entry in entries where entry.date >= interval.start && entry.date < interval.end {
                guard category == nil || category == entry.category else { continue }
                let status = entry.status
                if status == .posted, let currency = entry.currency, let amount = entry.amount {
                    totals[currency, default: .zero] += amount
                    grouped[entry.category, default: [:]][currency, default: .zero] += amount
                } else if status != .excludedDuplicate {
                    pendingCount += 1
                }
            }
        }
        self.totals = Self.sortedTotals(totals)
        self.categories = LedgerEntry.Category.allCases.compactMap { category in
            grouped[category].map { CategoryTotal(category: category, totals: Self.sortedTotals($0)) }
        }
        self.pendingCount = pendingCount
    }

    static func days(from start: Date, through end: Date, calendar: Calendar) -> DateInterval? {
        let firstDay = calendar.startOfDay(for: start)
        let lastDay = calendar.startOfDay(for: end)
        guard firstDay <= lastDay,
              let nextDay = calendar.date(byAdding: .day, value: 1, to: lastDay) else { return nil }
        return DateInterval(start: firstDay, end: nextDay)
    }

    func rankedCategories(currency: String) -> [RankedCategory] {
        categories.compactMap { group in
            group.totals.first { $0.currency == currency }.map {
                RankedCategory(category: group.category, amount: $0.amount)
            }
        }
        .sorted { left, right in
            if left.amount == right.amount { return left.category.rawValue < right.category.rawValue }
            return left.amount > right.amount
        }
    }

    private static func sortedTotals(_ values: [String: Decimal]) -> [Total] {
        values.sorted { $0.key < $1.key }.map { Total(currency: $0.key, amount: $0.value) }
    }
}
