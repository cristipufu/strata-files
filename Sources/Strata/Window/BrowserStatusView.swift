import AppKit
import StrataModel

struct BrowserFooter {
    var details: String = ""
    var capacity: String = ""
    var showsProgress = false
    var fraction: Double?

    var text: String { [details, capacity].filter { !$0.isEmpty }.joined(separator: "  ·  ") }
}

final class BrowserStatusView: NSView {
    let label = NSTextField(labelWithString: "")
    let capacityLabel = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private weak var browser: BrowserViewController?
    let clipboard: ClipboardIndicator

    init(clipboard: Clipboard) {
        self.clipboard = ClipboardIndicator(clipboard: clipboard)
        super.init(frame: .zero)
        for field in [label, capacityLabel] {
            field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.lineBreakMode = .byTruncatingMiddle
        }
        capacityLabel.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                                      owner: self, userInfo: nil))
        capacityLabel.setContentHuggingPriority(.required, for: .horizontal)
        capacityLabel.alignment = .right
        capacityLabel.isHidden = true
        label.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        label.setContentHuggingPriority(.init(200), for: .horizontal)
        progress.style = .spinning
        progress.controlSize = .small
        progress.maxValue = 1
        progress.isHidden = true
        let stack = NSStackView(views: [progress, label, self.clipboard, capacityLabel])
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func show(_ footer: BrowserFooter, for browser: BrowserViewController?) {
        self.browser = browser
        showProgress(footer)
        if label.stringValue != footer.details { label.stringValue = footer.details }
        if capacityLabel.stringValue != footer.capacity {
            capacityLabel.stringValue = footer.capacity
            capacityLabel.isHidden = footer.capacity.isEmpty
        }
        updateToolTip()
    }

    private func showProgress(_ footer: BrowserFooter) {
        let wasVisible = !progress.isHidden
        let visibilityChanged = wasVisible != footer.showsProgress
        if visibilityChanged {
            progress.isHidden = !footer.showsProgress
            label.textColor = footer.showsProgress ? .labelColor : .secondaryLabelColor
            if !footer.showsProgress { progress.stopAnimation(nil) }
        }
        label.toolTip = footer.showsProgress || browser?.isShowingResults == true ? footer.details : nil
        guard footer.showsProgress else { return }
        if let fraction = footer.fraction {
            if progress.isIndeterminate {
                progress.stopAnimation(nil)
                progress.isIndeterminate = false
            }
            progress.doubleValue = fraction
        } else if visibilityChanged || !progress.isIndeterminate {
            progress.isIndeterminate = true
            progress.startAnimation(nil)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateToolTip()
        browser?.requestVolumeSpaceDetails()
    }

    private func updateToolTip() {
        let details = browser?.volumeSpaceDescription
        if capacityLabel.toolTip != details { capacityLabel.toolTip = details }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }
}
