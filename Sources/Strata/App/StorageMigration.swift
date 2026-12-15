import Foundation
import StrataFiles
import StrataQueue
import StrataTheme

/// The old name can belong to another application. Only authenticated records and recognized palettes
/// cross this boundary. In particular, editors must be able to keep saving to their original draft paths.
nonisolated struct StorageMigration {
    private static let completed = ".migrated-from-strata"
    private static let themesCopied = ".migrated-strata-themes"
    private static let historyLimit = 256 << 20
    private static let recordLimit = 1 << 20
    private let storage: SecureStorage.Context
    private let current: MigrationFolder

    static func prepare(_ storage: SecureStorage.Context) throws {
        let migration = try StorageMigration(storage: storage)
        try migration.run { error in
            NSLog("Strata Files will retry the storage upgrade at the next launch (error %ld).", (error as NSError).code)
        }
    }

    init(storage: SecureStorage.Context) throws {
        self.storage = storage
        current = try MigrationFolder(storage.directory)
        try checkDestination()
    }

    // The open descriptor survives a rename, but services will reopen the folder by path.
    // Recheck both before publishing a record and before handing the store to those services.
    private func checkDestination() throws {
        try current.checkStorageFolders(at: storage.directory,
                                        children: ["UploadJobs", "Uploads", "Replacements", "Remote Edits", "semantic"])
    }

    private func destinationFolder(_ name: String) throws -> MigrationFolder {
        try checkDestination()
        return try current.makeFolder(name)
    }

    func run(onIncomplete: (Error) throws -> Void = { throw $0 }) throws {
        guard let legacy = storage.legacyDirectory else { return }
        guard try !current.contains(Self.completed) else { return }
        // Never start services against a store another instance is still populating.
        try current.lock()
        defer { current.unlock() }
        guard try !current.contains(Self.completed) else { return }
        let imported = Result { try importRecords(from: legacy) }
        try checkDestination()
        do {
            try imported.get()
            try current.publish(Data(), named: Self.completed)
        } catch { try onIncomplete(error) }
    }

    private func importRecords(from legacy: URL) throws {
        if let old = try MigrationFolder.existing(legacy) {
            try independently([history, uploads, replacements, themes]) { migrate in
                try migrate(old)
            }
        }
    }

    /// A busy transfer or unreadable folder leaves the upgrade pending without hiding unrelated records.
    private func independently<Item>(_ items: [Item], _ migrate: (Item) throws -> Void) throws {
        var failure: Error?
        for item in items {
            do { try migrate(item) }
            catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    private func history(from old: MigrationFolder) throws {
        let name = OperationLog.fileName
        guard try !current.contains(name), let file = try old.file(name, limit: Self.historyLimit),
              let data = try storage.authenticatedContents(of: file.handle, named: name),
              OperationLog.decodedEntries(data) != nil else { return }
        try checkDestination()
        try file.move(to: current)
    }

    private func uploads(from old: MigrationFolder) throws {
        guard let jobs = try old.folder("UploadJobs") else { return }
        let receipts = try old.folder("Uploads")
        try independently(jobs.records()) { id in
            let name = id.uuidString
            guard let job = try jobs.file(name, limit: Self.recordLimit) else { return }
            defer { withExtendedLifetime(job) {} }
            try job.lock()
            guard let data = try storage.authenticatedContents(of: job.handle, named: "UploadJobs/" + name),
                  let ticket = UploadTicket.decode(data, id: id) else { return }
            let target = try destinationFolder("UploadJobs")
            guard try !target.contains(name) else { return }

            // A missing receipt is an unstarted upload. An unreadable one must never look unstarted.
            if let receipts, try receipts.contains(name) {
                guard let receipt = try receipts.file(name, limit: UploadJournal.receiptSizeLimit),
                      let data = try storage.authenticatedContents(of: receipt.handle, named: "Uploads/" + name),
                      UploadJournal.matches(data, source: ticket.fingerprint) else { return }
                try receipt.withCompanion(in: destinationFolder("Uploads")) { try job.move(to: target) }
            } else if try current.folder("Uploads")?.contains(name) != true {
                try job.move(to: target)
            }
        }
    }

    private func replacements(from old: MigrationFolder) throws {
        guard let records = try old.folder("Replacements") else { return }
        try independently(records.records()) { id in
            let name = id.uuidString
            guard let lease = try records.file(name + ".lock", limit: 0) else { return }
            defer { withExtendedLifetime(lease) {} }
            try lease.lock()
            guard let receipt = try records.file(name, limit: Self.recordLimit),
                  let data = try storage.authenticatedContents(of: receipt.handle, named: "Replacements/" + name),
                  ReplacementRecovery.recognizes(data, id: id) else { return }
            let target = try destinationFolder("Replacements")
            guard try !target.contains(name) else { return }
            try lease.withCompanion(in: target) { try receipt.move(to: target) }
        }
    }

    private func palettes(in folder: MigrationFolder) throws -> [ThemeCatalog.File] {
        var files: [ThemeCatalog.File] = []
        for name in try folder.names(endingIn: ".json", limit: ThemeCatalog.maximumEntries) {
            guard let file = try folder.file(name, limit: ThemeCatalog.maximumBytes),
                  let data = try FileRead.chunk(file.handle, upToCount: ThemeCatalog.maximumBytes + 1) else { continue }
            files.append((name, data))
        }
        return files
    }

    private func themes(from old: MigrationFolder) throws {
        guard try !current.contains(Self.themesCopied), let folder = try old.folder("Themes") else { return }
        let legacy = try palettes(in: folder)
        guard !legacy.isEmpty else { return }
        // Existing themes get first choice of display names and order as well as filenames.
        let existing = try current.folder("Themes").map(palettes) ?? []
        let accepted = ThemeCatalog.accepted(existing + legacy, besides: [.system] + ThemeCatalog.bundled)
        guard !accepted.files.isEmpty else { return }
        let target = try destinationFolder("Themes")
        for (name, data) in legacy where try accepted.files[name] == data && !target.contains(name) {
            try target.publish(data, named: name)
        }
        // Unlike the sealed records, the original themes remain editable. Retrying a busy transfer
        // must not bring back a palette the user has since removed.
        try current.publish(Data(), named: Self.themesCopied)
    }
}
