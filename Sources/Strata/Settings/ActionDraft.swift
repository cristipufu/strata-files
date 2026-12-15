import Foundation
import StrataActions

struct ActionDraft: Identifiable {
    enum Kind { case tool, shortcut }

    let id: UUID
    let isNew: Bool
    var name: String
    var symbol: String
    var enabled: Bool
    var scope: CustomAction.Scope
    var filtered: Bool
    var extensions: String
    var onBackground: Bool
    var kind = Kind.tool
    var tool: CustomAction.Tool?
    var shortcut: CustomAction.Shortcut?

    init(_ action: CustomAction? = nil, duplicate: Bool = false) {
        isNew = action == nil || duplicate
        id = duplicate ? UUID() : action?.id ?? UUID()
        name = (action?.name ?? "") + (duplicate ? String(localized: " copy") : "")
        symbol = action?.icon ?? CustomAction.defaultSymbol
        enabled = !duplicate && (action?.enabled ?? true)
        scope = action?.scope ?? .files
        filtered = action?.extensions.isEmpty == false
        extensions = action?.extensionList ?? ""
        onBackground = action?.onBackground ?? false
        switch action?.target {
        case .tool(let target): tool = target
        case .shortcut(let target):
            kind = .shortcut
            shortcut = target
        case nil: break
        }
    }

    var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasFilter: Bool { scope != .folders && filtered }

    func validName(among actions: [CustomAction]) -> Bool {
        CustomAction.validName(cleanName, excluding: id, among: actions)
    }

    func definition(among actions: [CustomAction]) throws -> CustomAction {
        guard validName(among: actions) else { throw ActionError.name }
        let extensions = hasFilter ? try CustomAction.extensions(from: extensions) : []
        let target: CustomAction.Target
        switch kind {
        case .tool:
            guard let tool else { throw ActionError.tool }
            target = .tool(tool)
        case .shortcut:
            guard let shortcut else { throw ActionError.shortcut }
            target = .shortcut(shortcut)
        }
        return CustomAction(id: id, name: cleanName, symbol: symbol, enabled: enabled, scope: scope,
                            extensions: extensions, onBackground: scope != .files && onBackground, target: target)
    }
}
