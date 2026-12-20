import CryptoKit
import Foundation

struct TransitTap: Hashable {
    static let duplicateWindow: TimeInterval = 90
    static let incompleteWindow: TimeInterval = 5
    static let journeyWindow: TimeInterval = 3 * 60 * 60

    private let card: String?
    private let merchant: String?
    private let currency: String?

    init?(_ entry: LedgerEntry) {
        guard entry.duplicateReview == .unreviewed, entry.source == .shortcut, !entry.zeroConfirmed,
              entry.amount == nil || entry.amount == .zero,
              entry.isTransit || entry.category == .uncategorized else {
            return nil
        }
        card = LedgerEntry.merchantKey(entry.card)
        merchant = LedgerEntry.merchantKey(entry.merchant)
        currency = entry.currency
    }

    static func matches(_ a: LedgerEntry, _ b: LedgerEntry) -> Bool {
        guard let left = Self(a), let right = Self(b), left.card == right.card,
              left.currency == right.currency else { return false }
        let elapsed = abs(a.date.timeIntervalSince(b.date))
        // Anonymous, unconfirmed callbacks alone are weak evidence of a second delivery.
        guard a.isTransit || b.isTransit else {
            return a.isPossibleTransit && b.isPossibleTransit && elapsed <= incompleteWindow && left == right
        }
        // The Shortcut may flag only the blank callback and leave the zero one unflagged.
        if (!a.isTransit && a.merchant != nil) || (!b.isTransit && b.merchant != nil) {
            return left.card != nil && left.merchant == right.merchant && elapsed <= duplicateWindow
        }
        if left.card == nil && (left.merchant == nil || right.merchant == nil) && !(a.isTransit && b.isTransit) {
            return elapsed <= incompleteWindow
        }
        guard elapsed <= duplicateWindow else { return false }
        return left.merchant == right.merchant || left.merchant == nil || right.merchant == nil ||
            (LedgerEntry.looksLikeTransit(a.merchant) && LedgerEntry.looksLikeTransit(b.merchant))
    }

    static func sameJourneyAccount(_ a: LedgerEntry, _ b: LedgerEntry) -> Bool {
        guard a.currency == b.currency else { return false }
        let card = LedgerEntry.merchantKey(a.card)
        guard card == LedgerEntry.merchantKey(b.card) else { return false }
        return card != nil || LedgerEntry.merchantKey(a.merchant) == LedgerEntry.merchantKey(b.merchant)
    }
}

/// Pending shortcut captures with identical original payment data may be repeat deliveries.
struct ShortcutReplayKey: Hashable {
    private let fields: [String?]

    init?(_ entry: LedgerEntry) {
        guard entry.source == .shortcut, entry.status == .transitPending || entry.isPossibleTransit else { return nil }
        fields = [String(entry.date.timeIntervalSince1970.bitPattern), entry.card, entry.merchant,
                  entry.amount.map(LedgerEntry.text(for:)), entry.currency, entry.location, entry.isTransit ? "1" : "0"]
    }

    func recordID(for time: CapturedPaymentTime) -> String? {
        guard time.source == .shortcutDate || time.source == .iso8601,
              time.date.timeIntervalSince1970.truncatingRemainder(dividingBy: 60) != 0 else { return nil }

        // Keep this encoding stable so retries reuse the ID even after the ledger entry is edited.
        var input = Data("TapTrail shortcut replay v1".utf8)
        for field in fields {
            if let field {
                input.append(contentsOf: "\(field.utf8.count):".utf8)
                input.append(contentsOf: field.utf8)
            } else {
                input.append(contentsOf: "-:".utf8)
            }
        }
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80 // UUID version 8
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])).uuidString
    }
}

struct ShortcutCaptureLog: Codable, Identifiable, Sendable {
    static let retentionLimit = 20

    enum Input: String, Codable, Sendable {
        case date, iso8601, card, merchant, amount, currency, location, transit, recordID

        var title: String {
            switch self {
            case .date: "日期"
            case .iso8601: "ISO 8601 时间"
            case .card: "卡片"
            case .merchant: "商户"
            case .amount: "金额"
            case .currency: "币种"
            case .location: "地点"
            case .transit: "交通标记"
            case .recordID: "记录 ID"
            }
        }
    }

    enum Outcome: String, Codable, Sendable {
        case received, inserted, reusedID, matchedReplay, mergedTransit, failed

        var title: String {
            switch self {
            case .received: "已收到 · 等待保存"
            case .inserted: "已新增记录"
            case .reusedID: "已按记录 ID 复用"
            case .matchedReplay: "已复用重复送达的交易"
            case .mergedTransit: "已合并重复刷卡记录"
            case .failed: "保存失败"
            }
        }
    }

    enum TransitEvidence: String, Codable, Sendable {
        case shortcutFlag, merchantName, missingMerchantAndFare, none

        var title: String {
            switch self {
            case .shortcutFlag: "快捷指令确认交通"
            case .merchantName: "识别到交通商户"
            case .missingMerchantAndFare: "缺少商户和有效金额，可能是交通"
            case .none: "无交通线索"
            }
        }
    }

    let id: UUID
    let runID: UUID?
    let receivedAt: Date
    let transactionTime: Date?
    let timeSource: CapturedPaymentTime.Source
    let inputs: [Input]
    let transitEvidence: TransitEvidence
    var outcome: Outcome = .received
    var failure: String? = nil
}
