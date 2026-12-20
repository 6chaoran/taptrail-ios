import Foundation

struct LedgerEntry: Identifiable, Equatable, Sendable {
    let id: String
    let date: Date
    let card: String?
    let merchant: String?
    let amount: Decimal?
    let currency: String?
    let location: String?
    let isTransit: Bool
    let tapKind: TapKind
    let automaticTap: Bool
    let zeroConfirmed: Bool
    let source: Source
    let duplicateReview: DuplicateReview
    let category: Category

    enum Source: String, Sendable {
        case shortcut, manual
    }

    enum TapKind: String, CaseIterable, Sendable {
        case regular, tapIn, tapOut

        var title: String {
            switch self {
            case .regular: "普通交通"
            case .tapIn: "进站 · Tap In"
            case .tapOut: "出站 · Tap Out"
            }
        }
    }

    enum Category: String, CaseIterable, Sendable {
        case uncategorized, food, transport, groceries, shopping, entertainment, bills, travel, other

        var title: String {
            switch self {
            case .uncategorized: "未分类"
            case .food: "餐饮"
            case .transport: "交通"
            case .groceries: "超市与日用"
            case .shopping: "购物"
            case .entertainment: "娱乐"
            case .bills: "账单与订阅"
            case .travel: "旅行"
            case .other: "其他"
            }
        }
    }

    enum DuplicateReview: Int32, CaseIterable, Sendable {
        case unreviewed, keep, exclude

        var title: String {
            switch self {
            case .unreviewed: "待确认"
            case .keep: "保留这笔"
            case .exclude: "标为重复"
            }
        }
    }

    enum Status: String, CaseIterable, Sendable {
        case posted, tapIn, farePending, transitPending, needsAmount, needsCurrency, needsZeroConfirmation, excludedDuplicate

        var needsAttention: Bool {
            self != .posted && self != .tapIn && self != .excludedDuplicate
        }

        var title: String {
            switch self {
            case .posted: "已记账"
            case .tapIn: "已进站"
            case .farePending: "车费待确认"
            case .transitPending: "交通待结算"
            case .needsAmount: "待补金额"
            case .needsCurrency: "待确认币种"
            case .needsZeroConfirmation: "待确认零元"
            case .excludedDuplicate: "已标为重复"
            }
        }
    }

    var status: Status {
        if duplicateReview == .exclude { return .excludedDuplicate }
        if tapKind == .tapIn { return .tapIn }
        if isTransit && (amount == nil || (amount == .zero && !zeroConfirmed)) {
            return tapKind == .tapOut ? .farePending : .transitPending
        }
        guard let amount else { return .needsAmount }
        guard currency != nil else { return .needsCurrency }
        return amount == .zero && !zeroConfirmed ? .needsZeroConfirmation : .posted
    }

    var isPossibleTransit: Bool {
        source == .shortcut && !isTransit && merchant == nil &&
            (amount == nil || (amount == .zero && !zeroConfirmed))
    }

    init(
        id: String = UUID().uuidString,
        date: Date = .now,
        card: String?,
        merchant: String?,
        amount: Decimal?,
        currency: String?,
        location: String?,
        isTransit: Bool,
        zeroConfirmed: Bool = false,
        source: Source,
        duplicateReview: DuplicateReview = .unreviewed,
        category: Category? = nil,
        tapKind: TapKind = .regular,
        automaticTap: Bool = false
    ) {
        self.id = id
        self.date = date
        self.card = Self.clean(card)
        self.merchant = Self.clean(merchant)
        let kind = isTransit ? tapKind : .regular
        self.tapKind = kind
        self.automaticTap = automaticTap && kind != .regular && !zeroConfirmed && (amount == nil || amount == .zero)
        self.amount = kind == .tapIn ? nil : amount
        self.currency = Self.currencyCode(currency)
        self.location = Self.clean(location)
        self.isTransit = isTransit
        self.zeroConfirmed = self.amount == .zero && zeroConfirmed
        self.source = source
        self.duplicateReview = duplicateReview
        self.category = category ?? (isTransit ? .transport : .uncategorized)
    }

