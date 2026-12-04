import AppKit
import StrataArchives

@MainActor final class ArchivePasswordPrompt: NSObject {
    private var alert: NSAlert?
    private var continuation: CheckedContinuation<String?, Never>?

    static func makeAlert(_ challenge: ArchivePasswordSession.Challenge, confirmation: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Archive Password")
        let instructions = String(localized: "Enter the password for “\(challenge.name)”.")
        alert.informativeText = challenge.retrying ? ArchiveReadError.password.localizedDescription + "\n" + instructions : instructions
        alert.addButton(withTitle: confirmation)
        alert.addButton(withTitle: String(localized: "Cancel"))
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.setAccessibilityLabel(String(localized: "Archive Password"))
        alert.accessoryView = field
        ThemeStyle.bind(alert.window)
        return alert
    }

    func request(_ challenge: ArchivePasswordSession.Challenge, in window: NSWindow?, confirmation: String) async -> String? {
        guard let window, window.isVisible, continuation == nil, !Task.isCancelled else { return nil }
        let alert = Self.makeAlert(challenge, confirmation: confirmation)
        guard let field = alert.accessoryView as? NSSecureTextField else { return nil }
        self.alert = alert
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(parentWillClose(_:)), name: NSWindow.willCloseNotification, object: window)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                alert.beginSheetModal(for: window) { [weak self, weak alert] response in
                    guard let self, self.alert === alert else { return }
                    let answer = response == .alertFirstButtonReturn ? field.stringValue : nil
                    field.stringValue = ""
                    self.finish(answer)
                }
                alert.window.makeFirstResponder(field)
            }
        } onCancel: {
            Task { @MainActor [weak self, weak alert] in
                guard let self, self.alert === alert else { return }
                cancel()
            }
        }
    }

    @objc private func parentWillClose(_ notification: Notification) { cancel() }

    func cancel() {
        guard let alert else { return }
        let window = alert.window
        // Detach the continuation first: ending the sheet can synchronously call its completion.
        finish(nil)
        window.sheetParent?.endSheet(window, returnCode: .cancel)
        window.orderOut(nil)
    }

    private func finish(_ value: String?) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        (alert?.accessoryView as? NSSecureTextField)?.stringValue = ""
        let continuation = continuation
        self.continuation = nil
        alert = nil
        continuation?.resume(returning: value)
    }
}
