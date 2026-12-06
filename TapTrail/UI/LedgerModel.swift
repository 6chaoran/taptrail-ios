import Foundation
import Observation

@MainActor @Observable
final class LedgerModel {
    private let drive = DriveBackup()
    private var readGeneration = 0
    private var backupRequested = false
    private(set) var entries: [LedgerEntry] = []
    private(set) var suspectedIDs: Set<String> = []
    private(set) var merchantCategories: [String: LedgerEntry.Category] = [:]
    private(set) var folderName: String?
    private(set) var lastBackup: Date?
    private(set) var backupError: String?
    private(set) var lastCapture: Date?
    private(set) var lastAttempt: Date?
    private(set) var lastShortcutTransactionTime: Date?
    private(set) var lastShortcutTimeSource: CapturedPaymentTime.Source?
    private(set) var lastCaptureError: String?
    private(set) var backupBusy = false
    var errorMessage: String?
    var restoreMessage: String?

    func refresh() async {
        await reloadEntries()
        let defaults = UserDefaults.standard
        lastCapture = defaults.object(forKey: "lastShortcutSuccess") as? Date
        lastAttempt = defaults.object(forKey: "lastShortcutAttempt") as? Date
        lastShortcutTransactionTime = defaults.object(forKey: "lastShortcutTransactionTime") as? Date
        lastShortcutTimeSource = defaults.string(forKey: "lastShortcutTimeSource")
            .flatMap(CapturedPaymentTime.Source.init(rawValue:))
        lastCaptureError = defaults.string(forKey: "lastShortcutError")
        folderName = await drive.folderName
        lastBackup = await drive.lastBackup
        if folderName != nil { await backup() }
    }

    func save(_ entry: LedgerEntry, editing: Bool, learnCategory: Bool) async throws {
        try await Task.detached {
            let store = try LedgerStore.local()
            if editing { try store.update(entry, learnCategory: learnCategory) }
            else { _ = try store.capture(entry, learnCategory: learnCategory) }
        }.value
        await reloadEntries()
        Task { await backup() }
    }

    func delete(id: String) async throws {
        try await Task.detached { try LedgerStore.local().delete(id: id) }.value
        await reloadEntries()
        Task { await backup() }
    }

    func chooseFolder(_ folder: URL) async {
        do {
            try await drive.selectFolder(folder)
            folderName = await drive.folderName
            lastBackup = await drive.lastBackup
            await backup(force: true)
        } catch {
            backupError = error.localizedDescription
        }
    }

    func backup(force: Bool = false) async {
        guard !backupBusy else {
            backupRequested = true
            return
        }
        backupBusy = true
        defer { backupBusy = false }
        var forceWrite = force
        repeat {
            backupRequested = false
            do {
                lastBackup = try await drive.writeIfNeeded(force: forceWrite)
                backupError = nil
            } catch {
                backupError = error.localizedDescription
            }
            forceWrite = false
        } while backupRequested
    }

    func restore(_ url: URL) async {
        do {
            let result = try await drive.restore(from: url)
            if result.removed > 0 {
                restoreMessage = "恢复了 \(result.inserted) 笔记录，同步移除了 \(result.removed) 笔已删除记录。"
            } else {
                restoreMessage = result.inserted == 0 ? "账本已包含此备份中的记录。" : "恢复了 \(result.inserted) 笔记录。"
            }
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func reloadEntries() async {
        readGeneration += 1
        let generation = readGeneration
        let result = await Task.detached {
            let store = try LedgerStore.local()
            let entries = try store.entries()
            return (entries, LedgerEntry.suspectedDuplicates(in: entries), try store.merchantCategories())
        }.result
        guard generation == readGeneration else { return }
        switch result {
        case .success(let (entries, suspected, categories)):
            self.entries = entries
            suspectedIDs = suspected
            merchantCategories = categories
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }
}
