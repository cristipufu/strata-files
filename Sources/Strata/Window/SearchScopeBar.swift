import AppKit

/// A pane keeps its search controls when focus moves to the other side.
final class SearchScopeBar: PaneAccessory {
    var onScopeChange: ((_ everywhere: Bool) -> Void)?
    var onSave: (() -> Void)?
    /// Match Case was switched (the search's `case:`).
    var onMatchCase: ((Bool) -> Void)?
    var onFilters: ((NSView) -> Void)?

    private let scope = NSSegmentedControl()
    private let caseTitle = String(localized: "Match Case")
    private lazy var matchCase = NSButton(checkboxWithTitle: caseTitle, target: nil, action: nil)
    private let stack = NSStackView()
    private let everywhereTitle = String(localized: "Everywhere", comment: "Search scope: the whole index")
    private let summary = NSTextField(labelWithString: "")
    private let save = NSButton()
    private let filters = NSButton()
    private var revision: Int?
    private var folder: String?

    func shows(revision: Int, folder: String) -> Bool {
        self.revision == revision && self.folder == folder
    }

    func unbind() {
        revision = nil
        onScopeChange = nil
        onMatchCase = nil
        onSave = nil
        onFilters = nil
    }

    override func loadView() {
        scope.segmentStyle = .automatic
        scope.trackingMode = .selectOne
        scope.controlSize = .small
        scope.target = self
        scope.action = #selector(scopeChanged)

        matchCase.controlSize = .small
        matchCase.font = .systemFont(ofSize: 11)
        matchCase.target = self
        matchCase.action = #selector(matchCaseChanged)
        matchCase.setAccessibilityLabel(caseTitle)
        matchCase.toolTip = String(localized: "Names must match the letters’ case and accents exactly (case: in the search)", comment: "Keep case: as is, it is search syntax")

        summary.font = .systemFont(ofSize: 11)
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        summary.setContentCompressionResistancePriority(.init(100), for: .horizontal)

        save.bezelStyle = .accessoryBarAction
        save.controlSize = .small
        save.image = NSImage(systemSymbolName: "bookmark", accessibilityDescription: nil)
        save.imagePosition = .imageLeading
        save.title = String(localized: "Save Search")
        save.target = self
        save.action = #selector(saveClicked)

        filters.title = String(localized: "Filters…")
        filters.image = NSImage(systemSymbolName: "line.3.horizontal.decrease", accessibilityDescription: nil)
        filters.imagePosition = .imageLeading
        filters.bezelStyle = .accessoryBarAction
        filters.controlSize = .small
        filters.target = self
        filters.action = #selector(filtersClicked)

        for button in [filters, save] {
            button.toolTip = button.title
            button.setAccessibilityLabel(button.title)
        }
        if placement == .header {
            stack.setViews([scope, matchCase, filters, save], in: .leading)
            constrainHeaderActions()
        } else {
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            stack.setViews([scope, matchCase, summary, spacer, filters, save], in: .leading)
        }
        stack.spacing = Layout.spacing
        view = content(holding: stack)
    }

    private enum Layout {
        case regular, compactActions, compact

        static let minimumSummary: CGFloat = 44
        static let minimumActionWidth: CGFloat = 24
        static let spacing: CGFloat = 8
        static let compactSpacing: CGFloat = 4
    }

    private var regularWidth: CGFloat = 0
    private var labeledScopeWidth: CGFloat = 0
    private var layout: Layout?
    private var scopeTitles: [String] = []

    override func viewWillLayout() {
        super.viewWillLayout()
        if placement == .toolbar { fitControls(width: view.bounds.width) }
    }

    override func fitHeader(width: CGFloat) {
        fitControls(width: width)
    }

