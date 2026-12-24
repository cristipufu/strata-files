import AppKit
import StrataActions
import Combine
import StrataSupport
import SwiftUI

/// ⌘, — the standard toolbar-tabbed settings window, each pane a SwiftUI form.
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    static let shared: SettingsWindowController = {
        let services = BrowserServices.shared
        return SettingsWindowController(preferences: services.preferences, userThemes: .shared,
                                        tags: services.tags, actions: services.customActions, shortcuts: services.shortcuts)
    }()
    let tagManagement: TagManagement
    private let room: SettingsRoom
    let settingsFocus: SettingsFocus
    let themeChoices: ThemeChoices
    private let preferences: Prefs
    private let userThemes: UserThemes

    /// `preferences` and `userThemes`: whose color themes Appearance offers, and whose themes folder is read again
    /// as Settings comes forward.
    init(preferences: Prefs, userThemes: UserThemes, tags: TagStore, actions: CustomActionStore, shortcuts: ShortcutStore) {
        let tagManagement = TagManagement(store: tags)
        self.tagManagement = tagManagement
        self.preferences = preferences
        self.userThemes = userThemes
        let themeChoices = ThemeChoices(preferences: preferences, userThemes: userThemes)
        self.themeChoices = themeChoices
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        let room = SettingsRoom()
        self.room = room
        let focus = SettingsFocus()
        settingsFocus = focus
        func pane(_ page: SettingsPage, _ symbol: String, _ view: some View) -> NSTabViewItem {
            let title = page.title
            let content = Self.paneContent(page, view, preferences: preferences)
            // Each pane reports its own height. A pane taller than the screen scrolls (see `fitToScreen`).
            let host = NSHostingController(rootView: SettingsPaneView(room: room, focus: focus, page: page, content: content))
            host.sizingOptions = [.preferredContentSize]
            host.title = title
            let item = NSTabViewItem(viewController: host)
            item.label = title
            item.identifier = page.rawValue
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            return item
        }
        tabs.addTabViewItem(pane(.general, "gearshape", GeneralSettings(preferences: preferences)))
        tabs.addTabViewItem(pane(.search, "magnifyingglass", IndexSettings()))
        tabs.addTabViewItem(pane(.terminal, "terminal", TerminalSettings()))
        tabs.addTabViewItem(pane(.appearance, "paintbrush", AppearanceSettings(themes: themeChoices, preferences: preferences)))
        tabs.addTabViewItem(pane(.tags, "tag", TagSettings(editing: TagEditing(management: tagManagement))))
        tabs.addTabViewItem(pane(.shortcuts, "keyboard", ShortcutSettings(store: shortcuts)))
        tabs.addTabViewItem(pane(.actions, "play.circle", ActionSettings(store: actions).settingAnchor(.customActions)))
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        // Settings joins Strata’s full-screen Space instead of taking focus back to its old desktop.
        window.collectionBehavior = [.auxiliary, .moveToActiveSpace, .fullScreenAuxiliary, .fullScreenDisallowsTiling]
        window.tabbingMode = .disallowed
        window.title = String(localized: "General", comment: "Settings pane: general settings")
        super.init(window: window)
        window.delegate = self
        ThemeStyle.bind(window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show() {
        fitToScreen()
        if window?.isVisible != true { window?.center() }
        showWindow(nil)
    }

    static func present(_ id: SettingID) { shared.reveal(id) }
    static func presentPage(_ page: SettingsPage) { shared.openPage(page) }

    func reveal(_ id: SettingID, present: Bool = true) {
        guard let entry = SettingsCatalog.entry(for: id), entry.page != .viewOptions,
              selectPage(entry.page) else { return }
        settingsFocus.reveal(entry)
        if present { show() }
    }

    func openPage(_ page: SettingsPage, present: Bool = true) {
        guard selectPage(page) else { return }
        settingsFocus.clear()
        if present { show() }
    }

    private func selectPage(_ page: SettingsPage) -> Bool {
        guard let tabs = window?.contentViewController as? NSTabViewController,
              let index = tabs.tabViewItems.firstIndex(where: { ($0.identifier as? String) == page.rawValue }) else { return false }
        tabs.selectedTabViewItemIndex = index
        return true
    }

    func windowWillClose(_ notification: Notification) { settingsFocus.clear(); tagManagement.cancel() }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        guard let tabs = window.contentViewController as? NSTabViewController,
              tabs.tabViewItems.indices.contains(tabs.selectedTabViewItemIndex),
              tabs.tabViewItems[tabs.selectedTabViewItemIndex].identifier as? String == SettingsPage.tags.rawValue else { return nil }
        return tagManagement.busy ? nil : tagManagement.undo
    }

    /// A theme file added or changed since the folder was last read shows up as Settings comes forward, from the
    /// editor it was written in too: trying one needs no relaunch.
    func windowDidBecomeKey(_ notification: Notification) {
        Task { [preferences, userThemes] in await preferences.readThemes(of: userThemes) }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        fitToScreen()
    }

    /// The tallest a pane gets on a big screen: a settings window, not a page; a longer pane scrolls.
    private static let tallestPane: CGFloat = 520

    /// How tall a pane may be: `tallestPane`, or less when the screen the window is on has less room under the title
    /// and the tabs.
    private func fitToScreen() {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        let chrome = window.frame.height - window.contentLayoutRect.height
        let height = max(240, min(Self.tallestPane, screen.visibleFrame.height - chrome))
        if room.height != height { room.height = height }
    }
}