    static func suspectedDuplicates(in entries: [LedgerEntry]) -> Set<String> {
        struct Payment: Hashable {
            let merchant: String
            let card: String
            let amount: Decimal
            let currency: String
        }

        var previous: [Payment: LedgerEntry] = [:]
        var recentTaps: [LedgerEntry] = []
        var suspected: Set<String> = []
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            if TransitTap(entry) != nil {
                recentTaps.removeAll { entry.date.timeIntervalSince($0.date) > TransitTap.duplicateWindow }
                for match in recentTaps where TransitTap.matches(match, entry) {
                    suspected.insert(match.id)
                    suspected.insert(entry.id)
                }
                recentTaps.append(entry)
            }
            guard entry.source == .shortcut, !entry.isTransit, entry.status == .posted,
                  entry.duplicateReview == .unreviewed, let merchant = entry.merchant,
                  let card = entry.card, let amount = entry.amount, let currency = entry.currency else { continue }
            let payment = Payment(merchant: merchant.lowercased(), card: card.lowercased(),
                                  amount: amount, currency: currency)
            if let match = previous[payment], entry.date.timeIntervalSince(match.date) <= 90 {
                suspected.insert(match.id)
                suspected.insert(entry.id)
            }
            previous[payment] = entry
        }
        return suspected
    }

    static func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    static func merchantKey(_ merchant: String?) -> String? {
        clean(merchant)?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .lowercased().precomposedStringWithCanonicalMapping
    }

    func categorized(as category: Category) -> Self {
        Self(id: id, date: date, card: card, merchant: merchant, amount: amount, currency: currency,
             location: location, isTransit: isTransit, zeroConfirmed: zeroConfirmed, source: source,
             duplicateReview: duplicateReview, category: category, tapKind: tapKind, automaticTap: automaticTap)
    }

    static func currencyCode(_ value: String?) -> String? {
        guard let code = clean(value)?.uppercased(),
              Locale.Currency.isoCurrencies.contains(where: { $0.identifier == code }) else { return nil }
        return code
    }

    static func looksLikeTransit(_ merchant: String?) -> Bool {
        guard let merchant = clean(merchant) else { return false }
        return merchant.range(
            of: #"\b(?:s?mrt|simply\s*go|transit\s*link|bus/mrt)\b"#,
            options: [.caseInsensitive, .regularExpression]
        ) != nil
    }

    static func parseAmount(_ input: String, locale: Locale) -> Decimal? {
        guard let clean = clean(input) else { return nil }
        let separator = locale.decimalSeparator ?? "."
        let normalized = clean.replacingOccurrences(of: separator, with: ".")
        guard normalized.range(of: #"^[+-]?(?:[0-9]{1,18}(?:\.[0-9]{1,8})?|\.[0-9]{1,8})$"#,
                               options: .regularExpression) != nil else { return nil }
        return Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX"))
    }

    static func text(for amount: Decimal) -> String {
        NSDecimalNumber(decimal: amount).stringValue
    }
}

enum LedgerSettings {
    static let currencyKey = "defaultLedgerCurrency"
    static let initialCurrency = "SGD"

    static var currency: String {
        LedgerEntry.currencyCode(UserDefaults.standard.string(forKey: currencyKey)) ?? initialCurrency
    }
}

enum LedgerCSV {
    static func export(_ entries: [LedgerEntry], timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let header = [
            "日期时间 (UTC)", "卡片", "商户", "金额", "币种", "地点", "状态", "交通", "来源", "记录 ID",
            "类别", "账本时间（含时区偏移）", "交通类型"
        ]
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = .gmt
        let localFormatter = ISO8601DateFormatter()
        localFormatter.formatOptions = formatter.formatOptions
        localFormatter.timeZone = timeZone
        let records = entries.map { entry in
            [
                formatter.string(from: entry.date), safeText(entry.card), safeText(entry.merchant),
                entry.amount.map(LedgerEntry.text(for:)) ?? "", entry.currency ?? "",
                safeText(entry.location), entry.status.title, entry.isTransit ? "是" : "否",
                entry.source == .shortcut ? "快捷指令" : "手动", entry.id,
                entry.category.title, localFormatter.string(from: entry.date), entry.isTransit ? entry.tapKind.title : ""
            ]
        }
        return ([header] + records).map { row in
            row.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")
        }.joined(separator: "\r\n") + "\r\n"
    }

    private static func safeText(_ value: String?) -> String {
        guard let value else { return "" }
        let first = value.trimmingCharacters(in: .whitespacesAndNewlines).first
        guard let first, "=+-@".contains(first) else { return value }
        return "'" + value
    }
}
