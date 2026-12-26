import AppKit

final class SidebarSection {
    static let devicesID = "devices"
    static let locationsID = "locations"
    static let serversID = "servers"
    static let networkID = "network"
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
    case share(SavedShare)
    /// A server found on the local network: a share is mounted, another server asks for its login first.
    case nearby(NearbyServer)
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
    let folder: SidebarFolder?
    /// A Finder tag's color for its dot (Tags section).
    var tint: NSColor?
    /// A Finder tag's stored name (Tags section): `title` shows it in your language, this is what's matched and removed.
    var tagName: String?
    /// Shown on hover and read by VoiceOver.
    var help: String?

    init(_ place: Place, kind: PlaceKind = .shortcut, share: SavedShare? = nil) {
        title = place.title
        let url = place.url.lexicallyStandardized
        target = .folder(url)
        symbol = place.symbol
        isEjectable = place.isEjectable
        placeKind = kind
        folder = SidebarFolder(url, share: share)
        hideKey = kind == .shortcut ? nil : Self.hideKey(forFolder: place.url)
    }

    init(title: String, target: SidebarTarget, symbol: String, hideKey: String? = nil) {
        self.title = title
        self.target = target
        self.symbol = symbol
        self.hideKey = hideKey
        placeKind = nil
        if case .folder(let url) = target { folder = SidebarFolder(url) } else { folder = nil }
    }

    init(share: SavedShare, volume: Place?) {
        title = share.name
        target = .share(share)
        symbol = "network"
        help = share.address.string
        placeKind = nil
        hideKey = nil
        folder = volume.map { SidebarFolder($0.url.lexicallyStandardized, share: share) }
        isEjectable = volume?.isEjectable == true
        if volume != nil { tint = .systemGreen }
    }

    /// `showsProtocol` tells apart the rows of a computer that shares files in several ways.
    init(nearby server: NearbyServer, showsProtocol: Bool) {
        title = showsProtocol ? "\(server.name) · \(server.type.label)" : server.name
        target = .nearby(server)
        symbol = server.type == .smb ? "network" : "server.rack"
        help = server.type.label
        placeKind = nil
        hideKey = "nearby:\(server.type.rawValue)\(server.name)"
        folder = nil
    }

    /// Moving through the sidebar with the arrow keys must not open a window or connect to a server you didn't choose.
    var opensOnlyWhenAsked: Bool {
        switch target {
        case .workspace, .nearby: true
        default: false
        }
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

    var diskURL: URL? {
        if case .share = target { return url }
        return placeKind == .disk ? url : nil
    }

    var url: URL? { folder?.url }
}
