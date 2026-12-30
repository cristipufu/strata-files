import AppKit
import SwiftUI

final class ViewOptionsWindowController: NSWindowController, NSWindowDelegate {
    private let folderOptions: FolderViewOptions
    let settingsFocus: SettingsFocus

    init(settings: FolderViewSettings) {
        let model = FolderViewOptions(settings: settings)
        folderOptions = model
        let focus = SettingsFocus()
        settingsFocus = focus
        let contentSize = NSSize(width: 410, height: 650)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: contentSize),
                            styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = String(localized: "View Options", comment: "Title of the window opened with Command-J")
        let host = NSHostingController(rootView: SettingsScrollTarget(focus: focus, page: .viewOptions) {
            ViewOptionsView(folderOptions: model)
        })
        // The panel owns its size; the scrollable Form has no useful intrinsic height.
        host.sizingOptions = []
        panel.contentViewController = host
        panel.setContentSize(contentSize)
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self
        ThemeStyle.bind(panel)
        panel.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(for browser: BrowserViewController) { folderOptions.bind(browser); showWindow(nil) }

    func reveal(_ id: SettingID, for browser: BrowserViewController, present: Bool = true) {
        guard let entry = SettingsCatalog.entry(for: id), entry.page == .viewOptions,
              browser.preferences === folderOptions.settings.preferences,
              !id.requiresFolder || browser.canRememberFolderPresentation else { return }
        folderOptions.bind(browser)
        settingsFocus.reveal(entry)
        if present { showWindow(nil) }
    }

    func windowWillClose(_ notification: Notification) { settingsFocus.clear(); folderOptions.unbind() }
}

struct ViewOptionsView: View {
    let preferences: Prefs
    @ObservedObject private var folderOptions: FolderViewOptions
    @State private var options: IconViewOptions
    @State private var previews: Bool
    @State private var alternatingRows: Bool
    @State private var showNameExtensions: Bool
    @State private var fitColumnWidths: Bool
    @State private var hiddenColumns: Set<String>

    init(folderOptions: FolderViewOptions) {
        self.folderOptions = folderOptions
        let preferences = folderOptions.settings.preferences
        self.preferences = preferences
        _options = State(initialValue: preferences.iconViewOptions)
        _alternatingRows = State(initialValue: preferences.alternatingRows)
        _showNameExtensions = State(initialValue: preferences.showListNameExtensions)
        _previews = State(initialValue: preferences.showIconPreviews)
        _fitColumnWidths = State(initialValue: preferences.fitColumnWidths)
        _hiddenColumns = State(initialValue: preferences.hiddenListColumns)
    }

