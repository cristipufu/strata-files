import AppKit

final class InspectorChecksum: NSStackView, NSTextFieldDelegate {
    private let clipboard: Clipboard
    private var entry: FileEntry?
    private var readFailed = false
    let request = ChecksumRequest()
    let picker = NSPopUpButton()
    let calculate = NSButton()
    let copy = NSButton()
    let value = NSTextField(wrappingLabelWithString: "")
    let expected = NSTextField()
    let status = NSTextField(wrappingLabelWithString: "")
    let progress = NSProgressIndicator()

    init(clipboard: Clipboard) {
        self.clipboard = clipboard
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        picker.addItems(withTitles: FileChecksum.allCases.map(\.rawValue))
        picker.target = self
        picker.action = #selector(changedAlgorithm)
        picker.toolTip = String(localized: "Use SHA-1 and MD5 only to compare published checksums.")
        calculate.target = self
        calculate.action = #selector(runOrCancel)
        copy.title = String(localized: "Copy")
        copy.target = self
        copy.action = #selector(copyValue)
        expected.placeholderString = String(localized: "Expected checksum")
        expected.setAccessibilityLabel(expected.placeholderString)
        expected.delegate = self
        expected.target = self
        expected.action = #selector(confirmExpected)
        value.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        value.textColor = InspectorColors.primary
        value.isSelectable = true
        value.lineBreakMode = .byCharWrapping
        status.textColor = InspectorColors.secondary
        progress.isIndeterminate = false
        progress.maxValue = 1
        let controls = NSStackView(views: [picker, calculate])
        addArrangedSubview(controls)
        for view in [progress, value, expected, status] as [NSView] {
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        addArrangedSubview(copy)
        reset()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ entry: FileEntry?) {
        guard self.entry != entry else { return }
        self.entry = entry
        expected.stringValue = ""
        picker.selectItem(at: 0)
        reset()
    }

    func collapsed(_ collapsed: Bool) {
        if collapsed {
            if request.task != nil { reset() }
        } else if value.stringValue.isEmpty {
            runOrCancel()
        }
    }

    private func reset() {
        request.cancel()
        readFailed = false
        value.stringValue = ""
        value.isHidden = true
        copy.isHidden = true
        status.stringValue = ""
        status.isHidden = true
        setRunning(false)
    }

    private func setRunning(_ running: Bool) {
        calculate.title = running ? String(localized: "Cancel") : String(localized: "Calculate")
        progress.doubleValue = 0
        progress.isHidden = !running
    }

    @objc private func changedAlgorithm() {
        expected.stringValue = ""
        reset()
    }

    @objc private func runOrCancel() {
        guard let entry else { return }
        let running = request.task != nil
        reset()
        guard !running else { return }
        if let checksum = FileChecksum.expected(expected.stringValue) {
            picker.selectItem(withTitle: checksum.algorithm.rawValue)
        }
        guard let title = picker.titleOfSelectedItem, let algorithm = FileChecksum(rawValue: title) else { return }
        setRunning(true)
        request.start([entry], algorithm: algorithm, progress: { [weak self] in
            self?.progress.doubleValue = $0
        }) { [weak self] result in
            guard let self else { return }
            setRunning(false)
            switch result {
            case .success(let hex):
                value.stringValue = hex
                value.isHidden = false
                copy.isHidden = false
                compare()
            case .failure:
                readFailed = true
                status.stringValue = String(localized: "This file couldn’t be read.")
                status.isHidden = false
            }
        }
    }

    @objc private func copyValue() {
        if !value.stringValue.isEmpty { clipboard.copyText(value.stringValue) }
    }

    func controlTextDidChange(_ notification: Notification) { compare() }

    @objc private func confirmExpected() {
        guard let checksum = FileChecksum.expected(expected.stringValue) else { return }
        if picker.titleOfSelectedItem != checksum.algorithm.rawValue { reset() }
        if value.stringValue.isEmpty && request.task == nil { runOrCancel() }
        else { compare() }
    }

    private func compare() {
        guard !readFailed else { return }
        let input = expected.stringValue
        status.isHidden = input.isEmpty
        guard !input.isEmpty else { return }
        guard let checksum = FileChecksum.expected(input) else {
            status.stringValue = String(localized: "Invalid checksum")
            return
        }
        if picker.titleOfSelectedItem != checksum.algorithm.rawValue {
            // The first 32 and 40 digits of a SHA-256 are valid shorter hashes while typing.
            status.stringValue = String(localized: "Calculate") + " · " + checksum.algorithm.rawValue
            return
        }
        status.isHidden = value.stringValue.isEmpty
        guard !status.isHidden else { return }
        status.stringValue = value.stringValue == checksum.hex ? String(localized: "Checksums match") : String(localized: "Checksums don’t match")
    }
}
