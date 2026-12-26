import AppKit

extension BrowserViewController {
    struct SelectionTarget {
        private(set) weak var browser: BrowserViewController?
        private let current: () -> Bool
        private let folder: URL?
        private let results: Bool
        private let mode: BrowserViewMode
        let urls: [URL]
        private let fileNumbers: [UInt64?]

        init(browser: BrowserViewController, urls: [URL]) {
            self.browser = browser
            current = browser.currentPresentation()
            folder = browser.targetDirectory
            results = browser.isShowingResults
            mode = browser.effectiveMode
            self.urls = urls
            fileNumbers = browser.selectedEntries.map(\.fileNumber)
        }

        func matches(_ browser: BrowserViewController) -> Bool {
            self.browser === browser && current() && mode == browser.effectiveMode
                && folder == browser.targetDirectory && results == browser.isShowingResults && urls == browser.selectedURLs
                && browser.selectedEntries.lazy.map(\.fileNumber).elementsEqual(fileNumbers)
        }
    }

    // MARK: - Command eligibility

    /// Showing a loaded folder (not search results, not a failed read, not Disk Usage).
    var showsEditableFolder: Bool {
        !isShowingResults && loadError == nil && effectiveMode != .treemap
    }

    var isInContainerCopy: Bool {
        targetDirectory.map(services.copies.contains) == true || selectedEntries.contains(where: services.copies.containsListedItem)
    }

    var canTagSelection: Bool {
        !selectedEntries.isEmpty && selectedEntries.allSatisfy { !$0.isVolume && TagStore.canTag($0, copies: services.copies) }
    }

    var selectedFolderToOpen: URL? {
        guard !isLoadingFolder, !isEditingText, (activeView?.selectedItemCount ?? outlineView.numberOfSelectedRows) == 1,
              let entry = selectedEntries.first, entry.isFolder else { return nil }
        return entry.url
    }

    // MARK: - Context menu

