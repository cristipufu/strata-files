import AppKit

/// The viewer owns its repository snapshot. Selecting a different revision or file retires only this viewer’s read.
final class GitChangesController: NSViewController {
    typealias Reader = @Sendable (GitPathStatus, GitStatusSnapshot, GitDiffVersion) async -> GitPatch.Result
    private let snapshot: GitStatusSnapshot
    private let folder: String
    private let filter: GitChangesFilter
    private var preferredFile: GitPathStatus?
    private let clipboard: Clipboard
    private let read: Reader
    private let sidebar: GitChangesSidebar
    private let preferences: Prefs
    private let wrap = NSButton(checkboxWithTitle: String(localized: "Wrap Lines", comment: "Wrap long lines to the available width"), target: nil, action: nil)
    private let versions = NSSegmentedControl(labels: [String(localized: "All changes"), String(localized: "Staged"), String(localized: "Unstaged")],
                                               trackingMode: .selectOne, target: nil, action: nil)
    private let filename = NSTextField(labelWithString: "")
    private let counts = NSTextField(labelWithString: "")
    private let patch = GitPatchView()
    private(set) var listing: Task<Void, Never>?
    private(set) var request: Task<Void, Never>?
    private(set) var current: GitPathStatus?

    init(snapshot: GitStatusSnapshot, folder: String, filter: GitChangesFilter, initial: GitPathStatus? = nil,
         clipboard: Clipboard, preferences: Prefs, read: @escaping Reader = GitFileChanges.read) {
        self.snapshot = snapshot
        self.folder = folder
        self.filter = filter
        self.preferredFile = initial
        self.clipboard = clipboard
        self.read = read
        self.preferences = preferences
        self.sidebar = GitChangesSidebar(snapshot: snapshot)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    isolated deinit { stop(); preferences.notifications.removeObserver(self) }

    override func loadView() {
        preferredContentSize = NSSize(width: 920, height: 520)
        let base = ThemeSurfaceView(frame: NSRect(origin: .zero, size: preferredContentSize))
        base.role = .chrome
        view = base
        let branch = NSImageView(image: NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil) ?? NSImage())
        branch.contentTintColor = .secondaryLabelColor
        let repo = NSTextField(labelWithString: GitDiffText.visible(snapshot.branch.displayName))
        repo.lineBreakMode = .byTruncatingMiddle
        repo.font = .systemFont(ofSize: 13, weight: .medium)
        versions.target = self
        versions.action = #selector(versionChanged)
        versions.selectedSegment = filter.initialVersion.rawValue
        let header = NSStackView(views: [branch, repo, NSView(), versions])
        header.spacing = 12

        sidebar.onFile = { [weak self] in self?.display($0) }
        let listTitle: String = switch filter {
        case .all, .staged: String(localized: "Changed files")
        case .state(let state): state.title
        }
        let fileHeading = NSTextField(labelWithString: listTitle)
        fileHeading.font = .systemFont(ofSize: 12, weight: .semibold)
        fileHeading.textColor = .secondaryLabelColor

        filename.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        filename.lineBreakMode = .byTruncatingMiddle
        filename.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        wrap.controlSize = .small
        wrap.identifier = NSUserInterfaceItemIdentifier("gitDiff.wrapLines")
        wrap.target = self
        wrap.action = #selector(toggleWrapping)
        updateWrapping()
        preferences.notifications.addObserver(self, selector: #selector(updateWrapping), name: .gitDiffWrappingChanged, object: preferences)
        let fileHeader = NSStackView(views: [filename, NSView(), counts, wrap])
        fileHeader.spacing = 6
        let across = separator()
        let split = NSSplitView(frame: base.bounds)
        split.isVertical = true
        split.dividerStyle = .thin
        let paths = pane(heading: fileHeading, content: sidebar.scroll, width: 225)
        let detail = pane(heading: fileHeader, content: patch, width: base.bounds.width - paths.frame.width - split.dividerThickness)
        split.addArrangedSubview(paths)
        split.addArrangedSubview(detail)
        split.setHoldingPriority(.init(NSLayoutConstraint.Priority.defaultLow.rawValue + 1), forSubviewAt: 0)
        for item in [header, across, split] {
            item.translatesAutoresizingMaskIntoConstraints = false
            base.addSubview(item)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: base.topAnchor, constant: 12), header.leadingAnchor.constraint(equalTo: base.leadingAnchor, constant: 18),
            header.trailingAnchor.constraint(equalTo: base.trailingAnchor, constant: -16), across.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            across.leadingAnchor.constraint(equalTo: base.leadingAnchor), across.trailingAnchor.constraint(equalTo: base.trailingAnchor),
            split.leadingAnchor.constraint(equalTo: base.leadingAnchor), split.trailingAnchor.constraint(equalTo: base.trailingAnchor),
            split.topAnchor.constraint(equalTo: across.bottomAnchor), split.bottomAnchor.constraint(equalTo: base.bottomAnchor),
            paths.widthAnchor.constraint(greaterThanOrEqualToConstant: 150), detail.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
        ])
        loadEntries()
    }

    private func pane(heading: NSView, content: NSView, width: CGFloat) -> NSView {
        let pane = NSView(frame: NSRect(x: 0, y: 0, width: width, height: preferredContentSize.height))
        let rule = separator()
        for item in [heading, rule, content] {
            item.translatesAutoresizingMaskIntoConstraints = false
            pane.addSubview(item)
        }
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 14),
            heading.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -14),
            heading.centerYAnchor.constraint(equalTo: pane.topAnchor, constant: 18.5),
            rule.topAnchor.constraint(equalTo: pane.topAnchor, constant: 37),
            rule.leadingAnchor.constraint(equalTo: pane.leadingAnchor), rule.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            content.topAnchor.constraint(equalTo: rule.bottomAnchor), content.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: pane.leadingAnchor), content.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
        ])
        return pane
    }

    private func separator() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    private func loadEntries() {
        let version = selectedVersion
        listing?.cancel()
        request?.cancel()
        request = nil
        current = nil
        filename.stringValue = ""
        filename.toolTip = nil
        counts.stringValue = ""
        sidebar.install(GitChangesTree(), version: version)
        patch.show(nil, loading: true)
        listing = Task { [weak self, snapshot, folder, filter, preferredFile] in
            let entries = await filter.entries(in: snapshot, below: folder, version: version, including: preferredFile)
            guard !Task.isCancelled else { return }
            let tree = await GitChangesTree.build(entries, below: folder, selecting: preferredFile?.path)
            guard !Task.isCancelled, let self else { return }
            sidebar.install(tree, version: version)
            if tree.firstFile == nil { patch.show(tree.roots.isEmpty ? .empty : .directory) }
            listing = nil
        }
    }

    @objc private func toggleWrapping() { preferences.gitDiffWrapLines = wrap.state == .on }

    @objc private func updateWrapping() {
        let enabled = preferences.gitDiffWrapLines
        wrap.state = enabled ? .on : .off
        patch.setWrapping(enabled)
    }

    func stop() {
        sidebar.stop()
        patch.stopWrapping()
        listing?.cancel()
        listing = nil
        request?.cancel()
        request = nil
    }

    @objc func copy(_ sender: Any?) {
        guard let responder = view.window?.firstResponder as? NSView, responder.isDescendant(of: patch),
              let text = patch.selectedText() else { return }
        clipboard.copyText(text)
    }

    private var selectedVersion: GitDiffVersion { GitDiffVersion(rawValue: versions.selectedSegment) ?? .all }

    @objc private func versionChanged() { loadEntries() }

    func display(_ entry: GitPathStatus) {
        request?.cancel()
        preferredFile = entry
        current = entry
        filename.stringValue = GitDiffText.visible(entry.path)
        filename.toolTip = filename.stringValue
        counts.stringValue = ""
        patch.show(nil, loading: true)
        let version = selectedVersion
        request = Task { [weak self, read, snapshot] in
            let result = await read(entry, snapshot, version)
            guard !Task.isCancelled, let self else { return }
            patch.show(result)
            if case .patch(let diff) = result {
                let summary = NSMutableAttributedString()
                let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
                summary.append(NSAttributedString(string: "+\(diff.additions)  ", attributes: [.font: font, .foregroundColor: GitFileState.added.color]))
                summary.append(NSAttributedString(string: "−\(diff.deletions)", attributes: [.font: font, .foregroundColor: GitFileState.deleted.color]))
                counts.attributedStringValue = summary
            }
            request = nil
        }
    }

}
