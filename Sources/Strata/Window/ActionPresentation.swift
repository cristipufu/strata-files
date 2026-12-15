import Foundation
import StrataActions

extension CustomAction {
    static let defaultSymbol = "play.circle"
    static let symbols = [defaultSymbol, "terminal", "doc", "folder", "archivebox", "photo", "film", "waveform",
                          "doc.on.doc", "tag", "wand.and.stars", "gearshape"]

    var icon: String { Self.symbols.contains(symbol) ? symbol : Self.defaultSymbol }
}

extension CustomAction.Scope {
    var title: String {
        switch self {
        case .files: String(localized: "Files")
        case .folders: String(localized: "Folders")
        case .both: String(localized: "Files and Folders")
        }
    }
}

extension CustomAction.Target {
    var label: String {
        switch self {
        case .tool(let tool): CustomAction.displayPath(tool.path)
        case .shortcut(let shortcut): shortcut.name
        }
    }
}
