import Foundation
import Observation

@MainActor @Observable
final class LedgerModel {
    private let drive = DriveBackup()
    private var readGeneration = 0
    private(set) var entries: [LedgerEntry] = []
    private(set) var suspectedIDs: Set<String> = []
    private(set) var folderName: String?
    private(set) var lastBackup: Date?
    private(set) var backupError: String?
    private(set) var lastCapture: Date?
    private(set) var lastAttempt: Date?
    private(set) var lastCaptureError: String?
    private(set) var backupBusy = false
    var errorMessage: String?
    var restoreMessage: String?

    func refresh() async {
        await reloadEntries()
        let defaults = UserDefaults.standard
        lastCapture = defaults.object(forKey: "lastShortcutSuccess") as? Date
        lastAttempt = defaults.object(forKey: "lastShortcutAttempt") as? Date
        lastCaptureError = defaults.string(forKey: "lastShortcutError")
        folderName = await drive.folderName
        lastBackup = await drive.lastBackup
        if folderName != nil { await backup() }
    }

    func save(_ entry: LedgerEntry, editing: Bool) async throws {
        try await Task.detached {
            let store = try LedgerStore.local()
            if editing { try store.update(entry) }
            else { _ = try store.capture(entry) }
        }.value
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
        guard !backupBusy else { return }
        backupBusy = true
        defer { backupBusy = false }
        do {
            lastBackup = try await drive.writeIfNeeded(force: force)
            backupError = nil
        } catch {
            backupError = error.localizedDescription
        }
    }

    func restore(_ url: URL) async {
        do {
            let count = try await drive.restore(from: url)
            restoreMessage = count == 0 ? "这个备份没有需要补入的记录。" : "恢复了 \(count) 笔记录。"
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func reloadEntries() async {
        readGeneration += 1
        let generation = readGeneration
        let result = await Task.detached {
            let entries = try LedgerStore.local().entries()
            return (entries, LedgerEntry.suspectedDuplicates(in: entries))
        }.result
        guard generation == readGeneration else { return }
        switch result {
        case .success(let (entries, suspected)):
            self.entries = entries
            suspectedIDs = suspected
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }
}