/// The tallest a Settings pane may be (see `SettingsWindowController.fitToScreen`).
private final class SettingsRoom: ObservableObject {
    @Published var height: CGFloat = 520
}

/// A Settings pane: as tall as its form, up to `room`, scrolling past that.
private struct SettingsPaneView<Content: View>: View {
    @ObservedObject var room: SettingsRoom
    @ObservedObject var focus: SettingsFocus
    let page: SettingsPage
    let content: Content

    var body: some View {
        SettingsScrollTarget(focus: focus, page: page) {
            ScrollView { content.frame(width: 520).fixedSize(horizontal: false, vertical: true) }
        }
            .frame(width: 520)
            .frame(maxHeight: room.height)
            .modifier(ThemedFormBackground())
    }
}

/// A switch can have other writers, such as a browser menu in another window.
private struct PrefToggle: View {
    let title: String.LocalizationValue
    let caption: String.LocalizationValue?
    let get: () -> Bool
    let set: (Bool) -> Void
    var updates: NotificationCenter.Publisher?
    @State private var value = false

    var body: some View {
        if let updates {
            control.onReceive(updates) { _ in value = get() }
        } else {
            control
        }
    }

    private var control: some View {
        Toggle(isOn: Binding(get: { value }, set: { value = $0; set($0) })) {
            Text(String(localized: title))
            if let caption { Text(String(localized: caption)) }
        }
        .onAppear { value = get() }
    }
}

private struct GeneralSettings: View {
    let preferences: Prefs
    @State private var returnOpens: Bool
    @State private var isFileViewer = FileViewer.isStrata

    init(preferences: Prefs) {
        self.preferences = preferences
        _returnOpens = State(initialValue: preferences.returnOpens)
    }

    private var browsingChanges: NotificationCenter.Publisher {
        preferences.notifications.publisher(for: .prefsChanged)
    }

