import AppKit
import StrataPreviews
import UniformTypeIdentifiers

final class MarkupEditor: NSView {
    override var acceptsFirstResponder: Bool { true }
    private let loader = PreviewView(frame: .zero)
    var loadingTask: Task<Void, Never>? { loader.loadingTask }
    var savingTask: Task<Void, Never>? { output.task }
    let toolbar = MarkupToolbar(frame: .zero)
    let canvas = MarkupCanvas()
    private let status = NSTextField(labelWithString: "")
    private let previous = NSButton(title: String(localized: "Previous Page"), target: nil, action: nil)
    private let next = NSButton(title: String(localized: "Next Page"), target: nil, action: nil)
    private let output: PreviewEditSave
    private var document: MarkupDocument?
    private var originals: [Int: MarkupSheet] = [:]
    private var edits: [Int: MarkupSheet] = [:]
    private var page = 0
    private var saving = false
    private var typing = false
    private var invalidText = false
    var onClose: (() -> Void)?

    private struct Revision {
        let page: Int
        let sheet: MarkupSheet
    }
    private var undo: [Revision] = []
    private var redo: [Revision] = []
    var canUndoStroke: Bool { !saving && !undo.isEmpty }
    var canRedo: Bool { !saving && !redo.isEmpty }
    private var ready: Bool { canvas.image != nil && !saving }
    private var sheet: MarkupSheet { edits[page] ?? originals[page] ?? MarkupSheet() }
    private var selected: MarkupAnnotation? {
        guard let i = canvas.selected, sheet.items.indices.contains(i) else { return nil }
        return sheet.items[i]
    }