    var body: some View {
        Form {
            Section("Folder") {
                Text(folderOptions.folderName).lineLimit(1).truncationMode(.middle)
                Picker("View", selection: Binding(get: { folderOptions.presentation.mode }, set: { folderOptions.chooseMode($0) })) {
                    ForEach(BrowserViewMode.ordered, id: \.rawValue) { Text($0.title).tag($0) }
                }.settingAnchor(.folderView)
                Picker("Group By", selection: Binding(get: { folderOptions.presentation.grouping }, set: { folderOptions.chooseGrouping($0) })) {
                    ForEach(FolderGrouping.allCases, id: \.self) { Text($0.title).tag($0) }
                }.disabled(!folderOptions.presentation.mode.supportsGrouping).settingAnchor(.folderGrouping)
                Picker("Sort By", selection: Binding(get: { folderOptions.presentation.sort.key }, set: { folderOptions.chooseSort($0) })) {
                    ForEach(SortKey.allCases, id: \.rawValue) { key in
                        Text(key == .name ? String(localized: "Name") : ListColumn(rawValue: key.rawValue)?.title ?? key.rawValue).tag(key)
                    }
                }.settingAnchor(.folderSort)
                Toggle(String(localized: "Ascending", comment: "Sort direction for the current folder"), isOn: Binding(get: { folderOptions.presentation.sort.ascending }, set: { folderOptions.chooseAscending($0) }))
                Toggle(String(localized: "Tabular digits", comment: "Use equal-width digits in filenames in the list view"),
                       isOn: Binding(get: { folderOptions.presentation.tabularDigits }, set: { folderOptions.chooseTabularDigits($0) }))
                    .toggleStyle(.switch)
                HStack {
                    Button(String(localized: "Use as Defaults", comment: "Use this folder’s view, sort and icon size for folders without a saved choice"), action: folderOptions.useAsDefaults)
                    Button("Reset", action: folderOptions.reset)
                }
            }
            .disabled(!folderOptions.canEditFolder)
            Section("Icons") {
                // Swift 6.3 crashes compiling an actor-isolated method reference as this binding's setter.
                Slider(value: Binding(get: { folderOptions.presentation.iconSize }, set: { folderOptions.chooseIconSize($0) }), in: FolderPresentation.iconSizeRange) {
                    Text("Icon size")
                }
                .disabled(!folderOptions.canEditFolder)
                .settingAnchor(.iconSize)
                Toggle("Show item info", isOn: $options.showsInfo).settingAnchor(.itemInfo)
                Picker("Folder info", selection: $options.folderInfo) {
                    Text("Item count").tag(FolderIconInfo.itemCount)
                    Text("Total size").tag(FolderIconInfo.size)
                }
                .disabled(!options.showsInfo).settingAnchor(.folderInfo)
                Text("Pictures and movies show their dimensions. Other files show their size.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Show icon previews", isOn: Binding(get: { previews }, set: { previews = $0; preferences.showIconPreviews = $0 }))
            }
            Section("Columns") {
                Toggle(String(localized: "Automatically fit columns to filenames", comment: "Column view width option"),
                       isOn: Binding(get: { fitColumnWidths }, set: { preferences.fitColumnWidths = $0 }))
                    .settingAnchor(.fitColumnWidths)
            }
            Section {
                Toggle("Alternating row colors", isOn: Binding(get: { alternatingRows }, set: { alternatingRows = $0; preferences.alternatingRows = $0 }))
                Toggle("Show extensions in Name column", isOn: Binding(get: { showNameExtensions }, set: { showNameExtensions = $0; preferences.showListNameExtensions = $0 })).settingAnchor(.nameExtensions)
                ForEach(ListColumn.allCases, id: \.self) { column in
                    Toggle(column.title, isOn: Binding(get: { !hiddenColumns.contains(column.rawValue) }, set: { shown in
                        if shown { hiddenColumns.remove(column.rawValue) } else { hiddenColumns.insert(column.rawValue) }
                        preferences.hiddenListColumns = hiddenColumns
                    }))
                }
            } header: { Text("List columns").settingAnchor(.listColumns) }
            Text(String(localized: "Other options apply to all windows.", comment: "View Options: folder view, sort and icon size are saved per folder; the remaining appearance options are shared")).font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .modifier(ThemedFormBackground())
        .onChange(of: options) { _, value in
            if value != preferences.iconViewOptions { preferences.iconViewOptions = value }
        }
        .onReceive(preferences.notifications.publisher(for: .viewOptionsChanged)) { _ in
            options = preferences.iconViewOptions
            folderOptions.refresh()
        }
        .onReceive(preferences.notifications.publisher(for: .appearanceChanged)) { _ in previews = preferences.showIconPreviews }
        .onReceive(preferences.notifications.publisher(for: .alternatingRowsChanged, object: preferences)) { _ in alternatingRows = preferences.alternatingRows }
        .onReceive(preferences.notifications.publisher(for: .fitColumnWidthsChanged, object: preferences)) { _ in fitColumnWidths = preferences.fitColumnWidths }
        .onReceive(preferences.notifications.publisher(for: .listNamesChanged, object: preferences)) { _ in showNameExtensions = preferences.showListNameExtensions }
        .onReceive(preferences.notifications.publisher(for: .listColumnsChanged)) { _ in hiddenColumns = preferences.hiddenListColumns }
    }
}
