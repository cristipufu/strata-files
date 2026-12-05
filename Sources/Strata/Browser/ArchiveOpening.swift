import StrataArchives
import AppKit

/// What opening an archive as a folder needs of the pane it's opened from: which navigation it's on, its window and
/// queue, and showing the copy, that it's opening, or Extract instead.
@MainActor protocol ArchiveOpeningPane: AnyObject {
    var archiveOpenRevision: Int { get }
    var commandWindow: NSWindow? { get }
    var isOnShow: () -> Bool { get }
    var archiveQueue: TransferQueue { get }
    func browseArchive(_ archive: URL)
    func showArchiveCopy(_ folder: URL)
    func showOpening(_ archive: URL?, stop: (() -> Void)?)
    func extractArchive(_ archive: URL)
}

/// Archives open like folders, the way Windows Explorer shows a zip: browse in, Quick Look, copy things out. The archive
/// is extracted once, safely, into Strata's caches (see `ArchiveCache`), and nothing inside is changed from Strata. A
/// second open of the same archive (a double double-click, the other pane) waits for the first instead of starting
/// over and deleting what it's making.
@MainActor final class ArchiveOpening {
    private struct Waiter {
        weak var pane: (any ArchiveOpeningPane)?
        let revision: Int
        let id = UUID()

        var current: (any ArchiveOpeningPane)? {
            guard let pane, pane.archiveOpenRevision == revision else { return nil }
            return pane
        }
    }

    private static var openings: [URL: ArchiveOpening] = [:]
    private let archive: URL
    private let folder: URL
    private var waiters: [Waiter] = []
    private weak var job: ArchiveJob?
    private var stoppedByLastWaiter = false

    private var activeWaiter: Waiter? { waiters.first { $0.current != nil } }

    /// Small archives can finish in the background after navigation, while their window is still open.
    private var queue: TransferQueue? {
        if let pane = activeWaiter?.current { return pane.archiveQueue }
        for waiter in waiters {
            if let pane = waiter.pane, FileAlerts.canStillAsk(in: pane.commandWindow) { return pane.archiveQueue }
        }
        return nil
    }

    private init(archive: URL, folder: URL) {
        self.archive = archive
        self.folder = folder
    }

    /// Unpacking more than this asks first.
    private static let largeArchive: Int64 = 2 << 30

    /// Whether opening an archive as a folder asks first: when it holds more than `largeArchive`, or when its survey ran
    /// into a limit after counting some of it, which says only that it holds at least that much.
    static func asksBeforeOpening(_ inspection: Archiver.Inspection) -> Bool {
        guard let atLeast = inspection.lowerBound else { return false }
        return inspection.complete ? atLeast > largeArchive : atLeast > 0
    }

