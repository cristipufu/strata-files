import AppKit
import StrataModel

enum StorageStartup {
    static func open(prepare: () throws -> SecureStorage.Context, retry: (Error) -> Bool) -> SecureStorage.Context? {
        while true {
            do { return try prepare() }
            catch { guard retry(error) else { return nil } }
        }
    }

    static func askToRetry(_ error: Error) -> Bool {
        _ = NSApplication.shared
        return alert(for: error).runModal() == .alertFirstButtonReturn
    }

    static func alert(for error: Error) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Strata Files couldn’t open its data folder.")
        if (error as? POSIXError)?.code == .EAGAIN {
            alert.informativeText = String(localized: "Another copy of Strata Files is updating the folder. Wait for it to finish, then try again.")
        } else {
            alert.informativeText = error.localizedDescription
        }
        alert.addButton(withTitle: String(localized: "Retry"))
        alert.addButton(withTitle: String(localized: "Quit Strata Files")).keyEquivalent = "\u{1B}"
        return alert
    }
}