    init(url: URL, type: UTType, output: PreviewEditSave, turn: Int = 0, preview: MarkupPreview? = nil, accepts: @escaping @Sendable (FileReadSource) throws -> Void) {
        self.output = output
        super.init(frame: .zero)
        ThemeStyle.bind(self, to: .content)
        setUpControls()
        canvas.onCommit = { [weak self] index, item in self?.commit(index, item) }
        canvas.onDelete = { [weak self] in self?.deleteItem() }
        canvas.onSelection = { [weak self] index, edit in self?.select(index, editText: edit) }
        canvas.makeItem = { [weak self] points in self?.makeItem(points) }
        toolbar.onTool = { [weak self] tool in self?.choose(tool) }
        toolbar.onStyle = { [weak self] in self?.applyStyle() }
        toolbar.onText = { [weak self] text in self?.changeText(text) }
        update()
        loader.load({
            let document = try await MarkupDocument.open(url, type: type)
            try accepts(document.source)
            return try await (document, document.load(0, preview: preview))
        }, failed: { [weak self] message in self?.status.stringValue = message }, apply: { [weak self] document, loaded in
            guard let self else { return }
            self.document = document
            toolbar.format.isHidden = document.isPDF
            toolbar.format.selectItem(at: document.isJPEG ? 1 : 0)
            display(loaded)
            if turn != 0 { rotate(clockwise: turn > 0) }
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    private func setUpControls() {
        for (button, action) in [(previous, #selector(previousPage)), (next, #selector(nextPage)),
                                 (toolbar.undo, #selector(undoLast)), (toolbar.redo, #selector(redoLast)),
                                 (toolbar.left, #selector(turnLeft)), (toolbar.right, #selector(turnRight)),
                                 (toolbar.duplicate, #selector(duplicateItem)), (toolbar.remove, #selector(deleteItem)),
                                 (toolbar.cancel, #selector(closeEditor)), (toolbar.save, #selector(saveCopy))] {
            button.target = self
            button.action = action
        }
        let navigation = NSStackView(views: [previous, status, next, toolbar.format, toolbar.cancel, toolbar.save])
        status.font = .systemFont(ofSize: 11)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previous.controlSize = .small
        next.controlSize = .small
        for layer in [canvas.background, canvas] as [NSView] {
            layer.wantsLayer = true
            layer.translatesAutoresizingMaskIntoConstraints = false
            loader.contentView.addSubview(layer)
            NSLayoutConstraint.activate(layer.fillingConstraints(in: loader.contentView))
        }
        let body = NSStackView(views: [toolbar, loader, navigation])
        body.orientation = .vertical
        body.alignment = .centerX
        body.spacing = 6
        body.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 8, right: 8)
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)
        NSLayoutConstraint.activate(body.fillingConstraints(in: self) + [
            loader.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -16),
            navigation.widthAnchor.constraint(lessThanOrEqualTo: loader.widthAnchor)
        ])
        loader.setContentHuggingPriority(.defaultLow, for: .vertical)
    }

    @objc private func closeEditor() { onClose?() }
    @objc private func previousPage() { show(page - 1) }
    @objc private func nextPage() { show(page + 1) }
    @objc private func turnLeft() { rotate(clockwise: false) }
    @objc private func turnRight() { rotate(clockwise: true) }

    private func show(_ index: Int) {
        guard let document, !saving, (0..<document.pages).contains(index) else { return }
        page = index
        canvas.image = nil
        select(nil)
        loader.load({ try await document.load(index) }, failed: { [weak self] in self?.status.stringValue = $0 },
                    apply: { [weak self] loaded in self?.display(loaded) })
    }

    private func display(_ loaded: (CGImage, MarkupSheet)) {
        originals[page] = loaded.1
        canvas.image = loaded.0
        select(nil)
    }

    func choose(_ kind: MarkupAnnotation.Kind?) {
        window?.makeFirstResponder(canvas)
        toolbar.tool = kind
        canvas.tool = kind
        canvas.selected = nil
        typing = false
        invalidText = false
        update()
    }

    func select(_ index: Int?, editText: Bool = false) {
        canvas.selected = index
        canvas.tool = nil
        toolbar.tool = nil
        typing = false
        invalidText = false
        update()
        if editText, selected?.kind == .text {
            window?.makeFirstResponder(toolbar.labelText)
            toolbar.labelText.selectText(nil)
        }
    }

    private func makeItem(_ points: [CGPoint]) -> MarkupAnnotation? {
        guard let kind = canvas.tool, let start = points.first else { return nil }
        let label = toolbar.labelText.stringValue
        let item = kind == .text ? MarkupAnnotation(page: page, text: label.isEmpty ? String(localized: "Text") : label, at: start)
                                : MarkupAnnotation(page: page, points: points, kind: kind)
        guard var value = item else { return nil }
        toolbar.apply(to: &value)
        return value
    }

    func append(_ points: [CGPoint]) {
        if let item = MarkupAnnotation(page: page, points: points) { commit(nil, item) }
    }

    func commit(_ index: Int?, _ item: MarkupAnnotation) {
        guard ready, item.isValid, item.page == page else { return }
        var result = sheet
        if let index {
            guard result.items.indices.contains(index) else { return }
            result.items[index] = item
        } else {
            guard result.items.count < MarkupAnnotation.strokeLimit else { return }
            result.items.append(item)
        }
        record(result)
        select(index ?? result.items.count - 1, editText: index == nil && item.kind == .text)
    }

    private func applyStyle() {
        guard ready, var item = selected, let index = canvas.selected else { return }
        toolbar.apply(to: &item)
        commit(index, item)
    }

    func changeText(_ value: String) {
        guard ready, let index = canvas.selected, selected?.kind == .text else { return }
        var result = sheet
        result.items[index].text = value
        invalidText = !result.items[index].isValid
        if !invalidText {
            record(result, coalesce: typing)
            typing = true
        }
        update(keepText: true)
    }

    @objc func deleteItem() {
        guard ready, let index = canvas.selected, selected != nil else { return }
        var result = sheet
        result.items.remove(at: index)
        record(result)
        select(nil)
    }

    @objc func duplicateItem() {
        guard var item = selected else { return }
        item.move(dx: item.extent.maxX > 0.96 ? -0.03 : 0.03, dy: item.extent.minY < 0.04 ? 0.03 : -0.03)
        commit(nil, item)
    }

    func rotate(clockwise: Bool) {
        guard ready else { return }
        var result = sheet
        result.rotate(clockwise: clockwise)
        record(result)
        select(canvas.selected)
    }

    private func record(_ result: MarkupSheet, coalesce: Bool = false) {
        guard result != sheet else { return }
        if !coalesce {
            undo.append(Revision(page: page, sheet: sheet))
            var budget = 2_000_000
            var keep = 0
            for revision in undo.reversed() {
                budget -= revision.sheet.items.reduce(0) { $0 + $1.points.count }
                if keep >= 96 || (budget < 0 && keep > 0) { break }
                keep += 1
            }
            undo.removeFirst(undo.count - keep)
        }
        redo.removeAll()
        edits[page] = result == originals[page] ? nil : result
    }

    @objc func undoLast() {
        guard canUndoStroke, let last = undo.popLast() else { return }
        redo.append(restore(last))
        toolbar.redo.isEnabled = canRedo
    }

    @objc func redoLast() {
        guard canRedo, let last = redo.popLast() else { return }
        undo.append(restore(last))
        toolbar.undo.isEnabled = canUndoStroke
    }

    private func restore(_ revision: Revision) -> Revision {
        let index = revision.page
        let previous = Revision(page: index, sheet: edits[index] ?? originals[index] ?? MarkupSheet())
        edits[index] = revision.sheet == originals[index] ? nil : revision.sheet
        if index != page { show(index) } else { select(nil) }
        return previous
    }

    @objc func saveCopy() {
        guard ready, !invalidText, let document, !edits.isEmpty, let window else { return }
        let changes = edits
        let jpeg = !document.isPDF && toolbar.format.indexOfSelectedItem == 1
        let ext = document.isPDF ? "pdf" : (jpeg ? "jpg" : "png")
        saving = true
        update()
        output.choose(in: window, source: document.source, extension: ext, render: {
            try await document.render(changes, jpeg: jpeg)
        }) { [weak self] result in
            guard let self else { return }
            saving = false
            update()
            switch result {
            case .success(.some): onClose?()
            case .success(nil): break
            case .failure(let error): status.stringValue = error.localizedDescription
            }
        }
    }

    private func update(keepText: Bool = false) {
        previous.isHidden = (document?.pages ?? 0) <= 1
        next.isHidden = previous.isHidden
        previous.isEnabled = !saving && page > 0
        next.isEnabled = !saving && page + 1 < (document?.pages ?? 0)
        toolbar.undo.isEnabled = canUndoStroke
        toolbar.redo.isEnabled = canRedo
        toolbar.left.isEnabled = ready
        toolbar.right.isEnabled = ready
        toolbar.save.isEnabled = ready && !edits.isEmpty && !invalidText
        toolbar.tools.isEnabled = ready
        toolbar.remove.isEnabled = ready && selected != nil
        toolbar.duplicate.isEnabled = toolbar.remove.isEnabled && sheet.items.count < MarkupAnnotation.strokeLimit
        if !keepText { toolbar.display(selected) }
        var hint = (document?.pages ?? 0) > 1 ? String(localized: "Page \(page + 1)") : ""
        if document?.isPDF == true && edits.values.contains(where: { $0.items.contains { $0.kind.isMask } }) {
            hint += "  " + String(localized: "All pages will be saved as images.")
        }
        if invalidText { hint = String(localized: "Enter 1–256 characters.") }
        status.stringValue = hint
        status.toolTip = hint
        canvas.sheet = sheet
        canvas.acceptsInput = ready
    }

    func stop() {
        loader.stop()
        for well in [toolbar.ink, toolbar.fill] where well.isActive { well.deactivate() }
        output.cancel()
        onClose = nil
    }
}