    func makeContextMenu(applications: FileApplications = FileApplications(), background: Bool = false) -> NSMenu {
        let calculation = contextSizeCalculation
        let selected = selectedEntries
        let downloads = cloudTargets(.download, in: selected)
        let removals = cloudTargets(.removeDownload, in: selected)
        var facts = contextMenuFacts(selected, canDownload: !downloads.isEmpty, canRemoveDownload: !removals.isEmpty)
        let grouping = PaneCommandAvailability.answer(for: StrataCommand.newFolderWithSelection.action, represented: nil, in: self)
        if grouping.isEnabled { facts.groupSelectionTitle = grouping.title }
        facts.offersDownloadLink = PaneCommandAvailability.answer(for: StrataCommand.copyDownloadLink.action, represented: nil, in: self).isEnabled
        facts.offersCalculateSize = calculation != nil
        let urls = facts.selection.map(\.url)
        let selection = SelectionTarget(browser: self, urls: urls)
        let contextMenu = services.fileServiceMenus.menu(for: selection)
        let menu = BrowserContextMenu(facts: facts, target: self, openWithItem: { source in
            self.openWithMenu(for: selection, source: source, applications: applications).item
        }, openInOtherPaneItem: background ? nil : openInOtherPaneItem(for: selection),
           actionsItem: customActionsItem(selection, entries: facts.selection, background: background)) { [weak self] tag in
            self?.toggle(tag, on: urls)
        }.make(in: contextMenu)
        let boundCommands: [StrataCommand] = [.getInfo, .copyPath, .editRemoteFile, .copyDownloadLink, .objectDetails,
                                              .showPackageContents, .openArchiveAsFolder, .compress, .compressWithOptions, .newFolderWithSelection]
        for command in boundCommands {
            menu.items.first { $0.action == command.action }?.representedObject = selection
        }
        menu.items.first { $0.action == #selector(newFolderInside(_:)) }?.representedObject = selection
        menu.items.first { $0.action == #selector(downloadNow(_:)) }?.representedObject = CloudMenuSelection(origin: selection, targets: downloads)
        menu.items.first { $0.action == #selector(removeDownload(_:)) }?.representedObject = CloudMenuSelection(origin: selection, targets: removals)
        menu.items.first { $0.action == StrataCommand.calculateSize.action }?.representedObject = calculation
        if let owner = viewIfLoaded?.window?.windowController as? BrowserWindowController,
           let pair = SelectedFilePair(panes: owner.panes), owner.panes.contains(where: { $0.browser === self }) {
            let item = StrataCommand.compareSelectedFiles.menuItem(target: owner, withShortcut: false)
            item.representedObject = pair
            menu.addItem(item)
        }
        if let owner = viewIfLoaded?.window?.windowController as? BrowserWindowController, owner.gitChange(in: self) != nil {
            let item = StrataCommand.showGitChanges.menuItem(target: owner, withShortcut: false)
            item.representedObject = selection
            menu.addItem(item)
        }
        return menu
    }

    private func openInOtherPaneItem(for selection: SelectionTarget) -> NSMenuItem? {
        guard let owner = commandWindow?.windowController as? BrowserWindowController,
              let target = owner.otherPaneTarget(for: selection) else { return nil }
        let item = StrataCommand.openInOtherPane.menuItem(target: owner, withShortcut: false)
        item.representedObject = target
        return owner.validateMenuItem(item) ? item : nil
    }

    private func contextMenuFacts(_ selected: [FileEntry], canDownload: Bool, canRemoveDownload: Bool) -> BrowserContextMenu.Facts {
        let containerCopies = services.copies.containerCopies
        let canTag = canTagSelection
        let folderIsStack = targetDirectory.map(containerCopies.isStack) == true
        let selectionIsStacks = !selected.isEmpty && selected.allSatisfy { containerCopies.isStack($0.url) }
        let offersStacks = selected.isEmpty ? folderIsStack : selectionIsStacks
        return BrowserContextMenu.Facts(
            selection: selected,
            showsHiddenFiles: preferences.showHidden,
            isOnServer: isOnServer,
            serverHasShell: serverKind == .sftp,
            isInsideArchive: isInsideArchive,
            isInContainerCopy: isInContainerCopy,
            isShowingTrash: isShowingTrash,
            clipboardHasFiles: services.clipboard.hasFiles,
            canOpenWith: canOpenWith(selected),
            canTag: canTag,
            renameTitle: renameTitle,
            compressTitle: compressTitle,
            extractTitle: extractTitle,
            appUpdatesTitle: appUpdatesTitle,
            hasArchives: !selectedArchives.isEmpty,
            hasApps: !selectedApps.isEmpty,
            containers: selectedContainers,
            canDownload: canDownload,
            canRemoveDownload: canRemoveDownload,
            folderIsStack: folderIsStack,
            folderIsEngine: targetDirectory.map(containerCopies.engineFolder) != nil,
            folderIsArchiveCopy: targetDirectory.map(ArchiveCache.contains) == true,
            selectionIsStacks: selectionIsStacks,
            hasStackProjects: offersStacks && !stackProjectDirectories().isEmpty,
            appliedTags: { [weak self] in self?.appliedStandardTags(selected.map(\.url)) ?? [:] },
            favoriteTags: services.tags.catalog.favorites,
            isInRepository: directory.flatMap(services.git.repository(containing:)) != nil)
    }

    /// Checkmarks for the tags every item has (not worked out for huge selections: each item would be read).
    private func appliedStandardTags(_ urls: [URL]) -> [String: Bool] {
        guard urls.count <= 300 else { return [:] }
        var applied: [String: Bool] = [:]
        for tag in services.tags.catalog.favorites {
            applied[tag.name.lowercased()] = urls.allSatisfy { url in
                services.tags.tags(for: url).contains { $0.name.caseInsensitiveCompare(tag.name) == .orderedSame }
            }
        }
        return applied
    }

    private func toggle(_ tag: FinderTag, on urls: [URL]) {
        let tags = services.tags, undo = undoManager
        performAsync { try await tags.toggle(tag, on: urls, undo: undo) }
    }

    /// The selection is a Compose project (or the folder shown is one, with nothing selected).
    var isStackContext: Bool {
        let copies = services.copies.containerCopies
        if selectedEntries.isEmpty { return directory.map(copies.isStack) == true }
        return selectedEntries.allSatisfy { copies.isStack($0.url) }
    }

    /// The folders the stacks in the context menu were launched from, as their containers' labels say. Menus offer
    /// them without asking the disk; opening them checks that each is still a folder on this Mac.
    func stackProjectDirectories() -> [URL] {
        let stacks = selectedEntries.isEmpty ? [directory].compactMap { $0 } : selectedEntries.map(\.url)
        let copies = services.copies.containerCopies, store = services.containerStore
        return stacks.compactMap { StackProjects.workingDirectory(of: $0, copies: copies, store: store) }
    }

    /// Opens those project folders in the terminal. True when this was a stack, even if the folder is gone.
    func openStackInTerminal() -> Bool {
        guard isStackContext else { return false }
        let directories = stackProjectDirectories(), preferences = preferences
        guard !directories.isEmpty else { Sounds.beep(); return true }
        Task {
            guard let terminal = await preferences.terminalApp() else { return Sounds.beep() }
            StackProjects.open(directories) { folders in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.open(folders, withApplicationAt: terminal, configuration: configuration)
            }
        }
        return true
    }

    /// A managed directory can be a partially populated cache, including when a package looks like a file.
    func canOpenWith(_ entries: [FileEntry]) -> Bool {
        !entries.isEmpty && !entries.contains { $0.isDirectory && isReadOnlyCopy($0.url) }
    }

    private func openWithMenu(for selection: SelectionTarget, source: BrowserContextMenu.OpenWithSource,
                              applications: FileApplications) -> OpenWithMenu {
        switch source {
        case .selection:
            return OpenWithMenu(load: { await applications.candidates(selection.urls) }) { application in
                guard let browser = selection.browser, selection.matches(browser), browser.canOpenWith(browser.selectedEntries) else { return }
                browser.open(selection.urls, withApplicationAt: application, opener: applications.launch)
            }
        case .stackProjects:
            let directories = stackProjectDirectories()
            return OpenWithMenu(load: ProjectEditors.installed) { application in
                guard let browser = selection.browser, selection.matches(browser), browser.stackProjectDirectories() == directories else { return }
                browser.fetches.afterReading({ StackProjects.existingDirectories(in: directories) }) { folders in
                    guard let browser = selection.browser, selection.matches(browser), browser.stackProjectDirectories() == directories else { return }
                    guard !folders.isEmpty else { return Sounds.beep() }
                    browser.open(folders, withApplicationAt: application, opener: applications.launch)
                }
            }
        }
    }

    // MARK: - Drag and drop

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? FileNode, node.groupTitle == nil else { return nil }
        return ContainerDragItem.writer(for: node.url, copies: services.copies)
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        let urls = draggedURLs(info) ?? []
        springLoader.hover(springTarget(item, index, urls, during: info), drag: info.draggingSequenceNumber)
        guard !urls.isEmpty || FileDrop.promises(info, copies: services.copies),
              let target = retargetDrop(outlineView, item) else { return [] }
        // The rules every view shares: never into itself, no moves that change nothing, nothing into an archive opened
        // as a folder, copies out of one.
        return FileDrop.operation(urls, into: target, info: info, copies: services.copies)
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        springLoader.cancel()
        let dropTarget: URL?
        if let node = item as? FileNode {
            dropTarget = node.groupTitle == nil && node.entry.isFolder ? node.url : nil
        } else {
            dropTarget = item == nil && !isShowingResults ? directory : nil
        }
        guard let target = dropTarget else { return false }
        return acceptFileDrop(draggedURLs(info) ?? [], into: target, info: info)
    }

    func acceptFileDrop(_ urls: [URL], into target: URL, info: NSDraggingInfo) -> Bool {
        if let tabFileDrag {
            guard isLoaded, !isLoadingFolder, loadError == nil,
                  let receiver = tabFileDrag.receiver(for: info.draggingSequenceNumber, from: self) else { return false }
            return receiver.receiveFileDrop(urls, into: target, info: info)
        }
        return receiveFileDrop(urls, into: target, info: info)
    }

    /// A drop on a tab, its parent row or its visible file list belongs to the underlying pane.
    func receiveFileDrop(_ urls: [URL], into target: URL, info: NSDraggingInfo) -> Bool {
        guard !isDropPreview else { return false }
        if urls.isEmpty {
            return FileDrop.dropPromised(info, into: target, copies: services.copies, then: promisedTransfer(into: target))
        }
        fileDrops.accept(urls, into: target, info: info, copies: services.copies) { [weak self] drop in
            self?.perform(drop)
        }
        return true
    }

    private func perform(_ drop: FileDrop.Transfer) {
        switch drop.action {
        case .alias: localCommands.makeAliases(of: drop.sources, in: drop.target, expected: drop.expected)
        case .copy, .move: transfer(drop.sources, into: drop.target, move: drop.action == .move, expected: drop.expected)
        }
    }

    func promisedTransfer(into target: URL) -> @MainActor ([URL]) -> Void {
        let revision = navigationRevision
        return { [weak self] files in
            guard let self, navigationRevision == revision else { return }
            transfer(files, into: target, move: false)
        }
    }

    /// The folder row a file drag rests on (not between rows, not one of the dragged items or inside one), to spring
    /// open.
    private func springTarget(_ item: Any?, _ index: Int, _ dragged: [URL], during info: NSDraggingInfo) -> URL? {
        guard !dragged.isEmpty, index == NSOutlineViewDropOnItemIndex, let node = item as? FileNode, node.groupTitle == nil,
              node.entry.isFolder, !FileDrop.isInside(dragged, node.url, during: info),
              SpringLoader.canOpen(node.url, browsing: directory, during: info) else { return nil }
        return node.url
    }

    /// Opens a folder a drag rested on. Ignored while another folder loads: the rows on screen are the previous one's.
    func springLoad(_ folder: URL, drag: Int) {
        guard !isLoadingFolder else { return }
        if let tabFileDrag { return tabFileDrag.open(folder, drag: drag, from: self) }
        guard !isDropPreview else { return }
        delegate?.browser(self, springLoadTo: folder, drag: drag)
    }

    private func retargetDrop(_ outlineView: NSOutlineView, _ item: Any?) -> URL? {
        guard item == nil || item is FileNode else { return nil }
        if let node = item as? FileNode, node.groupTitle == nil {
            if node.entry.isFolder {
                outlineView.setDropItem(node, dropChildIndex: NSOutlineViewDropOnItemIndex)
                return node.url
            }
            if let parent = node.parent, parent.groupTitle == nil, parent.entry.isFolder {
                outlineView.setDropItem(parent, dropChildIndex: NSOutlineViewDropOnItemIndex)
                return parent.url
            }
        }
        guard !isShowingResults else { return nil }
        outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return directory
    }

    private func draggedURLs(_ info: NSDraggingInfo) -> [URL]? {
        FileDrop.urls(info, copies: services.copies)
    }
}

// MARK: - Menu validation

extension BrowserViewController: NSMenuItemValidation, PaneCommandState {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let action = item.action else { return true }
        if action == #selector(runCustomAction(_:)) { return customActionRequest(item) != nil }
        if action == #selector(manageCustomActions(_:)) { return item.target === self }
        if action == StrataCommand.calculateSize.action {
            return (item.representedObject as? SizeCalculation)?.target.matches(self) == true && !services.index.isOn
        }
        if action == StrataCommand.getInfo.action { return canGetInfo(item.representedObject) }
        if let captured = item.representedObject as? SelectionTarget, !captured.matches(self) { return false }
        if let shown = validateViewOption(item, action) { return shown }
        let answer = PaneCommandAvailability.answer(for: action, represented: item.representedObject, in: self)
        if let title = answer.title { item.title = title }
        return answer.isEnabled
    }

    var isEditingText: Bool { view.window?.firstResponder is NSText }
    var hasFolder: Bool { directory != nil }
    var clipboardHasFiles: Bool { services.clipboard.hasFiles }
    var hasStackProjects: Bool { !stackProjectDirectories().isEmpty }

    func isBusy(_ container: ContainerInfo) -> Bool {
        services.containerStore.busy[container.id] != nil
    }

    /// Show and sort options; nil for anything else.
    private func validateViewOption(_ item: NSMenuItem, _ action: Selector) -> Bool? {
        switch action {
        case #selector(toggleHiddenFiles(_:)):
            item.state = preferences.showHidden ? .on : .off
            return true
        case #selector(biggerIcons(_:)), #selector(smallerIcons(_:)):
            // Icons zoom the icons; List and Columns, the names' text.
            let bigger = action == #selector(biggerIcons(_:))
            switch effectiveMode {
            case .grid:
                item.title = bigger ? String(localized: "Bigger Icons") : String(localized: "Smaller Icons")
                return true
            case .list, .columns:
                item.title = bigger ? String(localized: "Bigger Text", comment: "View menu: make file names bigger (⌘+)")
                    : String(localized: "Smaller Text", comment: "View menu: make file names smaller (⌘−)")
                let sizes = Prefs.nameTextSizes
                return bigger ? preferences.nameTextSize < sizes.upperBound : preferences.nameTextSize > sizes.lowerBound
            case .gallery, .treemap:
                return false
            }
        case #selector(toggleDimIgnoredFiles(_:)):
            item.state = preferences.dimsIgnoredFiles ? .on : .off
            return true
        case #selector(toggleFoldersFirst(_:)):
            item.state = preferences.foldersFirst ? .on : .off
            return true
        case #selector(groupBy(_:)):
            guard let choice = (item.representedObject as? String).flatMap(FolderGrouping.init(rawValue:)) else { return false }
            item.state = grouping == choice && canGroupFiles ? .on : .off
            return canGroupFiles
        case #selector(sortBy(_:)):
            let key = Self.sortMenuKeys.indices.contains(item.tag) ? Self.sortMenuKeys[item.tag].key.rawValue : ""
            item.state = outlineView.sortDescriptors.first?.key == key ? .on : .off
            return !isShowingResults
        default:
            return nil
        }
    }
}
