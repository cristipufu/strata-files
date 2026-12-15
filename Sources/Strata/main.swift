import AppKit
@_exported import StrataAI
@_exported import StrataDev
@_exported import StrataFiles
@_exported import StrataQueue
@_exported import StrataSearch
@_exported import StrataIndex
@_exported import StrataModel
@_exported import StrataPreviews
@_exported import StrataSupport
@_exported import StrataTheme

// AppKit's event loop must start outside a main-queue callback. Running it from the continuation
// of a top-level await can prevent the main queue from ever delivering the first window.
@MainActor private func prepareStorage() throws -> SecureStorage.Context {
    var prepared: Result<SecureStorage.Context, Error>?
    Task {
        prepared = await OwnThread.run {
            Result {
                let storage = try SecureStorage.useApplicationStorage(preparing: StorageMigration.prepare)
                // Open History here. Its first read can require both the Keychain and a large file.
                _ = OperationLog.shared
                return storage
            }
        }
        CFRunLoopStop(CFRunLoopGetMain())
    }
    while true {
        if let prepared { return try prepared.get() }
        CFRunLoopRun()
    }
}

if let storage = StorageStartup.open(prepare: prepareStorage, retry: StorageStartup.askToRetry) {
    runApplication(storage: storage)
}

@MainActor private func runApplication(storage: SecureStorage.Context) {
    Prefs.useApplicationPreferences()
    Sounds.useApplicationSounds()
    UserThemes.shared.useApplicationFolder(storage.themes)
    UserThemes.shared.rememberChoice(in: Prefs.shared.defaults)
    let app = NSApplication.shared
    CloudStore.shared.foldersShown = BrowserWindowController.foldersShown
    let delegate = AppDelegate(browserServices: .shared)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
