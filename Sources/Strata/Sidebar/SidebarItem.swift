import AppKit

final class SidebarSection {
    static let devicesID = "devices"
    static let locationsID = "locations"
    /// Names the section in code ("favorites"); `title` is what's shown, in your language.
    let id: String
    let title: String
    let items: [SidebarItem]
    let isEnabled: Bool

    init(id: String, title: String, items: [SidebarItem], isEnabled: Bool = true) {
        self.id = id
        self.title = title
        self.items = items
        self.isEnabled = isEnabled
    }
}

extension NSPasteboard.PasteboardType {
    static let sidebarSection = NSPasteboard.PasteboardType("dev.strata.sidebar-section")
    /// A favorite being reordered, or a folder being added to Favorites, inside the sidebar (never a file URL: dropping it
    /// elsewhere mustn't move the folder).
    static let sidebarFavorite = NSPasteboard.PasteboardType("dev.strata.sidebar-favorite")
}

/// Where a sidebar row takes you.
enum SidebarTarget: Equatable {
    case folder(URL)
    case tags
    case recents
    case search(SavedSearch)
    case duplicates
    case largeFiles
    /// The containers of the engine Strata found.
    case containers
    /// A saved workspace, by name: opens its window (it's never where you are, so it's never selected).
    case workspace(String)
    /// A saved SFTP server or bucket, by ID: connects and shows its files.
    case server(String)
}

final class SidebarItem {
    enum PlaceKind { case shortcut, disk, cloudFolder }

    let title: String
    let target: SidebarTarget
    var symbol: String
    var isEjectable = false
    /// What names this row among the ones you hid (Hidden in Sidebar); nil for a row you remove instead, as a favorite or
    /// a saved search.
    let hideKey: String?
    private let placeKind: PlaceKind?
    /// A Finder tag's color for its dot (Tags section).
    var tint: NSColor?
    /// A Finder tag's stored name (Tags section): `title` shows it in your language, this is what's matched and removed.
    var tagName: String?
    /// Shown on hover and read by VoiceOver.
    var help: String?

    init(_ place: Place, kind: PlaceKind = .shortcut) {
        title = place.title
        target = .folder(place.url.lexicallyStandardized)
        symbol = place.symbol
        isEjectable = place.isEjectable
        placeKind = kind
        hideKey = kind == .shortcut ? nil : Self.hideKey(forFolder: place.url)
    }

    init(title: String, target: SidebarTarget, symbol: String, hideKey: String? = nil) {
        self.title = title
        self.target = target
        self.symbol = symbol
        self.hideKey = hideKey
        placeKind = nil
    }

    static let recentsKey = "recents"
    static let containersKey = "containers"
    static let largeFilesKey = "largeFiles"
    static let duplicatesKey = "duplicates"
    static let allTagsKey = "allTags"

    /// A disk keeps its selection when it moves between Locations and Devices, even if a favorite has the same URL.
    func selectionGroup(in section: SidebarSection) -> String {
        placeKind == .disk ? SidebarSection.devicesID : section.id
    }

    /// A folder row you can hide: a disk, a cloud folder or the Trash, by where it is.
    static func hideKey(forFolder url: URL) -> String { "folder:" + url.lexicallyStandardized.path }

    var diskURL: URL? { placeKind == .disk ? url : nil }

    var url: URL? {
        if case .folder(let url) = target { return url }
        return nil
    }
}
