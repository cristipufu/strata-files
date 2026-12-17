import StrataArchives
import AppKit

/// Compress (Finder's File ▸ Compress) and Extract, run as jobs in the Transfers list.
extension BrowserViewController {
    /// The selected files that are archives Strata can extract.
    var selectedArchives: [URL] {
        selectedEntries.filter { !$0.isFolder && ArchiveKind(fileName: $0.name) != nil }.map(\.url)
    }

    /// "Compress “Photos”" or "Compress 3 Items", like Finder.
    var compressTitle: String {
        let selected = selectedEntries
        return selected.count == 1 ? String(localized: "Compress “\(selected[0].name)”")
                                   : String(localized: "Compress \(selected.count) Items", comment: "plural")
    }

    /// "Extract", or "Extract 3 Archives".
    var extractTitle: String {
        selectedArchives.count > 1 ? String(localized: "Extract \(selectedArchives.count) Archives", comment: "plural")
                                   : String(localized: "Extract", comment: "Menu command: unpack the selected archive")
    }

    private func compressionItems(for command: StrataCommand, sender: Any?) -> [FileEntry]? {
        if let captured = (sender as? NSMenuItem)?.representedObject as? SelectionTarget, !captured.matches(self) { return nil }
        guard PaneCommandAvailability.answer(for: command.action, represented: nil, in: self).isEnabled else { return nil }
        return selectedEntries
    }

    @objc func compress(_ sender: Any?) {
        guard let entries = compressionItems(for: .compress, sender: sender) else { return }
        run([ArchiveJob(.compress(entries.map(\.url)), undo: undoManager)])
    }

    @objc func compressWithOptions(_ sender: Any?) {
        guard let window = commandWindow, window.attachedSheet == nil,
              let entries = compressionItems(for: .compressWithOptions, sender: sender) else { return }
        let decision = currentSelectionDecision(), folder = targetDirectory, copies = services.copies
        fetches.afterReading(checking: { isCancelled in
            Result { try Archiver.Compression(entries.map(\.url), in: folder, copies: copies, isCancelled: isCancelled) }
        }) { [weak self, weak window] result in
            guard let self, let window, commandWindow === window, window.attachedSheet == nil,
                  FileAlerts.canStillAsk(in: window), decision.isCurrent() else { return }
            switch result {
            case .success(let selection):
                let sheet = CompressionController(title: compressTitle, items: selection.items,
                                                  foldersOnly: entries.allSatisfy(\.isFolder)) { [weak self, weak window] separately, password in
                    guard let self, let window, commandWindow === window, FileAlerts.canStillAsk(in: window), decision.isCurrent() else { return }
                    run(selection.groups(separately: separately).map { ArchiveJob(compressing: $0, password: password, undo: undoManager) })
                }
                compressionSheet = sheet
                services.windows.presentSheet(self, sheet)
            case .failure(let error):
                presentAlert(NSAlert(error: error), window) { _ in }
            }
        }
    }

    /// Extracts each selected archive next to it, like Archive Utility.
    @objc func extract(_ sender: Any?) {
        guard !isShowingTrash, !isInsideArchive else { return }
        run(selectedArchives.map { extractionJob($0, into: $0.deletingLastPathComponent()) })
    }

    func extractionJob(_ archive: URL, into folder: URL) -> ArchiveJob {
        let prompt = ArchivePasswordPrompt()
        return ArchiveJob(.extract(archive, into: folder), undo: undoManager) { [weak window = view.window] challenge in
            await prompt.request(challenge, in: window, confirmation: String(localized: "Extract"))
        }
    }

    /// Runs the jobs; what they make is selected as it arrives (all of it, for several), while the pane still shows the
    /// folder (or column) it lands in.
    private func run(_ jobs: [ArchiveJob]) {
        let made = MadeItems()
        let revision = navigationRevision
        for job in jobs {
            job.onFinish = { [weak self] job in
                guard let self, navigationRevision == revision, let result = job.result,
                      let shown = targetDirectory ?? directory,
                      FilePathKey(result.deletingLastPathComponent()) == FilePathKey(shown) else { return }
                made.urls.append(result)
                selectWhenShown(made.urls)
            }
        }
        services.transfers.add(jobs)
    }
}

/// What a batch of archive jobs has made so far.
private final class MadeItems {
    var urls: [URL] = []
}
