import AppKit
import StrataActions

/// Native command definitions shared by menus, the toolbar and the palette. Identity follows the action and tag
/// already used by Settings ▸ Shortcuts, so changing a title or language never changes the command or its shortcut.
struct StrataCommand {
    enum Owner { case browser, window, application, split }

    let title: String
    let action: Selector
    let owner: Owner
    let key: String
    let modifiers: NSEvent.ModifierFlags
    let id: String
    let symbol: String?
    var tag = 0
    var representedObject: Any? = nil

    private init(_ title: String, _ action: Selector, _ owner: Owner, _ key: String = "",
                 _ modifiers: NSEvent.ModifierFlags = .command, id: String? = nil, symbol: String? = nil) {
        self.title = title
        self.action = action
        self.owner = owner
        self.key = key
        self.modifiers = modifiers
        self.id = id ?? NSStringFromSelector(action)
        self.symbol = symbol
    }

    func menuItem(title: String? = nil, target: AnyObject? = nil, withShortcut: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title ?? self.title, action: action, keyEquivalent: withShortcut ? key : "")
        item.keyEquivalentModifierMask = modifiers
        item.identifier = NSUserInterfaceItemIdentifier(id)
        item.tag = tag
        item.representedObject = representedObject
        item.target = target
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    var image: NSImage? {
        let fallback: String?
        switch action {
        case #selector(BrowserViewController.duplicate(_:)): fallback = "plus.square.on.square"
        case #selector(BrowserViewController.copy(_:)): fallback = "doc.on.doc"
        case #selector(BrowserViewController.cut(_:)): fallback = "scissors"
        case #selector(BrowserViewController.paste(_:)): fallback = "doc.on.clipboard"
        case #selector(NSSplitViewController.toggleSidebar(_:)): fallback = "sidebar.left"
        default: fallback = nil
        }
        return (symbol ?? fallback).flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }

    func shortcut(in shortcuts: ShortcutStore) -> String? {
        let display = shortcuts.display(for: id, fallback: .init(key: key, modifiers: modifiers.rawValue))
        return display.isEmpty ? nil : display
    }

