import AppKit

final class SidebarSection {
    /// Names the section in code ("favorites"); `title` is what's shown, in your language.
    let id: String
    let title: String
    let items: [SidebarItem]

    init(id: String, title: String, items: [SidebarItem]) {
        self.id = id
        self.title = title
        self.items = items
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
    let title: String
    let target: SidebarTarget
    var symbol: String
    var isEjectable = false
    /// What names this row among the ones you hid (Hidden in Sidebar); nil for a row you remove instead, as a favorite or
    /// a saved search.
    let hideKey: String?
    /// A Finder tag's color for its dot (Tags section).
    var tint: NSColor?
    /// A Finder tag's stored name (Tags section): `title` shows it in your language, this is what's matched and removed.
    var tagName: String?
    /// Shown on hover and read by VoiceOver.
    var help: String?

    init(_ place: Place, canHide: Bool = false) {
        title = place.title
        target = .folder(place.url.lexicallyStandardized)
        symbol = place.symbol
        isEjectable = place.isEjectable
        hideKey = canHide ? Self.hideKey(forFolder: place.url) : nil
    }

    init(title: String, target: SidebarTarget, symbol: String, hideKey: String? = nil) {
        self.title = title
        self.target = target
        self.symbol = symbol
        self.hideKey = hideKey
    }

    static let recentsKey = "recents"
    static let containersKey = "containers"
    static let largeFilesKey = "largeFiles"
    static let duplicatesKey = "duplicates"
    static let allTagsKey = "allTags"

    /// A folder row you can hide: a disk, a cloud folder or the Trash, by where it is.
    static func hideKey(forFolder url: URL) -> String { "folder:" + url.lexicallyStandardized.path }

    var url: URL? {
        if case .folder(let url) = target { return url }
        return nil
    }
}
