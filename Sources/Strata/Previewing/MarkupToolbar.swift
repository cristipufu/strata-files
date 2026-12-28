import AppKit
import StrataPreviews

final class MarkupToolbar: NSStackView, NSTextFieldDelegate {
    typealias Kind = MarkupAnnotation.Kind
    let tools = NSSegmentedControl()
    let ink = NSColorWell()
    let fill = NSColorWell()
    let filled = NSButton(checkboxWithTitle: String(localized: "Fill"), target: nil, action: nil)
    let weight = NSSlider(value: 6, minValue: 1, maxValue: 30, target: nil, action: nil)
    let labelText = NSTextField()
    let family = NSPopUpButton()
    let size = NSSlider(value: 45, minValue: 6, maxValue: 180, target: nil, action: nil)
    let bold = NSButton()
    let italic = NSButton()
    let duplicate = NSButton()
    let remove = NSButton()
    let undo = NSButton()
    let redo = NSButton()
    let left = NSButton()
    let right = NSButton()
    let save = NSButton(title: String(localized: "Save a Copy"), target: nil, action: nil)
    let cancel = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
    let format = NSPopUpButton()
    private let note = NSTextField(labelWithString: "")
    private let textStyle = NSStackView()
    private var fontName = "Helvetica"
    var onTool: ((Kind?) -> Void)?
    var onStyle: (() -> Void)?
    var onText: ((String) -> Void)?
    var tool: Kind? {
        get {
            let i = tools.selectedSegment - 1
            return Kind.allCases.indices.contains(i) ? Kind.allCases[i] : nil
        }
        set { tools.selectedSegment = newValue.flatMap { Kind.allCases.firstIndex(of: $0) }.map { $0 + 1 } ?? 0 }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Keep AppKit's slider and button shadows local when redrawing the entire editor.
        clipsToBounds = true
        edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        orientation = .vertical
        alignment = .centerX
        spacing = 5
        let choices = [
            ("cursorarrow", String(localized: "Select")), ("pencil", String(localized: "Draw")),
            ("line.diagonal", String(localized: "Line")), ("arrow.up.right", String(localized: "Arrow")),
            ("rectangle", String(localized: "Rectangle")), ("oval", String(localized: "Ellipse")),
            ("textformat", String(localized: "Text")), ("rectangle.fill", String(localized: "Redact")),
            ("square.grid.3x3.fill", String(localized: "Pixelate"))
        ]
        tools.segmentCount = choices.count
        tools.trackingMode = .selectOne
        tools.controlSize = .small
        for (index, choice) in choices.enumerated() {
            tools.setImage(NSImage(systemSymbolName: choice.0, accessibilityDescription: choice.1), forSegment: index)
            tools.setToolTip(choice.1, forSegment: index)
            tools.setWidth(30, forSegment: index)
        }
        tool = nil
        tools.target = self
        tools.action = #selector(selectTool)
        configure(left, "rotate.left", PreviewAction.rotateLeft.title + " (⌘L)")
        configure(right, "rotate.right", PreviewAction.rotateRight.title + " (⌘R)")
        configure(undo, "arrow.uturn.backward", String(localized: "Undo"))
        configure(redo, "arrow.uturn.forward", String(localized: "Redo"))
        configure(duplicate, "plus.square.on.square", String(localized: "Duplicate") + " (⌘D)")
        configure(remove, "trash", String(localized: "Delete"))
        configure(bold, "bold", String(localized: "Bold"))
        configure(italic, "italic", String(localized: "Italic"))
        for button in [bold, italic] { button.setButtonType(.toggle) }
        for well in [ink, fill] {
            well.colorWellStyle = .minimal
            well.setContentHuggingPriority(.required, for: .horizontal)
        }
        ink.color = .red
        fill.color = .yellow
        ink.setAccessibilityLabel(String(localized: "Color"))
        fill.setAccessibilityLabel(String(localized: "Fill"))
        labelText.delegate = self
        labelText.placeholderString = String(localized: "Add Text")
        labelText.setAccessibilityLabel(String(localized: "Add Text"))
        labelText.widthAnchor.constraint(equalToConstant: 170).isActive = true
        family.widthAnchor.constraint(equalToConstant: 132).isActive = true
        family.setAccessibilityLabel(String(localized: "Font"))
        for (slider, title) in [(weight, String(localized: "Line Width")), (size, String(localized: "Font Size"))] {
            slider.widthAnchor.constraint(equalToConstant: 100).isActive = true
            slider.toolTip = title
            slider.setAccessibilityLabel(title)
            slider.isContinuous = false
        }
        for control in [ink, fill, weight, filled, size, bold, italic, family] as [NSControl] {
            control.target = self
            control.action = #selector(styleChanged(_:))
            control.controlSize = .small
        }
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        for view in [labelText, family, size, bold, italic] as [NSView] { textStyle.addArrangedSubview(view) }
        textStyle.spacing = 4
        let actions = NSStackView(views: [left, right, tools, undo, redo, duplicate, remove])
        actions.spacing = 5
        let options = NSStackView(views: [ink, weight, filled, fill, textStyle, note])
        options.heightAnchor.constraint(equalToConstant: 28).isActive = true
        addArrangedSubview(actions)
        addArrangedSubview(options)
        format.addItems(withTitles: ["PNG", "JPEG"])
        format.setAccessibilityLabel(String(localized: "Format"))
        format.controlSize = .small
        format.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    private func configure(_ button: NSButton, _ symbol: String, _ title: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.toolTip = title
        button.setAccessibilityLabel(title)
    }

    func display(_ item: MarkupAnnotation?) {
        let kind = item?.kind ?? tool
        let text = kind == .text
        ink.isHidden = kind == nil || kind?.isMask == true
        weight.isHidden = ink.isHidden || text
        filled.isHidden = kind?.canFill != true
        fill.isHidden = filled.isHidden
        textStyle.isHidden = !text
        note.isHidden = !ink.isHidden
        if kind == .pixelate {
            note.stringValue = String(localized: "Use Redact for sensitive information.")
        } else if kind == .redact {
            note.stringValue = String(localized: "Redaction is permanent in the copy.")
        } else {
            note.stringValue = String(localized: "Select a tool or click an annotation to edit it.")
        }
        if let item {
            ink.color = NSColor(cgColor: item.color) ?? .red
            weight.doubleValue = item.width * 1000
            filled.state = item.fill == nil ? .off : .on
            if let color = item.fill { fill.color = NSColor(cgColor: color) ?? .yellow }
        }
        fill.isEnabled = filled.state == .on
        guard text else { return }
        if family.numberOfItems == 0 { family.addItems(withTitles: NSFontManager.shared.availableFontFamilies.sorted()) }
        if let item {
            labelText.stringValue = item.text
            size.doubleValue = item.fontSize * 1000
            fontName = item.fontName
        } else { labelText.stringValue = "" }
        let font = NSFont(name: fontName, size: 14) ?? NSFont.systemFont(ofSize: 14)
        if let title = font.familyName { family.selectItem(withTitle: title) }
        let traits = NSFontManager.shared.traits(of: font)
        bold.state = traits.contains(.boldFontMask) ? .on : .off
        italic.state = traits.contains(.italicFontMask) ? .on : .off
    }

    func apply(to item: inout MarkupAnnotation) {
        if let color = ink.color.usingColorSpace(.sRGB) { item.color = color.cgColor }
        if item.kind == .text {
            item.fontName = fontName
            item.fontSize = size.doubleValue / 1000
        } else {
            item.width = weight.doubleValue / 1000
            item.fill = item.kind.canFill && filled.state == .on ? fill.color.usingColorSpace(.sRGB)?.cgColor : nil
        }
    }

    @objc private func selectTool() { onTool?(tool) }
    @objc private func styleChanged(_ sender: NSControl) {
        fill.isEnabled = filled.state == .on
        if sender === family || sender === bold || sender === italic {
            var traits: NSFontTraitMask = []
            if bold.state == .on { traits.insert(.boldFontMask) }
            if italic.state == .on { traits.insert(.italicFontMask) }
            if let name = family.titleOfSelectedItem,
               let font = NSFontManager.shared.font(withFamily: name, traits: traits, weight: bold.state == .on ? 9 : 5, size: 14) {
                fontName = font.fontName
            }
        }
        onStyle?()
    }

    func controlTextDidChange(_ obj: Notification) { onText?(labelText.stringValue) }
}
