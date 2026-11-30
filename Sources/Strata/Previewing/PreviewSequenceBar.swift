import AppKit

/// Navigation for a selection of two or more items. The root preview keeps its own document controls.
@MainActor final class PreviewSequenceBar: NSStackView {
    private let sequence: PreviewSequence
    private let previous = NSButton()
    private let next = NSButton()
    private let index = NSButton()
    private let play = NSButton()
    private let position = NSTextField(labelWithString: "")

    init(_ sequence: PreviewSequence) {
        self.sequence = sequence
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        distribution = .gravityAreas
        edgeInsets = NSEdgeInsets(top: 2, left: 8, bottom: 2, right: 8)
        configure(previous, symbol: "chevron.left", title: String(localized: "Previous"), action: #selector(previousItem))
        configure(next, symbol: "chevron.right", title: String(localized: "Next"), action: #selector(nextItem))
        configure(index, symbol: "square.grid.3x3", title: String(localized: "Index Sheet"), action: #selector(toggleIndex))
        configure(play, symbol: "play.fill", title: String(localized: "Slideshow"), action: #selector(togglePlayback))
        setViews([previous, position, next], in: .leading)
        setViews([index, play], in: .trailing)
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    private func configure(_ button: NSButton, symbol: String, title: String, action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageOnly
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.controlSize = .small
        button.bezelStyle = .rounded
        button.target = self
        button.action = action
    }

    func update() {
        isHidden = !sequence.hasMultipleItems
        previous.isEnabled = !sequence.showsIndex && sequence.position > 0
        next.isEnabled = !sequence.showsIndex && sequence.position + 1 < sequence.entries.count
        position.stringValue = "\((sequence.position + 1).formatted()) / \(sequence.entries.count.formatted())"
        index.state = sequence.showsIndex ? .on : .off
        let playing = sequence.playback != nil
        let title = playing ? String(localized: "Pause") : String(localized: "Slideshow")
        play.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: title)
        play.toolTip = title
        play.setAccessibilityLabel(title)
    }

    @objc private func previousItem() { sequence.choose(sequence.position - 1) }
    @objc private func nextItem() { sequence.choose(sequence.position + 1) }
    @objc private func toggleIndex() { sequence.toggleIndex() }
    @objc private func togglePlayback() { sequence.togglePlayback() }
}
