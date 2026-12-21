import AppKit
import StrataArchives

/// A pane's archives opened as folders (see `ArchiveOpening`), Show Archive in Finder and Extract.
extension BrowserViewController: ArchiveOpeningPane {
    var archiveOpenRevision: Int { fetches.actionRevision }
    var archiveQueue: TransferQueue { services.transfers }

    /// Whether this pane shows (or the selection is) inside a read-only copy (an archive opened as a folder, or a
    /// container's files): changing things there is off.
    func isReadOnlyCopy(_ url: URL) -> Bool {
        ReadOnlyCopies.contains(url, copies: services.copies)
    }

    var isInsideArchive: Bool {
        let copies = services.copies
        return targetDirectory.map(isReadOnlyCopy) == true
            || selectedEntries.contains { ReadOnlyCopies.containsListedItem($0, copies: copies) }
    }

    /// Whether opening `entry` shows its contents (zip, tar, 7z, rar, unless turned off in Settings). Disk images,
    /// packages and installers keep opening in their own apps.
    func opensAsFolder(_ entry: FileEntry) -> Bool {
        preferences.openArchivesAsFolders && BrowsableContents.isArchive(entry) && ArchiveKind.isArchiveDocument(entry.name)
    }

    /// Shows what's in `archive` like a folder: right away when it was opened before (and hasn't changed), otherwise once
    /// it's extracted. Big ones ask first.
    func browseArchive(_ archive: URL) {
        // Where its copy is, and whether it's finished, is read away from the main thread: the archive may be on a
        // disk that doesn't answer.
        fetches.afterReading({ ArchiveCache.lookup(archive) }, from: fetches.origin) { [weak self] found in
            guard let self else { return }
            ArchiveOpening.open(archive, copy: found, from: self)
        }
    }

    func showArchiveCopy(_ folder: URL) {
        delegate?.browser(self, showArchiveCopy: folder)
    }

    func showOpening(_ archive: URL?, stop: (() -> Void)?) {
        fetches.onActionReplaced = archive == nil ? nil : { [weak self] in
            guard let self else { return }
            delegate?.browser(self, openingArchive: nil, stop: nil)
        }
        delegate?.browser(self, openingArchive: archive, stop: stop)
    }

    private func selectedContents(for sender: Any?) -> BrowsableContents? {
        if let captured = (sender as? NSMenuItem)?.representedObject as? SelectionTarget, !captured.matches(self) { return nil }
        return PaneCommandAvailability.browsableContents(in: self)
    }

    @objc func showPackageContents(_ sender: Any?) {
        guard case .package(let url) = selectedContents(for: sender) else { return }
        delegate?.browser(self, navigateTo: url)
    }

    /// The explicit browse command is independent of the double-click preference.
    @objc func openArchiveAsFolder(_ sender: Any?) {
        guard case .archive(let url) = selectedContents(for: sender) else { return }
        openArchiveAsFolder(at: url, from: .pane)
    }

    func openArchiveAsFolder(at url: URL, from origin: PaneFetches.Origin) {
        // An archive in a container's files is read from the container first.
        fetches.afterFetching([url], from: origin) { [weak self] in self?.browseArchive(url) }
    }

    /// Shows the archive (not Strata's copy of it) in Finder.
    @objc func showArchiveInFinder(_ sender: Any?) {
        guard let (archive, _) = (targetDirectory ?? directory).flatMap(ArchiveCache.archive(containing:)) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([archive])
    }

    /// Unpacks `archive` next to it (the notice bar's Extract All), or into Downloads when its folder can't take it (a
    /// read-only disk, the Trash, another archive's copy), then shows the result.
    func extractArchive(_ archive: URL) {
        let copies = services.copies
        fetches.afterReading({ Self.extractDestination(for: archive, copies: copies) }) { [weak self] destination in
            self?.extract(archive, into: destination)
        }
    }

    /// Next to `archive`, or Downloads when its folder can't take it (a read-only disk, the Trash, another archive's
    /// copy). Asks the disk: away from the main thread.
    nonisolated static func extractDestination(for archive: URL, copies: CopyProviders) -> URL {
        let folder = archive.deletingLastPathComponent()
        let usable = access(folder.path, W_OK) == 0 && !ReadOnlyCopies.contains(folder, copies: copies) && !Trash.isInTrash(archive)
        return usable ? folder : FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads", directoryHint: .isDirectory)
    }

    private func extract(_ archive: URL, into destination: URL) {
        let revision = archiveOpenRevision
        let job = extractionJob(archive, into: destination)
        job.onFinish = { [weak self] job in
            guard let self, archiveOpenRevision == revision, job.state == .finished, let result = job.result else { return }
            delegate?.browser(self, reveal: result)
        }
        services.transfers.add(job)
    }
}
