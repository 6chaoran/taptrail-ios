import AppIntents
import Foundation

struct RecordPaymentIntent: AppIntent {
    static let title: LocalizedStringResource = "记录 Apple Pay 消费"
    static let description = IntentDescription("把交易记入滴账。MRT 或 SimplyGo 的空金额与零元会保留为待结算。")
    static let openAppWhenRun = false
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }

    @Parameter(title: "交易日期时间") var date: Date?
    @Parameter(title: "卡片名称") var card: String?
    @Parameter(title: "商户名称") var merchant: String?
    @Parameter(title: "金额") var amount: Double?
    @Parameter(title: "币种代码（可选）") var currency: String?
    @Parameter(title: "地点文字（可选）") var location: String?
    @Parameter(title: "这是交通交易", default: false) var transit: Bool
    @Parameter(title: "记录 ID（可选）") var requestID: String?
    @Parameter(title: "交易时间 ISO 8601（可选）") var iso8601Date: String?
    @Parameter(title: "调试运行 ID（可选）") var debugRunID: String?

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let defaults = UserDefaults.standard
        let receivedAt = Date.now
        defaults.set(receivedAt, forKey: "lastShortcutAttempt")
        let requestID = LedgerEntry.clean(self.requestID)
        let requestUUID = requestID.flatMap(UUID.init(uuidString:))
        let time = CapturedPaymentTime.resolve(iso8601: iso8601Date, shortcutDate: date, receivedAt: receivedAt)
        let decimalAmount: Decimal? = amount.flatMap { value in
            guard value.isFinite else { return nil }
            return Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX"))
        }
        let transitMerchant = LedgerEntry.looksLikeTransit(merchant)
        let entry = LedgerEntry(
            id: (requestUUID ?? UUID()).uuidString, date: time.date, card: card, merchant: merchant,
            amount: decimalAmount, currency: LedgerEntry.clean(currency) ?? LedgerSettings.currency,
            location: location, isTransit: transit || transitMerchant, source: .shortcut
        )
        let evidence: ShortcutCaptureLog.TransitEvidence
        if transit { evidence = .shortcutFlag }
        else if transitMerchant { evidence = .merchantName }
        else if entry.isPossibleTransit { evidence = .missingMerchantAndFare }
        else { evidence = .none }

        let suppliedInputs: [(ShortcutCaptureLog.Input, Bool)] = [
            (.date, date != nil), (.iso8601, LedgerEntry.clean(iso8601Date) != nil),
            (.card, LedgerEntry.clean(card) != nil), (.merchant, LedgerEntry.clean(merchant) != nil),
            (.amount, amount != nil), (.currency, LedgerEntry.clean(currency) != nil),
            (.location, LedgerEntry.clean(location) != nil), (.transit, transit), (.recordID, requestID != nil)
        ]
        var log = ShortcutCaptureLog(
            id: UUID(), runID: LedgerEntry.clean(debugRunID).flatMap(UUID.init(uuidString:)),
            receivedAt: receivedAt, transactionTime: time.source == .received ? nil : time.date,
            timeSource: time.source, inputs: suppliedInputs.compactMap { $0.1 ? $0.0 : nil },
            transitEvidence: evidence
        )
        var store: LedgerStore?
        defer { try? store?.saveCaptureLog(log) }
        do {
            let ledger = try LedgerStore.local()
            store = ledger
            try? ledger.saveCaptureLog(log)
            guard requestID == nil || requestUUID != nil else { throw CaptureError.invalidID }
            let result = try ledger.captureShortcut(entry, time: time, hasExplicitID: requestID != nil)
            let saved = result.entry
            log.outcome = result.outcome
            let savedTimeSource = saved.date.timeIntervalSince1970 == time.date.timeIntervalSince1970
                ? time.source : .existing
            defaults.set(saved.date, forKey: "lastShortcutTransactionTime")
            defaults.set(savedTimeSource.rawValue, forKey: "lastShortcutTimeSource")
            defaults.set(Date.now, forKey: "lastShortcutSuccess")
            defaults.removeObject(forKey: "lastShortcutError")
            return .result(value: saved.id)
        } catch {
            log.outcome = .failed
            switch error {
            case CaptureError.invalidID: log.failure = "记录 ID 格式无效"
            case LedgerError.deletedRecord: log.failure = "匹配的记录已删除"
            default: log.failure = "账本写入失败"
            }
            defaults.set(error.localizedDescription, forKey: "lastShortcutError")
            throw error
        }
    }
}

private enum CaptureError: LocalizedError {
    case invalidID

    var errorDescription: String? { "记录 ID 必须是 UUID。也可以留空，由滴账生成。" }
}
