import SwiftUI

struct EntryEditor: View {
    let entry: LedgerEntry?
    let suspectedDuplicate: Bool
    let save: (LedgerEntry) async throws -> Void
    let delete: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @State private var date: Date
    @State private var merchant: String
    @State private var card: String
    @State private var location: String
    @State private var amount: String
    @State private var currency: String
    @State private var transit: Bool
    @State private var confirmZero: Bool
    @State private var duplicateReview: LedgerEntry.DuplicateReview
    @State private var category: LedgerEntry.Category
    @State private var isSaving = false
    @State private var confirmingDeletion = false
    @State private var errorMessage: String?

    init(
        entry: LedgerEntry?,
        suspectedDuplicate: Bool,
        save: @escaping (LedgerEntry) async throws -> Void,
        delete: @escaping (String) async throws -> Void
    ) {
        self.entry = entry
        self.suspectedDuplicate = suspectedDuplicate
        self.save = save
        self.delete = delete
        _date = State(initialValue: entry?.date ?? .now)
        _merchant = State(initialValue: entry?.merchant ?? "")
        _card = State(initialValue: entry?.card ?? "")
        _location = State(initialValue: entry?.location ?? "")
        _amount = State(initialValue: entry?.amount.map(LedgerEntry.text(for:)) ?? "")
        _currency = State(initialValue: entry == nil ? LedgerSettings.currency : entry?.currency ?? "")
        _transit = State(initialValue: entry?.isTransit ?? false)
        _confirmZero = State(initialValue: entry?.zeroConfirmed ?? false)
        _duplicateReview = State(initialValue: entry?.duplicateReview ?? .unreviewed)
        _category = State(initialValue: entry?.category ?? .uncategorized)
    }

    private var parsedAmount: Decimal? {
        if let original = entry?.amount, amount == LedgerEntry.text(for: original) { return original }
        return LedgerEntry.parseAmount(amount, locale: locale)
    }

    private var valid: Bool {
        (LedgerEntry.clean(amount) == nil || parsedAmount != nil) &&
        (LedgerEntry.clean(currency) == nil || LedgerEntry.currencyCode(currency) != nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("交易详情") {
                    DatePicker("日期时间", selection: $date)
                    LabeledContent("账本时区", value: LedgerTimeZone.offsetLabel(for: date, in: timeZone))
                    TextField("商户", text: $merchant)
                    TextField("卡片别名", text: $card)
                    TextField("地点", text: $location)
                    Picker("消费类别", selection: $category) {
                        ForEach(LedgerEntry.Category.allCases, id: \.self) { category in
                            Text(category.title).tag(category)
                        }
                    }
                }
                Section {
                    TextField("金额（可留空）", text: $amount)
                        .keyboardType(.numbersAndPunctuation)
                    TextField("币种代码", text: $currency)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Toggle("交通交易", isOn: $transit)
                    if parsedAmount == .zero {
                        Toggle("确认实际金额是零", isOn: $confirmZero)
                    }
                } header: {
                    Text("入账")
                } footer: {
                    if !valid {
                        Text("请输入有效金额和币种代码，例如 12.50 和 SGD。")
                    } else if transit && (parsedAmount == nil || (parsedAmount == .zero && !confirmZero)) {
                        Text("这笔交通交易会先保留为待结算。账单出金额后，可以回来补填。")
                    }
                }
                if suspectedDuplicate || entry?.duplicateReview == .exclude || entry?.duplicateReview == .keep {
                    Section {
                        Picker("处理方式", selection: $duplicateReview) {
                            ForEach(LedgerEntry.DuplicateReview.allCases, id: \.self) { review in
                                Text(review.title).tag(review)
                            }
                        }
                    } header: {
                        Text("重复检查")
                    } footer: {
                        Text("标为重复的记录会保留在账本中，并从月度合计扣除。")
                    }
                }
                if entry != nil {
                    Section {
                        Button(role: .destructive) {
                            confirmingDeletion = true
                        } label: {
                            Label("删除记录", systemImage: "trash")
                        }
                    }
                }
            }
            .disabled(isSaving)
            .onChange(of: transit) { _, isTransit in
                if isTransit, category == .uncategorized { category = .transport }
            }
            .navigationTitle(entry == nil ? "手动记一笔" : "交易详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await saveEntry() } }
                        .disabled(!valid || isSaving)
                }
            }
            .alert("操作失败", isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
            .confirmationDialog("删除这笔记录？", isPresented: $confirmingDeletion, titleVisibility: .visible) {
                Button("删除记录", role: .destructive) { Task { await deleteEntry() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后，这笔消费会从交易列表和消费汇总中移除。")
            }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func saveEntry() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        let updated = LedgerEntry(
            id: entry?.id ?? UUID().uuidString, date: date, card: card, merchant: merchant,
            amount: parsedAmount, currency: currency, location: location, isTransit: transit,
            zeroConfirmed: confirmZero, source: entry?.source ?? .manual, duplicateReview: duplicateReview,
            category: category
        )
        do {
            try await save(updated)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteEntry() async {
        guard let entry, !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            try await delete(entry.id)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
