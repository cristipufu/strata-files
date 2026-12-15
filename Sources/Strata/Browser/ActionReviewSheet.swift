import AppKit
import StrataActions

enum ActionReviewSheet {
    static func alert(name: String, review: ActionReview) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = name
        alert.informativeText = String(localized: "This action can read or change files using your permissions. Strata Files can’t undo those changes.")
        let count = String(localized: "\(review.paths.count) items", comment: "plural")
        let rows = review.paths.enumerated().map { "\($0.offset + 1). " + CustomAction.displayPath($0.element) }
        alert.accessoryView = PlainTextDetails.scrollView(destination(review.target) + "\n\n" + count + "\n" + rows.joined(separator: "\n"))
        let run = alert.addButton(withTitle: String(localized: "Run"))
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        run.hasDestructiveAction = true
        run.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        return alert
    }

    private static func destination(_ target: CustomAction.Target) -> String {
        switch target {
        case .tool(let tool):
            if tool.path.utf8.elementsEqual(tool.resolvedPath.utf8) { return target.label }
            return target.label + "\n→ " + CustomAction.displayPath(tool.resolvedPath)
        case .shortcut(let shortcut):
            return String(localized: "Shortcut") + " · " + shortcut.name + "\n" + shortcut.id.uuidString
        }
    }
}
