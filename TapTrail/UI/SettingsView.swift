import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    let model: LedgerModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.calendar) private var calendar
    @AppStorage(LedgerSettings.currencyKey) private var currency = LedgerSettings.initialCurrency
    @AppStorage(LedgerTimeZone.settingsKey) private var timeZone = LedgerTimeZone.system
    @State private var currencyDraft = LedgerSettings.currency
    @State private var showingImporter = false
    @State private var pick: Pick = .folder
    @State private var showingExporter = false
    @State private var csv = CSVDocument()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("币种代码", text: $currencyDraft)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .onSubmit(saveCurrency)
                    if let code = LedgerEntry.currencyCode(currencyDraft), code != currency {
                        Button("设为 \(code)") { saveCurrency() }
                    }
                } header: {
                    Text("默认币种")
                } footer: {
                    Text("当前为 \(currency)。快捷指令未提供币种时使用此设置。")
                }
                Section {
                    Picker("账本时区", selection: $timeZone) {
                        ForEach(LedgerTimeZone.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    LabeledContent("当前时差", value: LedgerTimeZone.offsetLabel(for: .now, in: timeZone.timeZone))
                } footer: {
                    Text("交易显示、日期编辑、消费汇总和 CSV 的账本时间会使用这个时区。")
                }
                Section {
                    Button {
                        pick = .folder
                        showingImporter = true
                    } label: {
                        Label(model.folderName == nil ? "选择 iCloud Drive 文件夹" : "更换备份文件夹",
                              systemImage: "folder")
                    }
                    .disabled(model.backupBusy)
                    if let folder = model.folderName {
                        LabeledContent("备份位置", value: folder)
                        if let date = model.lastBackup {
                            LabeledContent("最近写入备份", value: formatted(date))
                        }
                        Button {
                            Task { await model.backup(force: true) }
                        } label: {
                            Label("立即备份", systemImage: "icloud.and.arrow.up")
                        }
                        .disabled(model.backupBusy)
                    }
                    if let error = model.backupError {
                        Text(error).font(.footnote).foregroundStyle(TapPalette.amber)
                    }
                    Button {
                        pick = .restore
                        showingImporter = true
                    } label: {
                        Label("从 SQLite 备份恢复", systemImage: "icloud.and.arrow.down")
                    }
                    .disabled(model.backupBusy)
                } header: {
                    Text("iCloud Drive")
                } footer: {
                    Text("在「文件」里选择 iCloud Drive 中的文件夹。备份包含消费记录和删除状态。换机时请选择最新的备份文件。")
                }
                Section("快捷指令") {
                    LabeledContent("最近一次收到动作", value: formatted(model.lastAttempt))
                    LabeledContent("最近一次保存", value: formatted(model.lastCapture))
                    if let date = model.lastShortcutTransactionTime {
                        LabeledContent("最近写入的交易时间", value: formatted(date))
                    }
                    if let source = model.lastShortcutTimeSource {
                        LabeledContent("交易时间来源", value: source.title)
                    }
                    if let error = model.lastCaptureError {
                        Text(error).font(.footnote).foregroundStyle(TapPalette.amber)
                    }
                    NavigationLink("接收记录") { ShortcutHistoryView() }
                }
                Section {
                    Button {
                        csv = CSVDocument(text: LedgerCSV.export(model.entries, timeZone: timeZone.timeZone))
                        showingExporter = true
                    } label: {
                        Label("导出 CSV", systemImage: "square.and.arrow.up")
                    }
                    .disabled(model.entries.isEmpty)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: pick == .folder ? [.folder] : [.data]) { result in
            let action = pick
            Task {
                do {
                    let url = try result.get()
                    switch action {
                    case .folder: await model.chooseFolder(url)
                    case .restore: await model.restore(url)
                    }
                } catch {
                    model.errorMessage = error.localizedDescription
                }
            }
        }
        .fileExporter(isPresented: $showingExporter, document: csv, contentType: .commaSeparatedText,
                      defaultFilename: "TapTrail") { result in
            if case .failure(let error) = result { model.errorMessage = error.localizedDescription }
        }
        .alert(model.errorMessage == nil ? "恢复完成" : "操作失败", isPresented: Binding(
            get: { model.errorMessage != nil || model.restoreMessage != nil },
            set: { if !$0 { model.errorMessage = nil; model.restoreMessage = nil } }
        )) {
            Button("好", role: .cancel) {
                model.errorMessage = nil
                model.restoreMessage = nil
            }
        } message: {
            Text(model.errorMessage ?? model.restoreMessage ?? "")
        }
    }

    private func formatted(_ date: Date?) -> String {
        date?.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().using(calendar)) ?? "无"
    }

    private func saveCurrency() {
        if let code = LedgerEntry.currencyCode(currencyDraft) {
            currency = code
            currencyDraft = code
        }
    }
}

private struct ShortcutHistoryView: View {
    @Environment(\.calendar) private var calendar
    @State private var history: [ShortcutCaptureLog]?
    @State private var failed = false

    var body: some View {
        List {
            if let history, !history.isEmpty {
                Section {
                    ForEach(history) { event in
                        DisclosureGroup {
                            LabeledContent("交易时间", value: event.transactionTime.map(formatted) ?? "未收到有效时间")
                            LabeledContent("时间来源", value: event.timeSource.title)
                            LabeledContent("收到的字段", value: event.inputs.isEmpty ? "无" : event.inputs.map(\.title).joined(separator: "、"))
                            LabeledContent("交通线索", value: event.transitEvidence.title)
                            if let runID = event.runID {
                                LabeledContent("调试运行 ID") {
                                    Text(runID.uuidString).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                            if let failure = event.failure {
                                Text(failure).foregroundStyle(TapPalette.amber)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(event.outcome.title)
                                Text(formatted(event.receivedAt)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("仅在本机保留最近 \(ShortcutCaptureLog.retentionLimit) 次调用的时间、字段是否存在及处理结果。")
                }
            } else if failed {
                ContentUnavailableView("无法读取接收记录", systemImage: "exclamationmark.circle")
            } else if history != nil {
                ContentUnavailableView("暂无接收记录", systemImage: "clock")
            } else {
                ProgressView()
            }
        }
        .navigationTitle("接收记录")
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            history = try await Task.detached { try LedgerStore.local().captureHistory() }.value
            failed = false
        } catch {
            history = nil
            failed = true
        }
    }

    private func formatted(_ date: Date) -> String {
        date.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().second()
            .secondFraction(.fractional(3)).using(calendar))
    }
}

private enum Pick { case folder, restore }

private struct CSVDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]
    var text = ""

    init(text: String = "") { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(("\u{FEFF}" + text).utf8))
    }
}
