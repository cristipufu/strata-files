import AppKit

/// One side of a window: its tabs, left to right, and the one on show.
struct PaneSide {
    var tabs: [Pane]
    var shown: Int
    let container: PaneSideViewController
    var pane: Pane { tabs[shown] }

    init(tabs: [Pane], shown: Int, container: PaneSideViewController) {
        self.tabs = tabs
        self.shown = shown
        self.container = container
    }

    init(_ first: Pane) {
        self.init(tabs: [first], shown: 0, container: PaneSideViewController(host: first.host))
    }
}

/// One side of the window: its tab strip, while any side has two tabs, above the view of the pane on show; without the
/// strip that view fills the side edge to edge.
final class PaneSideViewController: NSViewController {
    let strip = PaneTabStrip()
    private let tabControls = PaneHeaderControls()
    private(set) var host: PaneHostViewController
    private var showsStrip = false
    private var hostAtTop: NSLayoutConstraint?
    private var hostBelowStrip: NSLayoutConstraint?

    init(host: PaneHostViewController) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        // Under the toolbar above the strip, where the pane's own canvas no longer reaches.
        ThemeStyle.bind(root, to: .content)
        strip.translatesAutoresizingMaskIntoConstraints = false
        strip.isHidden = true
        root.addSubview(strip)
        tabControls.attach(to: root, centeredOn: strip.centerYAnchor)
        NSLayoutConstraint.activate([
            // NSSplitViewItem keeps minimumThickness on the original axis when the divider turns.
            // Only the top pane extends behind the toolbar when stacked.
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
            root.safeAreaLayoutGuide.heightAnchor.constraint(greaterThanOrEqualToConstant: 150),
            strip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: tabControls.leadingAnchor),
            strip.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            strip.heightAnchor.constraint(equalToConstant: PaneTabStrip.height),
        ])
        view = root
        attach(host)
    }

    /// Swaps the pane on show; the old one's view leaves the window.
    func show(_ next: PaneHostViewController) {
        guard next !== host else { return }
        let previous = host
        showHeaderAccessory(nil)
        host = next
        guard isViewLoaded else { return }
        previous.view.removeFromSuperview()
        previous.removeFromParent()
        attach(next)
        ThemeStyle.refresh(next.view)
    }

    func setStrip(visible: Bool) {
        loadViewIfNeeded()
        guard visible != showsStrip else { return }
        showsStrip = visible
        strip.isHidden = !visible
        hold(visible ? hostBelowStrip : hostAtTop, over: visible ? hostAtTop : hostBelowStrip)
    }

    func showHeaderAccessory(_ accessory: PaneAccessory?) {
        let next = host.showsHeader ? host.headerControls : tabControls
        let other = host.showsHeader ? tabControls : host.headerControls
        other.show(nil)
        next.show(accessory)
        if isViewLoaded { fitHeaderAccessory() }
    }

    override func viewWillLayout() {
        super.viewWillLayout()
        fitHeaderAccessory()
    }

    private func fitHeaderAccessory() {
        if host.showsHeader { host.headerControls.fit(in: view.bounds.width) }
        else { tabControls.fit(in: view.bounds.width, reserving: strip.preferredWidth) }
    }

    private func attach(_ host: PaneHostViewController) {
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hostAtTop = host.view.topAnchor.constraint(equalTo: view.topAnchor)
        hostBelowStrip = host.view.topAnchor.constraint(equalTo: strip.bottomAnchor)
        (showsStrip ? hostBelowStrip : hostAtTop)?.isActive = true
    }

    /// Switches from one of two contradicting constraints to the other, letting go of the old one first.
    private func hold(_ on: NSLayoutConstraint?, over off: NSLayoutConstraint?) {
        off?.isActive = false
        on?.isActive = true
    }
}
