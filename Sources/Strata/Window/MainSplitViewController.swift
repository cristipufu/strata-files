import AppKit

/// Sidebar | one or two sides of panes (with the status bar under them) | inspector.
final class MainSplitViewController: NSSplitViewController, ThemeSplitWindowContent {
    let sidebar: SidebarViewController
    let panes: PaneContainerViewController
    let inspector: InspectorViewController
    let status: StatusBarController
    let inspectorItem: NSSplitViewItem
    private let contentItem: NSSplitViewItem
    private let sidebarItem: NSSplitViewItem

    init(firstPane: NSViewController, services: BrowserServices) {
        status = StatusBarController(clipboard: services.clipboard)
        sidebar = SidebarViewController(services: services)
        panes = PaneContainerViewController(first: firstPane)
        inspector = InspectorViewController(services: services)
        inspectorItem = NSSplitViewItem(inspectorWithViewController: inspector)
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        let content = NSViewController()
        contentItem = NSSplitViewItem(viewController: content)
        super.init(nibName: nil, bundle: nil)

        // The minimums (180 + 320 + 240) fit inside the window's minimum width (760), so the panes never make the
        // window resize itself: a collapsed inspector peeking out in a narrow window did, and crashed AppKit mid-peek.
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 320
        sidebarItem.addBottomAlignedAccessoryViewController(SidebarFooterController(services: services))

        // Keep the split view itself out of the shared footer. Closing a pane can leave its old divider in the
        // backing layer, which otherwise shows through the footer in Columns and Disk Usage.
        content.view = NSView()
        content.addChild(panes)
        panes.view.translatesAutoresizingMaskIntoConstraints = false
        panes.view.clipsToBounds = true
        content.view.addSubview(panes.view)
        NSLayoutConstraint.activate([
            panes.view.leadingAnchor.constraint(equalTo: content.view.safeAreaLayoutGuide.leadingAnchor),
            panes.view.trailingAnchor.constraint(equalTo: content.view.safeAreaLayoutGuide.trailingAnchor),
            panes.view.topAnchor.constraint(equalTo: content.view.topAnchor),
            panes.view.bottomAnchor.constraint(equalTo: content.view.safeAreaLayoutGuide.bottomAnchor),
        ])
        contentItem.minimumThickness = 320
        contentItem.addBottomAlignedAccessoryViewController(status)

        inspectorItem.minimumThickness = 240
        inspectorItem.maximumThickness = 440

        addSplitViewItem(sidebarItem)
        addSplitViewItem(contentItem)
        addSplitViewItem(inspectorItem)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isSidebarShown: Bool { !sidebarItem.isCollapsed }

    func showSidebar() {
        if !isSidebarShown { toggleSidebar(nil) }
    }

    func showAccessory(_ accessory: PaneAccessory?) {
        guard contentItem.topAlignedAccessoryViewControllers.first !== accessory else { return }
        contentItem.topAlignedAccessoryViewControllers = accessory.map { [$0] } ?? []
    }

    override func loadView() {
        super.loadView()
        let panels = view
        // AppKit may lay out the side panels beside the content or over it. Both use the same background.
        let container = NSView(frame: panels.frame)
        ThemeStyle.bind(container, to: .content)
        panels.frame = container.bounds
        panels.autoresizingMask = [.width, .height]
        container.addSubview(panels)
        view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.autosaveName = "StrataMainSplit"
    }
}
