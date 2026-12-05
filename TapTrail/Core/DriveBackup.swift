import Foundation

actor DriveBackup {
    private let defaults = UserDefaults.standard
    private let bookmarkKey = "backupFolderBookmark"
    private let nameKey = "backupFolderName"
    private let identifierKey = "backupInstallationID"
    private let revisionKey = "lastBackupRevision"
    private let dateKey = "lastBackupDate"

    var folderName: String? { defaults.string(forKey: nameKey) }
    var lastBackup: Date? { defaults.object(forKey: dateKey) as? Date }

    func selectFolder(_ folder: URL) throws {
        guard folder.startAccessingSecurityScopedResource() else { throw BackupError.access }
        defer { folder.stopAccessingSecurityScopedResource() }
        let bookmark = try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: bookmarkKey)
        defaults.set(folder.lastPathComponent, forKey: nameKey)
        defaults.removeObject(forKey: revisionKey)
        defaults.removeObject(forKey: dateKey)
    }

    func writeIfNeeded(force: Bool = false) throws -> Date? {
        guard let bookmark = defaults.data(forKey: bookmarkKey) else { return nil }
        let store = try LedgerStore.local()
        let revision = try store.revision()
        guard revision > 0 else { return nil }
        var stale = false
        let folder = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard folder.startAccessingSecurityScopedResource() else { throw BackupError.access }
        defer { folder.stopAccessingSecurityScopedResource() }
        if stale {
            let bookmark = try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            defaults.set(bookmark, forKey: bookmarkKey)
        }

        let identifier = defaults.string(forKey: identifierKey).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(identifier.uuidString, forKey: identifierKey)
        let target = folder.appendingPathComponent("TapTrail-\(identifier.uuidString).sqlite")
        if !force, defaults.object(forKey: revisionKey) as? Int64 == revision,
           FileManager.default.fileExists(atPath: target.path) {
            return lastBackup
        }
        let scratch = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let snapshot = scratch.appendingPathComponent("Backup.sqlite")
        try store.snapshot(to: snapshot)

        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: target, options: .forReplacing,
                                                         error: &coordinationError) { coordinatedURL in
            result = Result {
                try Data(contentsOf: snapshot, options: .mappedIfSafe).write(to: coordinatedURL, options: .atomic)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw BackupError.access }
        try result.get()
        let saved = Date.now
        defaults.set(revision, forKey: revisionKey)
        defaults.set(saved, forKey: dateKey)
        return saved
    }

    func restore(from file: URL) throws -> LedgerStore.RestoreResult {
        guard file.startAccessingSecurityScopedResource() else { throw BackupError.access }
        defer { file.stopAccessingSecurityScopedResource() }
        let scratch = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let localFile = scratch.appendingPathComponent("Restore.sqlite")

        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: file, options: [],
                                                         error: &coordinationError) { coordinatedURL in
            result = Result { try FileManager.default.copyItem(at: coordinatedURL, to: localFile) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw BackupError.access }
        try result.get()
        return try LedgerStore.local().restore(from: localFile)
    }

    private func makeScratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}

private enum BackupError: LocalizedError {
    case access

    var errorDescription: String? { "无法访问所选文件或文件夹，请在「文件」中确认后重新选择。" }
}
