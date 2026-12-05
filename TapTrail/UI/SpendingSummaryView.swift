import SwiftUI

struct SpendingSummaryView: View {
    let model: LedgerModel
    @Environment(\.calendar) private var calendar
    @State private var range = Period.thisMonth
    @State private var start = Date.now
    @State private var end = Date.now
    @State private var category: LedgerEntry.Category?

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
                        LabeledContent(total.currency) { amount(total) }
                    }
                }
            } header: {
                Text("消费合计")
            } footer: {
                if report.pendingCount > 0 {
                    Text("有 \(report.pendingCount) 笔待处理。合计按已入账金额计算，退款以负数扣减。")
                } else {
                    Text("合计按已入账金额计算，退款以负数扣减。")
                }
            }

            if category == nil, !report.categories.isEmpty {
                Section("类别明细") {
                    ForEach(report.categories) { group in
                        LabeledContent(group.category.title) {
                            VStack(alignment: .trailing, spacing: 3) {
                                ForEach(group.totals) { total in
                                    amount(total)
                                }
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(TapPalette.ink)
        .navigationTitle("消费汇总")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func amount(_ total: SpendingSummary.Total) -> some View {
        Text(total.amount.formatted(.currency(code: total.currency)))
            .foregroundStyle(TapPalette.mint)
            .monospacedDigit()
    }
}