    var body: some View {
        Form {
            LanguageSection().settingAnchor(.language)
            Section("Browsing") {
                PrefToggle(title: "Show hidden files", caption: "Also ⇧⌘. in any window.",
                           get: { preferences.showHidden }, set: { preferences.showHidden = $0 },
                           updates: browsingChanges).settingAnchor(.hiddenFiles)
                PrefToggle(title: "Keep folders on top", caption: nil,
                           get: { preferences.foldersFirst }, set: { preferences.foldersFirst = $0 },
                           updates: browsingChanges).settingAnchor(.foldersFirst)
                PrefToggle(title: "Address bar in each pane",
                           caption: "In Dual Pane, each side has its own path bar instead of just the folder name.",
                           get: { preferences.dualPaneAddressBars }, set: { preferences.dualPaneAddressBars = $0 },
                           updates: browsingChanges).settingAnchor(.addressBars)
                PrefToggle(title: "Open new tabs in each pane",
                           caption: "⌘T opens a tab in the pane that has focus instead of a window tab. Each pane keeps its own tabs.",
                           get: { preferences.tabsInPanes }, set: { preferences.tabsInPanes = $0 },
                           updates: browsingChanges).settingAnchor(.tabsInPanes)
                PrefToggle(title: "Reopen windows from last time", caption: "Windows, tabs and panes come back when Strata Files starts.",
                           get: { preferences.reopenWindows }, set: { preferences.reopenWindows = $0 }).settingAnchor(.reopenWindows)
                PrefToggle(title: "Open archives like folders",
                           caption: "Opening a zip (or tar, 7z, rar…) shows what's inside; copy things out from there. Extract unpacks it.",
                           get: { preferences.openArchivesAsFolders }, set: { preferences.openArchivesAsFolders = $0 }).settingAnchor(.archives)
                PrefToggle(title: "Use macOS Quick Look",
                           caption: "Press Space to preview items with macOS and your installed Quick Look extensions.",
                           get: { preferences.useSystemQuickLook }, set: { preferences.useSystemQuickLook = $0 }).settingAnchor(.quickLook)
                PrefToggle(title: "Autoplay videos in Strata Files Quick Look", caption: nil,
                           get: { preferences.autoplayVideoPreviews }, set: { preferences.autoplayVideoPreviews = $0 }).settingAnchor(.autoplayVideoPreviews)
                Picker("Return key", selection: Binding(get: { returnOpens }, set: { returnOpens = $0; preferences.returnOpens = $0 })) {
                    Text("Renames the selection (like Finder)").tag(false)
                    Text("Opens the selection").tag(true)
                }.settingAnchor(.returnKey)
                PrefToggle(title: "Double-click on the background opens the enclosing folder",
                           caption: "Like ⌘↑. A double-click beside the items in List, Icons and Gallery goes up one folder.",
                           get: { preferences.doubleClickBackgroundOpensParent },
                           set: { preferences.doubleClickBackgroundOpensParent = $0 }).settingAnchor(.doubleClickBackground)
                NewWindowFolderSettings(preferences: preferences).settingAnchor(.newWindowFolder)
            }
            Section("New Files") {
                NewFileExtensionField().settingAnchor(.newFileExtension)
            }
            UpdatesSection().settingAnchor(.updates)
            Section("Copying") {
                PrefToggle(title: "Verify copies",
                           caption: "Reads every copied file back and compares it with the original. Slower, but catches failing disks and cables.",
                           get: { preferences.verifyCopies }, set: { preferences.verifyCopies = $0 }).settingAnchor(.verifyCopies)
            }
            Section("Git") {
                PrefToggle(title: "Git integration",
                           caption: "Shows each file’s status, the branch in the path bar and the Git card in the inspector. Turned off, Strata Files never runs git, and project cleanup offers nothing, since it can’t tell what git tracks.",
                           get: { preferences.gitIntegration }, set: { preferences.gitIntegration = $0 },
                           updates: preferences.notifications.publisher(for: .gitIntegrationChanged, object: preferences)).settingAnchor(.gitIntegration)
                PrefToggle(title: "Dim ignored files", caption: "Files that Git ignores look faded.",
                           get: { preferences.dimsIgnoredFiles }, set: { preferences.dimsIgnoredFiles = $0 },
                           updates: preferences.notifications.publisher(for: .dimsIgnoredFilesChanged, object: preferences)).settingAnchor(.dimIgnoredFiles)
            }
            Section("Dock") {
                PrefToggle(title: "Search box in the Dock",
                           caption: "A search box next to Strata Files in the Dock finds apps, files and folders as you type. Strata Files needs Accessibility access to place it, and keeps a few empty tiles in the Dock for it.",
                           get: { preferences.dockSearch }, set: {
                               preferences.dockSearch = $0
                               DockSearch.shared.apply(enabled: $0)
                           }).settingAnchor(.dockSearch)
            }
            Section {
                Toggle(isOn: Binding(get: { isFileViewer }, set: { isFileViewer = $0; FileViewer.setStrata($0) })) {
                    Text("Open “Reveal in Finder” in Strata Files")
                    Text("Apps that show files in Finder (Show in Finder, Reveal) open Strata Files instead. Applies to apps launched after the change.")
                }.settingAnchor(.defaultFileBrowser)
            } header: {
                Text("Default File Browser")
            }
            Section("Command Line") {
                // The command's name, as typed: not translated.
                LabeledContent {
                    Button("Install…") { CommandLineTool.install() }.settingAnchor(.commandLine)
                } label: {
                    Text(verbatim: StrataCommandLine.name)
                }
                Text("Then `stratafiles .` opens the current folder in Strata Files, and `stratafiles -s \"ext:pdf invoice\"` searches.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .modifier(ThemedFormBackground())
    }
}

/// The extension File ▸ New File gives a file. Saved as you type, once it's one an extension can be.
private struct NewFileExtensionField: View {
    @State private var text = Prefs.shared.newFileExtension

    var body: some View {
        LabeledContent("Extension") {
            ThemeTextField(String(localized: "Extension"), text: Binding(get: { text }, set: { typed in
                text = typed
                if FileOps.newFileExtension(typed) != nil { Prefs.shared.newFileExtension = typed }
            }))
        }
        if let ext = FileOps.newFileExtension(text) {
            let name = FileOps.newFileName(extension: ext)
            Text(String(localized: "File ▸ New File makes an empty “\(name)”. Leave the extension empty for none.",
                        comment: "Settings caption; placeholder: the new file's name, like “untitled.txt”"))
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            Text("An extension can only have letters, numbers, “-”, “_” and “+”.")
                .font(.callout)
                .foregroundStyle(.red)
        }
    }
}

private struct IndexSettings: View {
    @State private var status = ""
    @State private var hasAccess = Privacy.hasFullDiskAccess
    @State private var indexes = FileIndex.shared.isOn

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { indexes }, set: { FileIndex.shared.turn(on: $0); refresh() })) {
                    Text("Index files")
                    Text("Search across your Mac, Recents, Duplicates and instant folder sizes use the index. Turned off, it stops, frees its memory and is deleted from disk: folder sizes are measured when you ask, and search reads the folder you’re in.")
                }
                .settingAnchor(.indexFiles)
                LabeledContent("Status", value: status)
                LabeledContent(String(localized: "Covers", comment: "Settings ▸ Search & Index: which folders the index includes"),
                               value: String(localized: "Your home folder and Applications"))
                LabeledContent("Rebuild") {
                    Button("Rebuild Index") { FileIndex.shared.rebuild() }.settingAnchor(.rebuildIndex)
                }
                .disabled(!indexes)
            } header: {
                Text("Index", comment: "Settings ▸ Search & Index: section about the file index")
            }
            IndexExclusionSettings(index: .shared).disabled(!indexes)
            Section {
                LabeledContent("Full Disk Access") {
                    if hasAccess {
                        Label(String(localized: "On", comment: "Settings: Full Disk Access is granted"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Open Privacy Settings…") { NSWorkspace.shared.open(Privacy.settingsURL) }
                    }
                }
                .settingAnchor(.fullDiskAccess)
                if !hasAccess {
                    Text("Without it, Desktop, Documents and Downloads are indexed only after you open them in Strata Files, and other apps’ data is skipped.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Access", comment: "Settings ▸ Search & Index: section about Full Disk Access")
            }
            Section {
                syntax("invoice 2026", "names containing all words")
                syntax("ext:pdf;png  or  *.pdf", "file extensions")
                syntax("kind:image|video|audio|doc|code|archive|app|folder", "kind of item")
                syntax("size:>100mb  size:1mb..1gb", "size")
                syntax("modified:today  modified:<7d  modified:2026", "date modified")
                syntax("in:~/Documents  in:github", "inside a folder (path or name)")
                syntax("github/acme  !draft  \"exact phrase\"", "folder/name, exclude a word, phrase")
            } header: { Text("Search Syntax").settingAnchor(.searchSyntax) }
        }
        .formStyle(.grouped)
        .modifier(ThemedFormBackground())
        .onAppear(perform: refresh)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { refresh() }
            }
        }
    }

    private func syntax(_ example: String, _ meaning: String.LocalizationValue) -> some View {
        LabeledContent {
            Text(String(localized: meaning)).foregroundStyle(.secondary)
        } label: {
            Text(example).font(.system(.callout, design: .monospaced))
        }
    }

    private func refresh() {
        Privacy.refresh()
        hasAccess = Privacy.hasFullDiskAccess
        indexes = FileIndex.shared.isOn
        guard indexes else {
            status = String(localized: "Off", comment: "Settings ▸ Search & Index: the index is turned off")
            return
        }
        switch FileIndex.shared.phase {
        case .loading: status = String(localized: "Loading…")
        case .updating: status = String(localized: "Updating index…")
        case .unavailable: status = String(localized: "Index updates unavailable")
        case .scanning(let items): status = String(localized: "Indexing… \(items) items so far", comment: "plural")
        case .ready: status = String(localized: "\(FileIndex.shared.itemCount) items · up to date", comment: "plural")
        }
    }
}

