import AppKit

/// Page cursors belong to one pane and one prefix. Back navigation remembers only cursors, never rows.
struct BucketPagePosition {
    private static let historyLimit = 64
    var prefix = ""
    var token: String?
    private(set) var number = 1
    private(set) var previous: [String?] = []

    init(prefix: String = "") { self.prefix = prefix }

    func advancing(to next: String) throws -> Self {
        guard token != next, !previous.contains(next) else { throw S3Error.badResponse }
        var result = self
        if result.previous.count == Self.historyLimit { result.previous.removeFirst() }
        result.previous.append(token)
        result.number += 1
        result.token = next
        return result
    }

    func back() -> Self? {
        var result = self
        guard let cursor = result.previous.popLast() else { return nil }
        result.number -= 1
        result.token = cursor
        return result
    }
}

/// A virtual account directory. Its rows never become files on disk until the user opens a bucket.
final class ObjectAccountBrowser: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    typealias Reader = @Sendable (String, String?) async throws -> ObjectBucketPage
    private let read: Reader
    private let openBucket: @Sendable (ObjectBucket) async throws -> URL
    private let navigate: (URL) -> Void
    let table = BucketTableView()
    private let search = NSSearchField()
    private let status = NSTextField(labelWithString: "")
    private let first = NSButton(), previous = NSButton(), next = NSButton(), open = NSButton()
    private(set) var request: Task<Void, Never>?
    private(set) var position = BucketPagePosition()
    private(set) var page: ObjectBucketPage?
    private var retryPosition: BucketPagePosition?

    init(read: @escaping Reader, open: @escaping @Sendable (ObjectBucket) async throws -> URL, navigate: @escaping (URL) -> Void) {
        self.read = read
        openBucket = open
        self.navigate = navigate
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit { request?.cancel() }

    override func loadView() {
        let root = NSView()
        ThemeStyle.bind(root, to: .content)
        search.placeholderString = String(localized: "Name prefix")
        search.sendsWholeSearchString = false
        search.sendsSearchStringImmediately = false
        search.target = self
        search.action = #selector(submitSearch)
        configure(first, title: String(localized: "First Page"), symbol: "backward.end", action: #selector(firstPage))
        configure(previous, title: String(localized: "Previous Page"), symbol: "chevron.backward", action: #selector(previousPage))
        configure(next, title: String(localized: "Next Page"), symbol: "chevron.forward", action: #selector(nextPage))
        configure(open, title: String(localized: "Open"), symbol: "arrow.turn.down.left", action: #selector(openSelection))

        let controls = NSStackView(views: [search, first, previous, next, open])
        controls.spacing = 4
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("bucket"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.autoresizingMask = [.width]
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(openSelection)
        table.onOpen = { [weak self] in self?.openSelection() }
        scroll.documentView = table
        status.lineBreakMode = .byTruncatingTail
        for child in [controls, scroll, status] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            controls.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            controls.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 6),
            scroll.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            status.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: controls.leadingAnchor), status.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: root.safeAreaLayoutGuide.bottomAnchor, constant: -2)
        ])
        view = root
        updateControls()
    }

    private func configure(_ button: NSButton, title: String, symbol: String, action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.bezelStyle = .accessoryBarAction
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.target = self
        button.action = action
    }

    private func updateControls() {
        first.isEnabled = position.token != nil && request == nil
        previous.isEnabled = !position.previous.isEmpty && request == nil
        next.isEnabled = page?.next != nil && request == nil
        open.isEnabled = table.selectedRow >= 0 && request == nil
    }

    func cancel() { request?.cancel(); request = nil }

    func reload() { load(retryPosition ?? position) }
    func restore(_ saved: BucketPagePosition) {
        position = saved
        search.stringValue = saved.prefix
        load(saved)
    }

    func reveal(name: String) {
        search.stringValue = name
        position = BucketPagePosition(prefix: name)
        page = nil
        table.reloadData()
        load(position, selecting: name)
    }

    @objc private func submitSearch() { search(prefix: search.stringValue) }
    func search(prefix: String) {
        let prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if prefix != position.prefix || request != nil {
            page = nil
            position = BucketPagePosition(prefix: prefix)
            table.reloadData()
        }
        load(BucketPagePosition(prefix: prefix))
    }

    @objc func firstPage() { load(BucketPagePosition(prefix: position.prefix)) }
    @objc func previousPage() { if let target = position.back() { load(target) } }
    @objc func nextPage() {
        guard request == nil, let next = page?.next else { return }
        do { load(try position.advancing(to: next)) }
        catch { show(error) }
    }

    private func load(_ target: BucketPagePosition, selecting name: String? = nil) {
        cancel()
        retryPosition = target
        status.stringValue = String(localized: "Loading…")
        request = Task { [weak self, read] in
            do {
                let result = try await read(target.prefix, target.token)
                try Task.checkCancellation()
                guard let self else { return }
                if let next = result.next { _ = try target.advancing(to: next) }
                position = target
                retryPosition = nil
                page = result
                table.deselectAll(nil)
                table.reloadData()
                if let name, let index = result.buckets.firstIndex(where: { $0.name == name }) {
                    table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                    table.scrollRowToVisible(index)
                } else if !result.buckets.isEmpty { table.scrollRowToVisible(0) }
                status.stringValue = result.buckets.isEmpty && result.next == nil ? String(localized: "No Results") : String(localized: "Page \(target.number)")
                status.toolTip = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                retryPosition = target
                show(error)
            }
            self?.request = nil
            self?.updateControls()
        }
        updateControls()
    }

    @objc func openSelection() {
        let row = table.selectedRow
        guard request == nil, let page, page.buckets.indices.contains(row) else { return }
        let bucket = page.buckets[row]
        status.stringValue = String(localized: "Loading…")
        request = Task { [weak self, openBucket] in
            do {
                let folder = try await openBucket(bucket)
                try Task.checkCancellation()
                guard let self else { return }
                request = nil
                updateControls()
                navigate(folder)
            } catch {
                guard !Task.isCancelled, let self else { return }
                request = nil
                show(error)
                updateControls()
            }
        }
        updateControls()
    }

    private func show(_ error: Error) {
        status.stringValue = RemoteFiles.message(for: error)
        status.toolTip = status.stringValue
    }

    func numberOfRows(in tableView: NSTableView) -> Int { page?.buckets.count ?? 0 }
    func tableViewSelectionDidChange(_ notification: Notification) { updateControls() }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, let page, page.buckets.indices.contains(row) else { return nil }
        let name = page.buckets[row].name
        let label = tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTextField ?? NSTextField(labelWithString: "")
        label.identifier = column.identifier
        label.stringValue = name
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = name
        return label
    }
}


final class BucketTableView: NSTableView {
    var onOpen: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        // Return and the numeric keypad's Enter both open the selected bucket.
        if event.keyCode == 36 || event.keyCode == 76 { onOpen?() }
        else { super.keyDown(with: event) }
    }
}
