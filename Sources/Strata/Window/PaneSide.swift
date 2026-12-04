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

/// One side of the window: the view of the pane on show, edge to edge.
final class PaneSideViewController: NSViewController {
    private(set) var host: PaneHostViewController

    init(host: PaneHostViewController) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = NSView()
        attach(host)
    }

    /// Swaps the pane on show; the old one's view leaves the window.
    func show(_ next: PaneHostViewController) {
        guard next !== host else { return }
        let previous = host
        host = next
        guard isViewLoaded else { return }
        previous.view.removeFromSuperview()
        previous.removeFromParent()
        attach(next)
        ThemeStyle.refresh(next.view)
    }

    private func attach(_ host: PaneHostViewController) {
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }
}