    /// Symbol and bezel widths vary across macOS versions. Share any loss of padding
    /// between the two actions before the stack clips the trailing button.
    private func constrainHeaderActions() {
        for button in [filters, save] {
            preferMinimumWidth(Layout.minimumActionWidth, for: button)
        }
        let balanced = filters.widthAnchor.constraint(equalTo: save.widthAnchor)
        balanced.priority = FittingPriority.secondary
        balanced.isActive = true
    }

    /// Keep every action reachable even with a long folder name or a divider all the way to one side.
    private func measureControls() {
        layout = nil
        apply(.regular)
        let margins = stack.edgeInsets.left + stack.edgeInsets.right
        let gaps = stack.views.filter { !$0.isHidden }.count - 1
        let leading = scope.intrinsicContentSize.width + (matchCase.isHidden ? 0 : matchCase.intrinsicContentSize.width)
        let summarySpace = placement == .header ? 0 : Layout.minimumSummary
        let fixedWidth = margins + leading + summarySpace + CGFloat(gaps) * Layout.spacing
        regularWidth = fixedWidth + filters.intrinsicContentSize.width + save.intrinsicContentSize.width
        apply(.compactActions)
        labeledScopeWidth = fixedWidth + filters.intrinsicContentSize.width + save.intrinsicContentSize.width
        fitControls(width: view.bounds.width)
    }

    private func fitControls(width available: CGFloat) {
        guard !scopeTitles.isEmpty else { return }
        if available >= regularWidth || (placement == .toolbar && available == 0) { apply(.regular) }
        else if available >= labeledScopeWidth { apply(.compactActions) }
        else { apply(.compact) }
    }

    private func apply(_ next: Layout) {
        guard next != layout else { return }
        layout = next
        let compact = next == .compact
        stack.spacing = compact ? Layout.compactSpacing : Layout.spacing
        matchCase.title = compact ? "Aa" : caseTitle
        for button in [filters, save] {
            button.imagePosition = next == .regular ? .imageLeading : .imageOnly
            if placement == .header {
                let resistance = compact ? FittingPriority.action : .defaultHigh
                button.setContentCompressionResistancePriority(resistance, for: .horizontal)
            }
        }
        for (index, title) in scopeTitles.enumerated() {
            let symbol = index == 0 ? "globe" : "folder"
            scope.setLabel(compact ? "" : title, forSegment: index)
            scope.setImage(compact ? NSImage(systemSymbolName: symbol, accessibilityDescription: title) : nil, forSegment: index)
            scope.setToolTip(title, forSegment: index)
        }
    }

    /// `caseApplies`: off for searches Spotlight or a plain-English reading answers (case means nothing there).
    func configure(folderName: String?, everywhere: Bool, matchCase: Bool, caseApplies: Bool, revision: Int? = nil) {
        self.revision = revision
        folder = folderName
        loadViewIfNeeded()
        setMatchCase(matchCase, applies: caseApplies)
        scopeTitles = [everywhereTitle]
        if let folderName {
            scopeTitles.append(String(localized: "“\(folderName)”", comment: "Search scope: the current folder, by name in quotes"))
        }
        scope.segmentCount = scopeTitles.count
        scope.selectedSegment = everywhere || folderName == nil ? 0 : 1
        measureControls()
    }

    private func setMatchCase(_ on: Bool, applies: Bool) {
        loadViewIfNeeded()
        matchCase.state = on ? .on : .off
        matchCase.isHidden = !applies && !on
    }

    func setSummary(_ text: String) {
        guard summary.stringValue != text else { return }
        loadViewIfNeeded()
        summary.stringValue = text
        summary.toolTip = text
        scope.setAccessibilityHelp(text)
        view.toolTip = text
    }

    @objc private func scopeChanged() {
        onScopeChange?(scope.selectedSegment == 0)
    }

    @objc private func matchCaseChanged() {
        onMatchCase?(matchCase.state == .on)
    }

    @objc private func saveClicked() {
        onSave?()
    }

    @objc private func filtersClicked() { onFilters?(filters) }
}
