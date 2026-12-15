import Foundation
@testable import Strata
@testable import StrataActions

nonisolated enum ActionFixtures {
    static let tool = CustomAction.Tool(path: "/Tools/selected", resolvedPath: "/Tools/selected", digest: Data(repeating: 7, count: 32))

    static func action(_ name: String = "Export", id: UUID = UUID(), scope: CustomAction.Scope = .both, enabled: Bool = true,
                       extensions: Set<String> = [], background: Bool = false,
                       target: CustomAction.Target = .tool(tool)) -> CustomAction {
        CustomAction(id: id, name: name, symbol: "archivebox", enabled: enabled, scope: scope,
                     extensions: extensions, onBackground: background, target: target)
    }

    static func entry(_ url: URL, folder: Bool = false, listed: Bool = true, regular: Bool? = nil, package: Bool = false,
                      volume: Bool = false, alias: Bool = false, link: Bool = false, label: String? = nil) -> FileEntry {
        FileEntry(url: url, name: url.lastPathComponent, isDirectory: folder, isPackage: package, isHidden: false,
                  isSymlink: link, isVolume: volume, size: nil, modified: nil, created: nil, added: nil, kind: "",
                  contentType: nil, displayName: label, isAlias: alias, isRegular: regular, isListed: listed)
    }

    static let targets = ActionTargets(inspect: { _ in tool }, shortcuts: { [] })
}

actor RecordingActions {
    private(set) var calls: [ActionInvocation] = []

    nonisolated var runner: ActionRunner {
        ActionRunner { invocation in await self.record(invocation) }
    }

    private func record(_ invocation: ActionInvocation) -> ActionReport {
        calls.append(invocation)
        return ActionReport(details: "Finished")
    }
}
