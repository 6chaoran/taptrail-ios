import SwiftUI

struct LedgerView: View {
    let model: LedgerModel
    @Environment(\.scenePhase) private var phase
    @Environment(\.calendar) private var calendar
    @State private var showingSettings = false
    @State private var editor: EditorRoute?
    @State private var filter = LedgerFilter.all

    private var visibleEntries: [LedgerEntry] {
        switch filter {
        case .all: model.entries
        case .uncategorized: model.entries.filter { $0.category == .uncategorized }
        case .pending: pendingEntries
        }
    }

    private var pendingEntries: [LedgerEntry] {
        model.entries.filter { entry in
            model.suspectedIDs.contains(entry.id) || entry.status.needsAttention
        }
    }

    private var monthTotals: [SpendingSummary.Total] {
        SpendingSummary(entries: model.entries, interval: calendar.dateInterval(of: .month, for: .now)).totals
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 23) {
                    NavigationLink {
                        SpendingSummaryView(model: model)
                    } label: {
                        summary
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("打开消费汇总")
                    Picker("交易筛选", selection: $filter) {
                        Text("全部").tag(LedgerFilter.all)
                        Text("未分类").tag(LedgerFilter.uncategorized)
                        Text("待处理（\(pendingEntries.count)）").tag(LedgerFilter.pending)
                    }
                    .pickerStyle(.segmented)
                    history
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await model.refresh() }
            .background(TapPalette.ink)
            .navigationTitle("滴账")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(TapPalette.ink, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("设置", systemImage: "gearshape") { showingSettings = true }
                        .labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("手动记一笔", systemImage: "plus") { editor = .new }
                        .labelStyle(.iconOnly)
                }
            }
        }
        .task { await model.refresh() }
        .onChange(of: phase) { _, newPhase in
            if newPhase == .active { Task { await model.refresh() } }
        }
        .sheet(isPresented: $showingSettings) { SettingsView(model: model) }
        .sheet(item: $editor) { route in
            EntryEditor(
                entry: route.entry, suspectedDuplicate: model.suspectedIDs.contains(route.id),
                merchantCategories: model.merchantCategories
            ) { entry, learnCategory in
                try await model.save(entry, editing: route.entry != nil, learnCategory: learnCategory)
            } delete: { id in
                try await model.delete(id: id)
            }
        }
        .alert("操作失败", isPresented: Binding(
            get: { model.errorMessage != nil && !showingSettings },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var summary: some View {
        let totals = monthTotals
        return VStack(alignment: .leading, spacing: 13) {
            HStack {
                Label("本月已入账", systemImage: "wave.3.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(TapPalette.azure)
                Spacer(minLength: 8)
                Text(Date.now, format: .dateTime.year().month().using(calendar))
                    .font(.footnote)
                    .foregroundStyle(TapPalette.faded)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TapPalette.faded)
                    .accessibilityHidden(true)
            }
            if totals.isEmpty {
                Text("暂无入账")
                    .font(.title2.weight(.semibold))
                    .padding(.vertical, 8)
            } else {
                ForEach(totals) { total in
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            totalAmount(total)
                            currencyCode(total.currency)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            totalAmount(total)
                            currencyCode(total.currency)
                        }
                    }
                }
            }
        }
        .padding(21)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TapPalette.surface, in: RoundedRectangle(cornerRadius: 24))
    }

    private func totalAmount(_ total: SpendingSummary.Total) -> some View {
        Text(total.amount.formatted(.currency(code: total.currency)))
            .font(.system(.largeTitle, design: .rounded, weight: .semibold))
            .monospacedDigit()
    }

    private func currencyCode(_ code: String) -> some View {
        Text(code)
            .font(.caption.monospaced().weight(.semibold))
            .foregroundStyle(TapPalette.azure)
    }

    private var history: some View {
        let days = Dictionary(grouping: visibleEntries) { calendar.startOfDay(for: $0.date) }
        return LazyVStack(alignment: .leading, spacing: 18) {
            if visibleEntries.isEmpty {
                ContentUnavailableView(
                    filter.emptyMessage,
                    systemImage: filter == .all ? "receipt" : "checkmark.circle",
                    description: filter == .all ? Text("在快捷指令中添加「记录 Apple Pay 消费」，或手动记一笔。") : nil
                )
                .padding(.vertical, 22)
            } else {
                ForEach(days.keys.sorted(by: >), id: \.self) { day in
                    VStack(alignment: .leading, spacing: 9) {
                        Text(day, format: .dateTime.month(.abbreviated).day().using(calendar))
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        let entries = days[day, default: []]
                        LazyVStack(spacing: 0) {
                            ForEach(entries) { entry in
                                Button { editor = .existing(entry) } label: { entryRow(entry) }
                                    .buttonStyle(.plain)
                                    .accessibilityHint("编辑交易详情")
                                if entry.id != entries.last?.id { Divider().padding(.horizontal, 13) }
                            }
                        }
                        .background(TapPalette.surface, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
            }
        }
    }

    private func entryRow(_ entry: LedgerEntry) -> some View {
        let status = entry.status
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: entry.category.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(TapPalette.azure)
                .frame(width: 37, height: 37)
                .background(TapPalette.ink, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    entryDetails(entry)
                    Spacer(minLength: 0)
                    entryAmount(entry, status: status, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 7) {
                    entryDetails(entry)
                    entryAmount(entry, status: status, alignment: .leading)
                }
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func entryDetails(_ entry: LedgerEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.merchant ?? (entry.tapKind == .regular ? "未知商户" : "交通刷卡"))
                .font(.subheadline.weight(.semibold))
            if entry.tapKind != .regular {
                Text(entry.tapKind.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TapPalette.azure)
            }
            Text(entry.category.title)
                .font(.caption)
                .foregroundStyle(entry.category == .uncategorized ? TapPalette.azure : TapPalette.faded)
            if let card = entry.card { Text(card).font(.caption2).foregroundStyle(TapPalette.faded) }
        }
    }

    private func entryAmount(_ entry: LedgerEntry, status: LedgerEntry.Status,
                             alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 4) {
            if status == .tapIn {
                Text("N/A").font(.subheadline.weight(.medium)).foregroundStyle(TapPalette.faded)
            } else if let amount = entry.amount, status != .farePending {
                Text(entry.currency.map { amount.formatted(.currency(code: $0)) } ?? LedgerEntry.text(for: amount))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
            }
            if status != .posted && status != .tapIn {
                Text(status.title).font(.caption.weight(.medium)).foregroundStyle(TapPalette.amber)
            }
            if entry.isPossibleTransit && status != .excludedDuplicate {
                Text("可能是交通").font(.caption).foregroundStyle(TapPalette.faded)
            }
            if model.suspectedIDs.contains(entry.id) {
                Text("疑似重复").font(.caption.weight(.medium)).foregroundStyle(TapPalette.amber)
            }
            Text(entry.date, format: .dateTime.hour().minute().using(calendar))
                .font(.caption.monospacedDigit())
                .foregroundStyle(TapPalette.faded)
        }
    }
}

private enum LedgerFilter: Hashable {
    case all, uncategorized, pending

    var emptyMessage: String {
        switch self {
        case .all: "还没有消费记录"
        case .uncategorized: "没有未分类的交易"
        case .pending: "没有待处理的交易"
        }
    }
}

private enum EditorRoute: Identifiable {
    case new
    case existing(LedgerEntry)

    var id: String { entry?.id ?? "new" }

    var entry: LedgerEntry? {
        if case .existing(let entry) = self { return entry }
        return nil
    }
}

private extension LedgerEntry.Category {
    var icon: String {
        switch self {
        case .uncategorized: "creditcard"
        case .food: "cup.and.saucer"
        case .transport: "tram"
        case .groceries: "cart"
        case .shopping: "bag"
        case .entertainment: "ticket"
        case .bills: "doc.text"
        case .travel: "airplane"
        case .other: "ellipsis"
        }
    }
}
