import AppKit
import StrataArchives

final class CompressionController: NSViewController, NSTextFieldDelegate {
    private let items: [URL]
    private let canSeparate: Bool
    private let output = NSTextField(labelWithString: "")
    private let separate = NSButton(checkboxWithTitle: String(localized: "Compress each separately"), target: nil, action: nil)
    private let password = NSSecureTextField()
    private let verification = NSSecureTextField()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let compress = NSButton(title: StrataCommand.compress.title, target: nil, action: nil)
    private var submit: ((Bool, ZIPPassword?) -> Void)?

    init(title: String, items: [URL], foldersOnly: Bool, submit: @escaping (Bool, ZIPPassword?) -> Void) {
        self.items = items
        canSeparate = foldersOnly && items.count > 1
        self.submit = submit
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let heading = header(), fields = passwordFields(), buttons = footer()
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [heading])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        if canSeparate {
            separate.target = self
            separate.action = #selector(updateOutput)
            stack.addArrangedSubview(separate)
        }
        for row in [fields, hint, buttons] { stack.addArrangedSubview(row) }
        stack.setCustomSpacing(8, after: fields)
        stack.setCustomSpacing(18, after: hint)
        let (container, constraints) = SheetColumn.container(for: stack, spanning: [heading, fields, hint, buttons])
        NSLayoutConstraint.activate(constraints + [
            container.widthAnchor.constraint(equalToConstant: 420),
            hint.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
        ])
        view = container
        updateOutput()
        validate()
        ThemeStyle.refresh(container)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(password)
    }

    private func header() -> NSView {
        let icon = NSImageView()
        icon.image = StrataCommand.compress.image
        icon.symbolConfiguration = .init(pointSize: 32, weight: .regular)
        icon.contentTintColor = .controlAccentColor
        let heading = NSTextField(labelWithString: title ?? "")
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        heading.toolTip = title
        output.textColor = .secondaryLabelColor
        for label in [heading, output] {
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let labels = NSStackView(views: [heading, output])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        let row = NSStackView(views: [icon, labels])
        row.spacing = 12
        return row
    }

    @objc private func updateOutput() {
        if canSeparate, separate.state == .on {
            let names = items.prefix(3).map { Archiver.zipName(for: [$0]) }
            output.stringValue = names.joined(separator: ", ") + (names.count < items.count ? ", …" : "")
        } else {
            output.stringValue = Archiver.zipName(for: items)
        }
        output.toolTip = output.stringValue
    }

    private func passwordFields() -> NSView {
        let form = NSGridView()
        let labels = [String(localized: "Password"), String(localized: "Verify", comment: "Repeat a new ZIP password")]
        for (field, label) in zip([password, verification], labels) {
            field.delegate = self
            field.setAccessibilityLabel(label)
            form.addRow(with: [NSTextField(labelWithString: label), field])
        }
        password.placeholderString = String(localized: "Optional")
        form.column(at: 0).xPlacement = .trailing
        form.rowAlignment = .firstBaseline
        form.rowSpacing = 8
        form.columnSpacing = 10
        return form
    }

    private func footer() -> NSView {
        let cancel = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancelOperation(_:)))
        cancel.keyEquivalent = "\u{1b}"
        compress.target = self
        compress.action = #selector(confirm)
        compress.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        return NSStackView(views: [spacer, cancel, compress])
    }

    func controlTextDidChange(_ obj: Notification) { validate() }

    private func validate() {
        let text = password.stringValue
        verification.isEnabled = !text.isEmpty
        if text.isEmpty { verification.stringValue = "" }
        // Swift string equality treats some different UTF-8 passwords as equal. ZIP compares their bytes.
        let matches = text.utf8.elementsEqual(verification.stringValue.utf8)
        let accepted = (try? ArchiveReader.validate(password: text)) != nil
        compress.isEnabled = accepted && matches
        if text.isEmpty {
            hint.stringValue = String(localized: "Leave the password blank to create a ZIP without encryption.")
        } else if !accepted {
            hint.stringValue = ArchiveReadError.password.localizedDescription
        } else if !matches && !verification.stringValue.isEmpty {
            hint.stringValue = String(localized: "The passwords don’t match.")
        } else {
            hint.stringValue = String(localized: "AES-256 encrypts file contents. Names and link targets stay visible.")
        }
    }

    @objc private func confirm() {
        validate()
        guard compress.isEnabled, let submit else { return }
        do {
            let secret = try ZIPPassword(password.stringValue)
            let separately = canSeparate && separate.state == .on
            close()
            submit(separately, secret)
        } catch {
            hint.stringValue = error.localizedDescription
        }
    }

    override func cancelOperation(_ sender: Any?) { close() }

    override func viewWillDisappear() {
        clear()
        super.viewWillDisappear()
    }

    private func close() {
        guard submit != nil else { return }
        clear()
        if presentingViewController != nil { dismiss(nil) }
    }

    private func clear() {
        submit = nil
        password.stringValue = ""
        verification.stringValue = ""
    }
}