    static let checkForUpdates = Self(String(localized: "Check for Updates…"), #selector(AppDelegate.checkForUpdates(_:)), .application, symbol: "arrow.triangle.2.circlepath")
    static let showSettings = Self(String(localized: "Settings…"), #selector(AppDelegate.showSettings(_:)), .application, ",", symbol: "gearshape")
    static let emptyTrash = Self(String(localized: "Empty Trash…"), #selector(AppDelegate.emptyTrash(_:)), .application, "\u{8}", [.command, .shift], symbol: "trash.slash")
    static let newWindow = Self(String(localized: "New Window"), #selector(AppDelegate.newWindow(_:)), .application, "n", symbol: "macwindow.badge.plus")
    static let newWindowForTab = Self(String(localized: "New Tab"), #selector(NSResponder.newWindowForTab(_:)), .window, "t", symbol: "plus.rectangle.on.rectangle")
    static let closeWindow = Self(String(localized: "Close Window"), #selector(BrowserWindowController.closeBrowserWindow(_:)), .window, "w", [.command, .shift], symbol: "xmark.square")
    static let showNextTab = Self(String(localized: "Show Next Tab"), #selector(BrowserWindowController.showNextPaneTab(_:)), .window, "]", [.command, .shift], symbol: "arrow.right.square")
    static let showNextTabAlias = Self(String(localized: "Show Next Tab"), #selector(BrowserWindowController.showNextPaneTab(_:)), .window, "\t", .control, id: "showNextPaneTab:~1", symbol: "arrow.right.square")
    static let showPreviousTab = Self(String(localized: "Show Previous Tab"), #selector(BrowserWindowController.showPreviousPaneTab(_:)), .window, "[", [.command, .shift], symbol: "arrow.left.square")
    static let showPreviousTabAlias = Self(String(localized: "Show Previous Tab"), #selector(BrowserWindowController.showPreviousPaneTab(_:)), .window, "\t", [.control, .shift], id: "showPreviousPaneTab:~1", symbol: "arrow.left.square")
    static let moveTabToOtherPane = Self(String(localized: "Move Tab to Other Pane", comment: "Menu: moves a pane's tab to the other pane"), #selector(BrowserWindowController.moveTabToOtherPane(_:)), .window, symbol: "rectangle.2.swap")
    static let newFolder = Self(String(localized: "New Folder"), #selector(BrowserViewController.newFolder(_:)), .browser, "n", [.command, .shift], symbol: "folder.badge.plus")
    static let newFolderWithSelection = Self(OperationLog.displayName(SelectionFolder.actionName),
        #selector(BrowserViewController.newFolderWithSelection(_:)), .browser, "n", [.command, .control], symbol: "folder.badge.plus")
    static let newFile = Self(String(localized: "New File"), #selector(BrowserViewController.newFile(_:)), .browser, "n", [.command, .option], symbol: "doc.badge.plus")
    static let openSelection = Self(String(localized: "Open"), #selector(BrowserViewController.openSelection(_:)), .browser, "o", symbol: "arrow.up.forward.app")
    static let showPackageContents = Self(String(localized: "Show Package Contents"), #selector(BrowserViewController.showPackageContents(_:)), .browser, symbol: "shippingbox")
    static let openArchiveAsFolder = Self(String(localized: "Open as Folder"), #selector(BrowserViewController.openArchiveAsFolder(_:)), .browser, symbol: "archivebox")
    static let objectDetails = Self(String(localized: "Object Details…"), #selector(BrowserViewController.showObjectDetails(_:)), .browser, symbol: "info.circle")
    static let copyDownloadLink = Self(String(localized: "Copy Download Link…"), #selector(BrowserViewController.copyDownloadLink(_:)), .browser, symbol: "link")
    static let editRemoteFile = Self(String(localized: "Edit in Local Editor…", comment: "Edit an SFTP file with an editor on this Mac"), #selector(BrowserViewController.editRemoteFile(_:)), .browser, symbol: "square.and.pencil")
    static let openInTerminal = Self(String(localized: "Open in Terminal"), #selector(BrowserViewController.openInTerminal(_:)), .browser, "t", [.command, .control], symbol: "terminal")
    static let askStrata = Self(String(localized: "Ask Strata Files…"), #selector(BrowserWindowController.askStrata(_:)), .window, "a", [.command, .option], symbol: "sparkles")
    static let showInFinder = Self(String(localized: "Show in Finder"), #selector(BrowserViewController.showInFinder(_:)), .browser, symbol: "macwindow")
    static let addToSidebar = Self(String(localized: "Add to Sidebar"), #selector(BrowserViewController.addToSidebar(_:)), .browser, symbol: "sidebar.left")
    static let previewWithMacOS = Self(String(localized: "Open in macOS Quick Look"), #selector(BrowserViewController.previewWithMacOS(_:)), .browser, symbol: "eye")
    static let toggleQuickLook = Self(String(localized: "Quick Look"), #selector(BrowserViewController.toggleQuickLook(_:)), .browser, "y", symbol: "eye")
    static let calculateSize = Self(String(localized: "Calculate Size"), #selector(BrowserViewController.calculateSize(_:)), .browser, symbol: "ruler")
    static let getInfo = Self(String(localized: "Get Info"), #selector(BrowserViewController.getInfo(_:)), .browser, symbol: "info.circle")
    static let renameSelection = Self(String(localized: "Rename"), #selector(BrowserViewController.renameSelection(_:)), .browser, symbol: "pencil")
    static let editTags = Self(String(localized: "Tags…"), #selector(BrowserViewController.editTags(_:)), .browser, symbol: "tag")
    static let compress = Self(String(localized: "Compress"), #selector(BrowserViewController.compress(_:)), .browser, symbol: "doc.zipper")
    static let compressWithOptions = Self(String(localized: "Compress with Options…"), #selector(BrowserViewController.compressWithOptions(_:)), .browser, symbol: "slider.horizontal.3")
    static let extract = Self(String(localized: "Extract"), #selector(BrowserViewController.extract(_:)), .browser, symbol: "archivebox")
    static let duplicate = Self(String(localized: "Duplicate"), #selector(BrowserViewController.duplicate(_:)), .browser, "d")
    static let share = Self(String(localized: "Share…"), #selector(BrowserViewController.share(_:)), .browser, symbol: "square.and.arrow.up")
    static let moveToTrash = Self(String(localized: "Move to Trash"), #selector(BrowserViewController.moveToTrash(_:)), .browser, "\u{8}", symbol: "trash")
    static let deleteImmediately = Self(String(localized: "Delete Immediately…"), #selector(BrowserViewController.deleteImmediately(_:)), .browser, "\u{8}", [.command, .option], symbol: "xmark.bin")
    static let ejectVolume = Self(String(localized: "Eject"), #selector(BrowserWindowController.ejectVolume(_:)), .window, "e", symbol: "eject")
    static let showHistory = Self(String(localized: "History…"), #selector(AppDelegate.showHistory(_:)), .application, "z", [.command, .option], symbol: "clock.arrow.circlepath")
    static let pasteAndMove = Self(String(localized: "Move Item Here"), #selector(BrowserViewController.pasteAndMove(_:)), .browser, "v", [.command, .option], symbol: "arrow.right.doc.on.clipboard")
    static let copyPath = Self(String(localized: "Copy Path"), #selector(BrowserViewController.copyPath(_:)), .browser, "c", [.command, .option], symbol: "link")
    static let biggerIcons = Self(String(localized: "Bigger Icons"), #selector(BrowserViewController.biggerIcons(_:)), .browser, "+", symbol: "plus.magnifyingglass")
    static let biggerIconsAlias = Self(String(localized: "Bigger Icons"), #selector(BrowserViewController.biggerIcons(_:)), .browser, "=", id: "biggerIcons:~1", symbol: "plus.magnifyingglass")
    static let smallerIcons = Self(String(localized: "Smaller Icons"), #selector(BrowserViewController.smallerIcons(_:)), .browser, "-", symbol: "minus.magnifyingglass")
    static let showViewOptions = Self(String(localized: "Show View Options…"), #selector(BrowserViewController.showViewOptions(_:)), .browser, "j", symbol: "slider.horizontal.3")
    static let toggleHiddenFiles = Self(hiddenFilesTitle(showing: false), #selector(BrowserViewController.toggleHiddenFiles(_:)), .browser, ".", [.command, .shift], symbol: "eye.slash")
    /// What toggling hidden files does now: the title its context menu, the palette and its toolbar button switch
    /// to. The View menu keeps one title, and a checkmark.
    static func hiddenFilesTitle(showing: Bool) -> String {
        showing ? String(localized: "Hide Hidden Files") : String(localized: "Show Hidden Files")
    }
    static let toggleDimIgnoredFiles = Self(dimIgnoredFilesTitle(dimming: false), #selector(BrowserViewController.toggleDimIgnoredFiles(_:)), .browser, symbol: "circle.lefthalf.filled")
    /// Only the palette describes the next action. Both menus use the same checked title.
    static func dimIgnoredFilesTitle(dimming: Bool) -> String {
        dimming ? String(localized: "Don’t Dim Ignored Files", comment: "Files that Git ignores look like any other")
            : String(localized: "Dim Ignored Files", comment: "Files that Git ignores look faded")
    }
    static let toggleFoldersFirst = Self(String(localized: "Keep Folders on Top"), #selector(BrowserViewController.toggleFoldersFirst(_:)), .browser, symbol: "folder")
    static let toggleDualPane = Self(String(localized: "Dual Pane"), #selector(BrowserWindowController.toggleDualPane(_:)), .window, "\\", symbol: "rectangle.split.2x1")
    static func paneLayout(stacked: Bool) -> Self {
        let title = stacked ? String(localized: "Stack Panes Vertically", comment: "Checked when the two folders appear one above the other")
            : String(localized: "Show Panes Side by Side")
        return Self(title, #selector(BrowserWindowController.toggleStackedPanes(_:)), .window,
                    symbol: stacked ? "rectangle.split.1x2" : "rectangle.split.2x1")
    }
    static let focusOtherPane = Self(String(localized: "Focus Other Pane"), #selector(BrowserWindowController.focusOtherPane(_:)), .window, "\\", [.command, .option], symbol: "arrow.left.arrow.right")
    static let swapPanes = Self(String(localized: "Swap Panes", comment: "Menu: the two panes trade places"),
        #selector(BrowserWindowController.swapPanes(_:)), .window, "\\", [.command, .control], symbol: "arrow.left.arrow.right.square")
    static let showGitChanges = Self(String(localized: "Show Git Changes…"), #selector(BrowserWindowController.showGitChanges(_:)), .window, symbol: "plus.forwardslash.minus")
    static let compareSelectedFiles = Self(String(localized: "Compare Selected Files…"), #selector(BrowserWindowController.compareSelectedFiles(_:)), .window, symbol: "doc.on.doc")
    static let compareImages = Self(String(localized: "Compare Images"), #selector(BrowserWindowController.compareImages(_:)), .window, symbol: "rectangle.split.2x1")
    static let compareWithOtherPane = Self(String(localized: "Compare with Other Pane…"), #selector(BrowserWindowController.compareWithOtherPane(_:)), .window, symbol: "arrow.left.arrow.right.square")
    static let toggleSidebar = Self(String(localized: "Toggle Sidebar"), #selector(NSSplitViewController.toggleSidebar(_:)), .split, "s", [.command, .control])
    static let toggleFolderTree = Self(String(localized: "Folder Tree in Sidebar"), #selector(BrowserWindowController.toggleFolderTree(_:)), .window, symbol: "list.bullet.indent")
    static let toggleInspector = Self(String(localized: "Toggle Inspector"), #selector(NSSplitViewController.toggleInspector(_:)), .split, "i", symbol: "sidebar.right")
    static let showCommandPalette = Self(String(localized: "Command Palette…"), #selector(BrowserWindowController.showCommandPalette(_:)), .window, "k", symbol: "command")
    static let focusSearch = Self(String(localized: "Search"), #selector(BrowserWindowController.focusSearch(_:)), .window, "f", symbol: "magnifyingglass")
    static let reloadFolder = Self(String(localized: "Reload"), #selector(BrowserViewController.reloadFolder(_:)), .browser, "r", symbol: "arrow.clockwise")
    static let goBack = Self(String(localized: "Back"), #selector(BrowserWindowController.goBack(_:)), .window, "[", symbol: "chevron.left")
    static let goForward = Self(String(localized: "Forward"), #selector(BrowserWindowController.goForward(_:)), .window, "]", symbol: "chevron.right")
    static let goRecents = Self(String(localized: "Recents"), #selector(BrowserWindowController.goRecents(_:)), .window, "f", [.command, .shift], symbol: "clock")
    static let goHome = Self(String(localized: "Home"), #selector(BrowserWindowController.goHome(_:)), .window, "h", [.command, .shift], symbol: "house")
    static let goDesktop = Self(String(localized: "Desktop"), #selector(BrowserWindowController.goDesktop(_:)), .window, "d", [.command, .shift], symbol: "menubar.dock.rectangle")
    static let goDocuments = Self(String(localized: "Documents"), #selector(BrowserWindowController.goDocuments(_:)), .window, "o", [.command, .shift], symbol: "doc")
    static let goDownloads = Self(String(localized: "Downloads"), #selector(BrowserWindowController.goDownloads(_:)), .window, "l", [.command, .option], symbol: "arrow.down.circle")
    static let goApplications = Self(String(localized: "Applications"), #selector(BrowserWindowController.goApplications(_:)), .window, "a", [.command, .shift], symbol: "square.grid.2x2")
    static let goTrash = Self(String(localized: "Trash"), #selector(BrowserWindowController.goTrash(_:)), .window, symbol: "trash")
    static let goToFolder = Self(String(localized: "Go to Folder…"), #selector(BrowserWindowController.goToFolder(_:)), .window, "g", [.command, .shift], symbol: "folder.badge.questionmark")
    static let editLocation = Self(String(localized: "Edit Location"), #selector(BrowserWindowController.goToFolder(_:)), .window, "l", id: "go.editLocation", symbol: "character.cursor.ibeam")
    static let manageConnections = Self(String(localized: "Manage Connections…"), #selector(BrowserWindowController.manageConnections(_:)), .window, symbol: "network")
    static let connectToServer = Self(String(localized: "Connect to Server…"), #selector(BrowserWindowController.connectToServer(_:)), .window, "k", [.command, .option], symbol: "network")
    static let showTransfers = Self(TransfersToolbarItem.localizedLabel, #selector(BrowserWindowController.showTransfers(_:)), .window, symbol: "arrow.left.arrow.right")
    static let toggleShelf = Self(String(localized: "Shelf"), #selector(AppDelegate.toggleShelf(_:)), .application, "s", [.command, .option], symbol: "tray")
    static let showShortcuts = Self(String(localized: "Keyboard Shortcuts"), #selector(AppDelegate.showShortcuts(_:)), .application, "/", symbol: "keyboard")
    static let copyToOtherPane = Self(String(localized: "Copy to Other Pane"), #selector(BrowserWindowController.copyToOtherPane(_:)), .window, function(NSF5FunctionKey), [], symbol: "rectangle.on.rectangle")
    static let moveToOtherPane = Self(String(localized: "Move to Other Pane"), #selector(BrowserWindowController.moveToOtherPane(_:)), .window, function(NSF6FunctionKey), [], symbol: "rectangle.righthalf.inset.filled.arrow.right")
    static let goToEnclosingFolder = Self(String(localized: "Enclosing Folder"), #selector(BrowserWindowController.goToEnclosingFolder(_:)), .window, function(NSUpArrowFunctionKey), symbol: "arrow.up")
    static let openDown = Self(String(localized: "Open Selection"), #selector(BrowserViewController.openSelection(_:)), .browser, function(NSDownArrowFunctionKey), id: "go.openSelection", symbol: "arrow.down")
    static let copy = Self(String(localized: "Copy"), #selector(BrowserViewController.copy(_:)), .browser, "c")
    static let cut = Self(String(localized: "Cut"), #selector(BrowserViewController.cut(_:)), .browser, "x")
    static let paste = Self(String(localized: "Paste"), #selector(BrowserViewController.paste(_:)), .browser, "v")
    static let putBack = Self(String(localized: "Put Back"), #selector(BrowserViewController.putBack(_:)), .browser, symbol: "tray.and.arrow.up")
    static let addToShelf = Self(String(localized: "Add to Shelf"), #selector(BrowserViewController.addToShelf(_:)), .browser, symbol: "tray.and.arrow.down")
    static let checkAppsForUpdates = Self(String(localized: "Check for Updates…"), #selector(BrowserViewController.checkAppsForUpdates(_:)), .browser, symbol: "arrow.down.app")

    static func groupBy(_ grouping: FolderGrouping) -> Self {
        var command = Self(grouping.title, #selector(BrowserViewController.groupBy(_:)), .browser,
                           id: "groupBy." + grouping.rawValue, symbol: "rectangle.3.group")
        command.representedObject = grouping.rawValue
        return command
    }

    static func view(_ mode: BrowserViewMode) -> Self {
        var command = Self(mode.menuTitle, #selector(BrowserWindowController.syncViewMode(_:)), .window, mode.keyEquivalent,
                           id: "syncViewMode:" + (mode.rawValue == 0 ? "" : "#\(mode.rawValue)"), symbol: mode.symbolName)
        command.tag = mode.rawValue
        return command
    }

    static func customAction(_ action: CustomAction) -> Self {
        Self(action.name, #selector(BrowserWindowController.performCustomAction(_:)), .window,
             id: action.commandID, symbol: action.icon)
    }

    static func container(_ action: ContainerAction) -> Self {
        var command = Self(ContainerControl.title(action), #selector(BrowserViewController.containerAction(_:)), .browser,
                           id: "containerAction:" + action.rawValue, symbol: ContainerControl.symbol(action))
        command.representedObject = action.rawValue
        return command
    }

    private static func function(_ key: Int) -> String {
        UnicodeScalar(key).map { String(Character($0)) } ?? ""
    }
}

extension CustomAction {
    private static let commandPrefix = "customAction."
    var commandID: String { Self.commandPrefix + id.uuidString }

    static func commandID(_ raw: String) -> UUID? {
        guard raw.hasPrefix(commandPrefix), let id = UUID(actionIdentifier: raw.dropFirst(commandPrefix.count)),
              raw == commandPrefix + id.uuidString else { return nil }
        return id
    }
}