/// The system-wide "file viewer" that `NSWorkspace.activateFileViewerSelecting` (Reveal in Finder) talks to.
enum FileViewer {
    private static let key = "NSFileViewer"

    static var isStrata: Bool {
        UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[key] as? String == Bundle.main.bundleIdentifier
    }

    static func setStrata(_ on: Bool) {
        var global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain) ?? [:]
        if on { global[key] = Bundle.main.bundleIdentifier } else { global.removeValue(forKey: key) }
        UserDefaults.standard.setPersistentDomain(global, forName: UserDefaults.globalDomain)
    }
}

private enum CommandLineTool {
    static func install() {
        let directory = URL(filePath: "/usr/local/bin", directoryHint: .isDirectory)
        let installation = CommandLineInstallation(app: Bundle.main.bundleURL, directory: directory)
        let alert = NSAlert()
        do {
            switch try installation.install() {
            case .installed:
                alert.messageText = String(localized: "Installed the stratafiles command.")
                alert.informativeText = String(localized: "Try “stratafiles .” in a terminal.")
            case .alreadyInstalled:
                alert.messageText = String(localized: "The stratafiles command is already installed.")
            case .occupied:
                alert.messageText = String(localized: "The name “stratafiles” is already in use.")
                alert.informativeText = String(localized: "/usr/local/bin/stratafiles was left unchanged.")
            case .administratorCommand(let command):
                alert.messageText = String(localized: "Install the stratafiles command")
                alert.informativeText = String(localized: "/usr/local/bin isn’t writable without an administrator password. Run this in a terminal:\n\n\(command)",
                                               comment: "The last part is a shell command")
                alert.addButton(withTitle: String(localized: "Copy Command"))
                alert.addButton(withTitle: String(localized: "Close", comment: "Alert button: close this message"))
                if alert.runModal() == .alertFirstButtonReturn {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                }
                return
            }
        } catch {
            alert.messageText = String(localized: "Couldn’t install the stratafiles command.")
            alert.informativeText = error.localizedDescription
        }
        alert.runModal()
    }
}

private extension SettingsWindowController {
    @ViewBuilder static func paneContent(_ page: SettingsPage, _ view: some View, preferences: Prefs) -> some View {
        if page == .actions {
            VStack(alignment: .leading, spacing: 0) {
                view
                VStack(alignment: .leading, spacing: 8) {
                    PrefToggle(title: "Ask before running custom actions", caption: nil,
                               get: { preferences.confirmCustomActions }, set: { preferences.confirmCustomActions = $0 })
                        .toggleStyle(.switch)
                        .settingAnchor(.confirmCustomActions)
                    Text(String(localized: "Strata Files can’t undo changes made by custom actions."))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding([.horizontal, .bottom], 20)
            }
        } else {
            view
        }
    }
}
