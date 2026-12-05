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

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let defaults = UserDefaults.standard
        defaults.set(Date.now, forKey: "lastShortcutAttempt")
        do {
            let id: String
            if let requestID = LedgerEntry.clean(requestID) {
                guard let uuid = UUID(uuidString: requestID) else { throw CaptureError.invalidID }
                id = uuid.uuidString
            } else {
                id = UUID().uuidString
            }

            let decimalAmount: Decimal? = amount.flatMap { value in
                guard value.isFinite else { return nil }
                return Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX"))
            }
            let entry = LedgerEntry(
                id: id, date: date ?? .now, card: card, merchant: merchant, amount: decimalAmount,
                currency: LedgerEntry.clean(currency) ?? LedgerSettings.currency, location: location,
                isTransit: transit || LedgerEntry.looksLikeTransit(merchant), source: .shortcut
            )
            let saved = try LedgerStore.local().capture(entry)
            defaults.set(Date.now, forKey: "lastShortcutSuccess")
            defaults.removeObject(forKey: "lastShortcutError")
            return .result(value: saved.id)
        } catch {
            defaults.set(error.localizedDescription, forKey: "lastShortcutError")
            throw error
        }
    }
}

private enum CaptureError: LocalizedError {
    case invalidID

    var errorDescription: String? { "记录 ID 必须是 UUID。也可以留空，由滴账生成。" }
}
