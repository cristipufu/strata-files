import AppKit

/// A context menu can outlive its row. The item owns its action because AppKit holds its target weakly.
final class MenuAction: NSObject {
    private let perform: () -> Void

    private init(_ perform: @escaping () -> Void) {
        self.perform = perform
    }

    static func item(_ title: String, enabled: Bool, perform: @escaping () -> Void) -> NSMenuItem {
        let action = MenuAction(perform)
        let item = NSMenuItem(title: title, action: #selector(run(_:)), keyEquivalent: "")
        item.target = action
        item.representedObject = action
        item.isEnabled = enabled
        return item
    }

    @objc private func run(_ sender: Any?) { perform() }
}
