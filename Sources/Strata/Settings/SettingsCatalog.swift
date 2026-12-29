import Foundation

nonisolated enum SettingsPage: String, CaseIterable, Sendable {
    case general, search, terminal, appearance, shortcuts, tags, actions, viewOptions

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .search: String(localized: "Search & Index")
        case .terminal: String(localized: "Terminal")
        case .appearance: String(localized: "Appearance")
        case .tags: String(localized: "Tags")
        case .shortcuts: String(localized: "Shortcuts")
        case .actions: String(localized: "Actions")
        case .viewOptions: String(localized: "View Options")
        }
    }
}

nonisolated enum SettingID: String, CaseIterable, Sendable {
    case tags
    case language, hiddenFiles, foldersFirst, addressBars, tabsInPanes, reopenWindows, archives, quickLook
    case autoplayVideoPreviews, autoplayAudioPreviews, returnKey, doubleClickBackground, newWindowFolder
    case newFileExtension, updates, verifyCopies, gitIntegration, dimIgnoredFiles, dockSearch, defaultFileBrowser, commandLine
    case indexFiles, rebuildIndex, excludedFolders, fullDiskAccess, searchSyntax, terminalApp
    case appearance, colorTheme, windowTint, density, textSize, alternatingRows, iconPreviews, cloudRootCrumbs, separateDevices, sidebarDiskSpace, shortcuts, customActions, confirmCustomActions
    case folderView, folderGrouping, folderSort, iconSize, itemInfo, folderInfo, listColumns, nameExtensions, fitColumnWidths

    var requiresFolder: Bool { [.folderView, .folderGrouping, .folderSort, .iconSize].contains(self) }
}

nonisolated struct SettingEntry: Sendable {
    let id: SettingID
    let page: SettingsPage
    let title: String
    let keywords: [String]
}

enum SettingsCatalog {
    static let entries: [SettingEntry] = [
        entry(.tags, .tags, "Tags", "tags finder colors favorites sidebar folders tint"),
        entry(.language, .general, "Language", "language locale translation"),
        entry(.hiddenFiles, .general, "Show hidden files", "hidden files dotfiles invisible"),
        entry(.foldersFirst, .general, "Keep folders on top", "folders first sorting directories"),
        entry(.addressBars, .general, "Address bar in each pane", "dual pane address path bars"),
        entry(.tabsInPanes, .general, "Open new tabs in each pane", "tabs pane dual split forklift"),
        entry(.reopenWindows, .general, "Reopen windows from last time", "restore reopen windows tabs session startup"),
        entry(.archives, .general, "Open archives like folders", "archives zip tar browse extract"),
        entry(.quickLook, .general, "Use macOS Quick Look", "quick look quicklook system finder preview space extensions live text ocr"),
        entry(.autoplayVideoPreviews, .general, "Autoplay videos in Strata Files Quick Look", "autoplay automatically play video movies space preview playback"),
        entry(.autoplayAudioPreviews, .general, "Autoplay audio in Strata Files Quick Look", "autoplay automatically play audio music sound space preview playback"),
        entry(.returnKey, .general, "Return key", "return enter rename open keyboard"),
        entry(.doubleClickBackground, .general, "Double-click on the background opens the enclosing folder",
              "double click empty space background parent enclosing folder up mouse"),
        entry(.newWindowFolder, .general, "New windows open", "new windows folder home startup"),
        entry(.newFileExtension, .general, "Extension", "new file default extension txt markdown"),
        entry(.updates, .general, "Updates", "automatic updates download release"),
        entry(.verifyCopies, .general, "Verify copies", "verify copies checksum integrity copying"),
        entry(.gitIntegration, .general, "Git integration", "git status badges branch repository version control turn off disable inspector"),
        entry(.dimIgnoredFiles, .general, "Dim ignored files", "git gitignore ignored dim dimmed faded gray transparent thumbnails"),
        entry(.dockSearch, .general, "Search box in the Dock", "dock search accessibility"),
        entry(.defaultFileBrowser, .general, "Open “Reveal in Finder” in Strata Files", "default file browser reveal finder"),
        entry(.commandLine, .general, "Command Line", "cli shell command line install stratafiles"),
        entry(.indexFiles, .search, "Index files", "index off disable turn off stop indexing cpu memory battery"),
        entry(.rebuildIndex, .search, "Rebuild Index", "index rebuild search database"),
        entry(.excludedFolders, .search, "Excluded folders", "exclude folders index skip ignore leave out not indexed memory"),
        entry(.fullDiskAccess, .search, "Full Disk Access", "privacy permissions full disk access search"),
        entry(.searchSyntax, .search, "Search Syntax", "search syntax query filters extensions size date"),
        entry(.terminalApp, .terminal, "Open in Terminal uses", "terminal ghostty iterm warp default shell"),
        entry(.appearance, .appearance, "Appearance", "appearance dark light system"),
        entry(.colorTheme, .appearance, "Color theme", "theme colors palette"),
        entry(.windowTint, .appearance, "Window tint", "window tint color"),
        entry(.density, .appearance, "Density", "row spacing density compact spacious"),
        entry(.textSize, .appearance, "Text size", "font text size typography"),
        entry(.alternatingRows, .appearance, "Alternating row colors", "zebra stripes alternating rows"),
        entry(.iconPreviews, .appearance, "Show icon previews", "thumbnails icons pictures previews"),
        entry(.cloudRootCrumbs, .appearance, "Show cloud folders as their own place",
              "dropbox icloud google drive onedrive box cloud storage path bar breadcrumbs"),
        entry(.sidebarDiskSpace, .appearance, "Show free space beside disks", "sidebar available free capacity drives volumes"),
        entry(.separateDevices, .appearance, "Devices in their own section", "sidebar devices disks drives volumes locations section separate"),
        entry(.customActions, .actions, "Custom Actions", "custom actions context menu scripts tools shortcuts extensions"),
        entry(.confirmCustomActions, .actions, "Ask before running custom actions", "custom actions confirmation prompt review run"),
        entry(.shortcuts, .shortcuts, "Shortcuts", "keyboard shortcuts key bindings hotkeys"),
        entry(.folderView, .viewOptions, "View", "folder view mode icons gallery columns use as defaults reset"),
        entry(.folderGrouping, .viewOptions, "Group By", "list icons columns folder groups file type kind filename extension suffix"),
        entry(.folderSort, .viewOptions, "Sort By", "folder sorting ascending descending reverse order"),
        entry(.iconSize, .viewOptions, "Icon size", "icons size zoom folder"),
        entry(.itemInfo, .viewOptions, "Show item info", "item information dimensions file size"),
        entry(.folderInfo, .viewOptions, "Folder info", "folder info item count total size"),
        entry(.fitColumnWidths, .viewOptions, "Automatically fit columns to filenames", "column list view auto fit width resize longest filename text"),
        entry(.listColumns, .viewOptions, "List columns", "list columns visibility metadata dimensions duration"),
        entry(.nameExtensions, .viewOptions, "Show extensions in Name column", "filename extensions hide show name column"),
    ]

    static func entry(for id: SettingID) -> SettingEntry? { entries.first { $0.id == id } }

    private static func entry(_ id: SettingID, _ page: SettingsPage, _ title: String.LocalizationValue, _ words: String) -> SettingEntry {
        let title = String(localized: title)
        return SettingEntry(id: id, page: page, title: title,
            keywords: [words, "settings " + words, "preferences " + words, page.title + " " + title, "settings " + title, "preferences " + title])
    }
}