    /// Shows what's in `archive` in `pane`: right away when its copy (`found`, read away from the main thread) is
    /// finished, otherwise once it's extracted. Big ones ask first.
    typealias Inspect = @Sendable (URL) async -> Archiver.Inspection
    typealias Confirm = @MainActor (URL, Archiver.Inspection, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void

    @discardableResult
    static func open(_ archive: URL, copy found: (folder: URL, finished: Bool)?, from pane: any ArchiveOpeningPane,
                     inspect: @escaping Inspect = { await Archiver.inspect($0) },
                     confirm: @escaping Confirm = confirmOpening) -> Task<Void, Never>? {
        if let found, found.finished || ArchiveCache.isFinished(found.folder) {
            pane.showArchiveCopy(found.folder)
            return nil
        }
        guard let folder = found?.folder, ArchiveKind(fileName: archive.lastPathComponent) != nil else {
            if let window = pane.commandWindow, FileAlerts.canStillAsk(in: window) { showUnreadable(archive, in: window) }
            return nil
        }
        if let opening = openings[folder] {
            opening.join(pane)
            return nil
        }
        let opening = ArchiveOpening(archive: archive, folder: folder)
        openings[folder] = opening
        opening.join(pane)
        return Task {
            let inspection = await inspect(archive)
            if asksBeforeOpening(inspection), !(await opening.confirmBrowse(inspection, confirm: confirm)) {
                opening.finish()
                return
            }
            guard let queue = opening.queue else { opening.finish(); return }
            await opening.unpack(on: queue)
        }
    }

    private func join(_ pane: any ArchiveOpeningPane) {
        waiters.removeAll { $0.current == nil || $0.pane === pane }
        let waiter = Waiter(pane: pane, revision: pane.archiveOpenRevision)
        waiters.append(waiter)
        showProgress(to: waiter)
    }

    private func showProgress(to waiter: Waiter) {
        guard let pane = waiter.current else { return }
        guard job != nil, !stoppedByLastWaiter else { return pane.showOpening(archive, stop: nil) }
        pane.showOpening(archive) { [weak self] in self?.stop(waiter) }
    }

    private func stop(_ waiter: Waiter) {
        guard waiter.current != nil, waiters.contains(where: { $0.id == waiter.id }) else { return }
        detach(waiter)
        if activeWaiter == nil {
            stoppedByLastWaiter = true
            job?.cancel()
        }
    }

    private func detach(_ waiter: Waiter) {
        waiters.removeAll { $0.id == waiter.id }
        waiter.current?.showOpening(nil, stop: nil)
    }

    /// The answer belongs to the pane that saw the sheet. Another waiting pane can make its own decision. A tab in the
    /// background is asked nothing but keeps waiting, so it still gets the copy a pane on show opens.
    private func confirmBrowse(_ inspection: Archiver.Inspection, confirm: Confirm) async -> Bool {
        while let waiter = waiters.first(where: { $0.current?.isOnShow() == true }) {
            let response = await withCheckedContinuation { continuation in
                guard let window = waiter.current?.commandWindow, FileAlerts.canStillAsk(in: window),
                      window.attachedSheet == nil else { return continuation.resume(returning: NSApplication.ModalResponse.cancel) }
                confirm(archive, inspection, window) { continuation.resume(returning: $0) }
            }
            guard let pane = waiter.current, FileAlerts.canStillAsk(in: pane.commandWindow) else {
                detach(waiter)
                continue
            }
            if response == .alertFirstButtonReturn { return true }
            detach(waiter)
            if response == .alertSecondButtonReturn { waiter.current?.extractArchive(archive) }
        }
        return false
    }

    private static func showUnreadable(_ archive: URL, in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = String(localized: "“\(archive.lastPathComponent)” couldn’t be opened.")
        alert.informativeText = String(localized: "It can’t be read.")
        FileAlerts.present(alert, in: window) { _ in }
    }

    /// A big archive asks before it's unpacked into Strata's caches: Open, Extract (next to it) or Cancel.
    private static func confirmOpening(_ archive: URL, _ inspection: Archiver.Inspection, in window: NSWindow,
                                       completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let size = ByteCountFormatter.string(fromByteCount: inspection.bytes, countStyle: .file)
        let alert = NSAlert()
        alert.messageText = inspection.complete
            ? String(localized: "“\(archive.lastPathComponent)” holds \(size).", comment: "An archive, then its unpacked size (“5 GB”)")
            : String(localized: "“\(archive.lastPathComponent)” holds at least \(size).",
                     comment: "An archive, then the least its unpacked size can be (“5 GB”): counting it didn’t finish")
        alert.informativeText = String(localized: "Opening it as a folder unpacks all of it into Strata’s caches first. Extract puts it next to the archive instead.")
        alert.addButton(withTitle: String(localized: "Open", comment: "Alert button: open the archive as a folder"))
        alert.addButton(withTitle: String(localized: "Extract", comment: "Alert button: unpack the archive next to it"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let close = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak alert] _ in
            MainActor.assumeIsolated {
                guard let sheet = alert?.window else { return }
                sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
            }
        }
        alert.beginSheetModal(for: window) { response in
            NotificationCenter.default.removeObserver(close)
            completion(response)
        }
    }

    @discardableResult
    private func finish() -> [Waiter] {
        Self.openings.removeValue(forKey: folder)
        let stopped = waiters
        waiters.removeAll()
        for waiter in stopped { waiter.current?.showOpening(nil, stop: nil) }
        return stopped
    }

    /// Nothing else is making this copy (it would already have an opening): what's at `entry` is left from an earlier attempt.
    /// Never extracted into: it's set aside, or the copy isn't made.
    @concurrent private static func prepareCopy(at entry: URL) async -> (any Error)? {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: entry.path) { ArchiveCache.setAside(entry) }
            try fm.createDirectory(at: entry.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Fails if anything is still there.
            try fm.createDirectory(at: entry, withIntermediateDirectories: false)
            return nil
        } catch {
            return error
        }
    }

    private func unpack(on queue: TransferQueue) async {
        if let error = await Self.prepareCopy(at: folder.deletingLastPathComponent()) {
            if let window = finish().compactMap({ $0.current?.commandWindow }).first, FileAlerts.canStillAsk(in: window) {
                FileAlerts.report([(archive, error)], .open, in: window)
            }
            return
        }
        let job = ArchiveJob(.browse(archive, at: folder), undo: nil)
        self.job = job
        job.onFinish = { [weak self] job in self?.completed(job) }
        queue.add(job)
        for waiter in waiters { showProgress(to: waiter) }
    }

    private func completed(_ job: ArchiveJob) {
        let stopped = finish()
        if job.state == .cancelled, stoppedByLastWaiter {
            // Callers who joined while cancellation was draining get a fresh lookup once the writer has finished.
            for waiter in stopped { waiter.current?.browseArchive(archive) }
            return
        }
        guard job.state == .finished else {
            if job.state == .failed, let message = job.errorMessage,
               let window = stopped.compactMap({ $0.current?.commandWindow }).first, FileAlerts.canStillAsk(in: window) {
                let alert = NSAlert()
                alert.messageText = String(localized: "“\(archive.lastPathComponent)” couldn’t be opened.")
                alert.informativeText = message
                FileAlerts.present(alert, in: window) { _ in }
            }
            return
        }
        for waiter in stopped { waiter.current?.showArchiveCopy(folder) }
        let keep = Set(Self.openings.keys.map(\.path)).union(BrowserWindowController.archiveCopiesShown())
        DispatchQueue.global(qos: .utility).async { ArchiveCache.prune(keeping: keep) }
    }
}
