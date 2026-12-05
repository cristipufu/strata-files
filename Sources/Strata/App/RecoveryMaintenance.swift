import AppKit

/// The app owns one pass at a time. Mounting a volume during a pass schedules a fresh look after it finishes.
final class RecoveryMaintenance: NSObject {
    private static let interval: TimeInterval = 3600
    private let recovery: ReplacementRecovery
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var checkAgain = false
    private var unresolved: [URL] = []
    private var reported: Set<URL> = []

    init(recovery: ReplacementRecovery) { self.recovery = recovery }

    isolated deinit { timer?.invalidate(); task?.cancel() }

    func start() {
        guard timer == nil else { return }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(check),
                                                         name: NSWorkspace.didMountNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(presentUnresolved),
                                               name: NSWindow.didBecomeMainNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        check()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        task?.cancel()
        task = nil
        checkAgain = false
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func check() {
        guard task == nil else { checkAgain = true; return }
        task = Task { [weak self, recovery] in
            let paths = await recovery.expire()
            guard !Task.isCancelled, let self else { return }
            task = nil
            unresolved = paths
            reported.formIntersection(paths)
            presentUnresolved()
            if checkAgain { checkAgain = false; check() }
        }
    }

    @objc private func presentUnresolved() {
        let pending = unresolved.filter { !reported.contains($0) }
        guard !pending.isEmpty, let window = NSApp.mainWindow, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Check these recovery files before retrying the transfer.")
        alert.informativeText = pending.map(\.path).joined(separator: "\n")
        alert.addButton(withTitle: String(localized: "OK"))
        reported.formUnion(pending)
        alert.beginSheetModal(for: window, completionHandler: nil)
    }
}
