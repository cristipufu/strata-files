import AppKit

/// Headings identify groups independently of their localized titles. File commands always target the members.
enum FileGroup: Hashable {
    case kind(FileKindGroup)
    case fileExtension(String)
    case noExtension

    var title: String {
        switch self {
        case .kind(let kind): kind.title
        case .fileExtension(let suffix): suffix
        case .noExtension: String(localized: "No Extension", comment: "Group of files without a filename extension")
        }
    }

    var viewportKey: FilePathKey {
        switch self {
        case .kind(let kind): FilePathKey("kind.\(kind.rawValue)")
        case .fileExtension(let suffix): FilePathKey("extension." + suffix.precomposedStringWithCanonicalMapping)
        case .noExtension: FilePathKey("extension.")
        }
    }

    /// The folder's sort or filter order is already established. Only the groups change order.
    static func sections<Item>(_ items: [Item], grouping: FolderGrouping,
                               entry: (Item) -> FileEntry) -> [(FileGroup, [Item])] {
        let groups: [FileGroup: [Item]]
        switch grouping {
        case .none: return []
        case .kind: groups = Dictionary(grouping: items) { .kind(entry($0).kindGroup) }
        case .fileExtension: groups = Dictionary(grouping: items) { extensionGroup(of: entry($0)) }
        }
        return groups.sorted { $0.key.precedes($1.key) }
    }

    private static func extensionGroup(of entry: FileEntry) -> FileGroup {
        if entry.isFolder { return .kind(.folders) }
        let suffix = entry.fileExtension
        return suffix.isEmpty ? .noExtension : .fileExtension(suffix.uppercased())
    }

    private func precedes(_ other: FileGroup) -> Bool {
        switch (self, other) {
        case let (.kind(left), .kind(right)): left.rawValue < right.rawValue
        case let (.fileExtension(left), .fileExtension(right)): left < right
        case (.kind, _), (.fileExtension, .noExtension): true
        default: false
        }
    }

    func heading(in table: NSTableView, font: NSFont) -> NSTextField {
        let id = NSUserInterfaceItemIdentifier("fileGroupHeading")
        let label = table.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
        label.identifier = id
        label.font = font
        label.lineBreakMode = .byTruncatingTail
        label.stringValue = title
        label.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
        return label
    }
}
