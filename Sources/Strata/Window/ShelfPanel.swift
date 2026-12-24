import AppKit

/// The Shelf in a floating window of its own.
final class ShelfPanel: NSPanel {
    init(services: BrowserServices) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 240, height: 210),
                   styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: true)
        title = String(localized: "Shelf", comment: "Window title: the floating shelf for gathering files")
        titlebarAppearsTransparent = true
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = true
        setFrameAutosaveName("StrataShelf")

        let well = ShelfWell(shelf: services.shelf, copies: services.copies, style: .large)
        let glass = NSGlassEffectView()
        glass.cornerRadius = 16
        well.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(well)
        NSLayoutConstraint.activate([
            well.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            well.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            well.topAnchor.constraint(equalTo: container.topAnchor, constant: 30),
            well.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
        ])
        glass.contentView = container
        contentView = glass
        addTitlebarAccessoryViewController(dockAccessory())
    }

    private func dockAccessory() -> NSTitlebarAccessoryViewController {
        let accessory = NSTitlebarAccessoryViewController()
        let button = ShelfWell.button(String(localized: "Show Shelf in Sidebar"), symbol: "sidebar.left",
                                      target: nil, action: #selector(AppDelegate.showShelfInSidebar(_:)))
        button.sizeToFit()
        accessory.view = button
        accessory.layoutAttribute = .trailing
        return accessory
    }

    func show() {
        guard !isVisible else { return }
        if frame.origin == .zero, let screen = NSScreen.main {
            setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - frame.width - 24, y: screen.visibleFrame.midY))
        }
        orderFront(nil)
    }
}
