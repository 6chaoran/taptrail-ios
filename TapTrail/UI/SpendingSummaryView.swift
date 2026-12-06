import SwiftUI

struct SpendingSummaryView: View {
    let model: LedgerModel
    @Environment(\.calendar) private var calendar
    @State private var range = Period.thisMonth
    @State private var start = Date.now
    @State private var end = Date.now
    @State private var category: LedgerEntry.Category?
    @State private var selectedCurrency: String?

    private enum Period: String, CaseIterable {
        case thisMonth = "本月"
        case lastMonth = "上月"
        case custom = "自选日期"
    }

    private var interval: DateInterval? {
        switch range {
        case .thisMonth:
            return calendar.dateInterval(of: .month, for: .now)
        case .lastMonth:
            guard let thisMonth = calendar.dateInterval(of: .month, for: .now),
                  let previousMonth = calendar.date(byAdding: .month, value: -1, to: thisMonth.start) else { return nil }
            return calendar.dateInterval(of: .month, for: previousMonth)
        case .custom:
            return SpendingSummary.days(from: start, through: end, calendar: calendar)
        }
    }

    var body: some View {
        let report = SpendingSummary(entries: model.entries, interval: interval, category: category)
        Form {
            Section {
                Picker("日期范围", selection: $range) {
                    ForEach(Period.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                if range == .custom {
                    DatePicker("开始日期", selection: $start, in: ...end, displayedComponents: .date)
                    DatePicker("结束日期", selection: $end, in: start..., displayedComponents: .date)
                }
                Picker("消费类别", selection: $category) {
                    Text("全部类别").tag(nil as LedgerEntry.Category?)
                    ForEach(LedgerEntry.Category.allCases, id: \.self) { category in
                        Text(category.title).tag(Optional(category))
                    }
                }
            } footer: {
                if let interval, let lastDay = calendar.date(byAdding: .day, value: -1, to: interval.end) {
                    let day = Date.FormatStyle.dateTime.year().month().day().using(calendar)
                    Text("\(interval.start.formatted(day)) 至 \(lastDay.formatted(day))")
                }
            }

            Section {
                if report.totals.isEmpty {
                    Text("这段时间暂无已入账消费").foregroundStyle(.secondary)
                } else {
                    ForEach(report.totals) { total in
                        LabeledContent(total.currency) {
                            Text(total.amount.formatted(.currency(code: total.currency)))
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(TapPalette.azure)
                                .monospacedDigit()
                        }
                    }
                }
            } header: {
                Text("净消费")
            } footer: {
                if report.pendingCount > 0 {
                    Text("有 \(report.pendingCount) 笔待处理。合计按已入账金额计算，退款以负数扣减。")
                } else {
                    Text("合计按已入账金额计算，退款以负数扣减。")
                }
            }

            let currencies = report.totals.map(\.currency)
            if let currency = currencies.contains(selectedCurrency ?? "") ? selectedCurrency : currencies.first {
                Section("按类别") {
                    if currencies.count > 1 {
                        Picker("图表币种", selection: Binding(
                            get: { currency }, set: { selectedCurrency = $0 }
                        )) {
                            ForEach(currencies, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    categoryChart(report.rankedCategories(currency: currency), currency: currency)
                        .listRowBackground(TapPalette.surface)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(TapPalette.ink)
        .navigationTitle("消费汇总")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func categoryChart(_ rows: [SpendingSummary.RankedCategory], currency: String) -> some View {
        let upper = NSDecimalNumber(decimal: max(0, rows.first?.amount ?? 0)).doubleValue
        let lower = NSDecimalNumber(decimal: min(0, rows.last?.amount ?? 0)).doubleValue
        let span = upper - lower
        return VStack(alignment: .leading, spacing: 16) {
            ForEach(rows) { row in
                let amount = row.amount.formatted(.currency(code: currency))
                let value = NSDecimalNumber(decimal: row.amount).doubleValue
                VStack(spacing: 7) {
                    LabeledContent(row.category.title) {
                        Text(amount).foregroundStyle(.primary).monospacedDigit()
                    }
                    if span > 0 {
                        GeometryReader { geometry in
                            let scale = geometry.size.width / span
                            ZStack(alignment: .leading) {
                                Capsule().fill(TapPalette.ink)
                                Capsule()
                                    .fill(value < 0 ? TapPalette.faded : TapPalette.azure)
                                    .frame(width: abs(value) * scale)
                                    .offset(x: (min(value, 0) - lower) * scale)
                                if lower < 0, upper > 0 {
                                    Rectangle().fill(TapPalette.faded.opacity(0.6))
                                        .frame(width: 1)
                                        .offset(x: -lower * scale)
                                }
                            }
                        }
                        .frame(height: 8)
                        .accessibilityHidden(true)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.category.title)
                .accessibilityValue(amount)
            }
        }
        .padding(.vertical, 5)
    }
}
