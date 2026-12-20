import AppKit

/// How a list column shows: its title, widths and alignment.
extension ListColumn {
    var title: String {
        switch self {
        case .modified: String(localized: "Date Modified")
        case .created: String(localized: "Date Created")
        case .added: String(localized: "Date Added")
        case .size: String(localized: "Size")
        case .kind: String(localized: "Kind")
        case .tags: String(localized: "Tags")
        case .cloud: String(localized: "iCloud Status", comment: "List column and sort order, as in Finder: whether an item is in iCloud, on this Mac or both")
        case .fileExtension: String(localized: "Extension", comment: "List column: the file name extension")
        case .dimensions: String(localized: "Dimensions", comment: "List column: image or movie dimensions in pixels")
        case .width: String(localized: "Width", comment: "List column: image or movie width in pixels")
        case .height: String(localized: "Height", comment: "List column: image or movie height in pixels")
        case .duration: String(localized: "Duration", comment: "List column: playing time of a movie or audio file")
        }
    }

    var preferredWidth: CGFloat {
        switch self {
        case .modified, .created, .added: 170
        case .kind, .tags: 150
        case .dimensions: 130
        case .cloud: 44
        default: 84
        }
    }
    var minWidth: CGFloat {
        switch self {
        case .modified, .created, .added: 110
        case .kind, .tags, .dimensions: 80
        case .cloud: 36
        default: 60
        }
    }
    var alignment: NSTextAlignment { self == .cloud ? .center : [.size, .width, .height, .duration].contains(self) ? .right : .left }

    /// Shown as the header in place of the title, which is far wider than the column.
    var headerSymbol: String? { self == .cloud ? "icloud" : nil }
}
