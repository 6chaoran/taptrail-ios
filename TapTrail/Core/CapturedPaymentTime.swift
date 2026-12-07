import Foundation

struct CapturedPaymentTime: Equatable {
    enum Source: String, Codable, Sendable {
        case iso8601, shortcutDate, correctedAMPM, received, existing

        var title: String {
            switch self {
            case .iso8601: "带时区的交易时间"
            case .shortcutDate: "快捷指令传入的日期"
            case .correctedAMPM: "旧版上午／下午校正（请核对）"
            case .received: "收到动作时间（暂记）"
            case .existing: "账本已有记录"
            }
        }
    }

    let date: Date
    let source: Source

    static func resolve(
        iso8601: String?,
        shortcutDate: Date?,
        receivedAt: Date
    ) -> Self {
        if let exact = parseISO8601(iso8601), exact <= receivedAt {
            return Self(date: exact, source: .iso8601)
        }
        if let shortcutDate, shortcutDate <= receivedAt {
            return Self(date: shortcutDate, source: .shortcutDate)
        }
        return Self(date: receivedAt, source: .received)
    }

    private static func parseISO8601(_ input: String?) -> Date? {
        guard let input = LedgerEntry.clean(input),
              input.range(
                of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})$"#,
                options: .regularExpression
              ) != nil else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = input.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return formatter.date(from: input)
    }
}
