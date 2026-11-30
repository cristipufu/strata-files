import AppKit
import StrataPreviews
import UniformTypeIdentifiers

final class MarkupEditor: NSView {
    override var acceptsFirstResponder: Bool { true }
    private let loader = PreviewView(frame: .zero)
    var loadingTask: Task<Void, Never>? { loader.loadingTask }
    var savingTask: Task<Void, Never>? { output.task }
    private let labelText = NSTextField()
    private let ink = NSColorWell()
    private let canvas = MarkupCanvas()
    private let status = NSTextField(labelWithString: "")
    private let previous = NSButton(title: String(localized: "Previous Page"), target: nil, action: nil)
    private let next = NSButton(title: String(localized: "Next Page"), target: nil, action: nil)
    private let undoStroke = NSButton(title: String(localized: "Undo"), target: nil, action: nil)
    private let save = NSButton(title: String(localized: "Save a Copy"), target: nil, action: nil)
    private let output: PreviewEditSave
    private var document: MarkupDocument?
    private var strokes: [MarkupAnnotation] = []
    private var page = 0
    private var saving = false
    var onClose: (() -> Void)?

    init(url: URL, type: UTType, output: PreviewEditSave, accepts: @escaping @Sendable (FileReadSource) throws -> Void) {
        self.output = output
        super.init(frame: .zero)
        ThemeStyle.bind(self, to: .content)
        let cancel = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(closeEditor))
        for (button, action) in [(previous, #selector(previousPage)), (next, #selector(nextPage)),
                                 (undoStroke, #selector(undoLast)), (save, #selector(saveCopy))] {
            button.target = self
            button.action = action
        }
        let tools = NSSegmentedControl(labels: [String(localized: "Draw"), String(localized: "Line"), String(localized: "Rectangle"), String(localized: "Text")],
                                       trackingMode: .selectOne, target: self, action: #selector(selectTool(_:)))
        tools.selectedSegment = 0
        ink.color = .red
        ink.setContentHuggingPriority(.required, for: .horizontal)
        ink.colorWellStyle = .minimal
        ink.setAccessibilityLabel(String(localized: "Color"))
        ink.target = self
        ink.action = #selector(selectInk)
        labelText.placeholderString = String(localized: "Add Text")
        labelText.setAccessibilityLabel(String(localized: "Add Text"))
        labelText.isHidden = true
        let actions = NSStackView(views: [tools, ink, undoStroke, save, cancel])
        let navigation = NSStackView(views: [previous, status, next])
        canvas.translatesAutoresizingMaskIntoConstraints = false
        loader.contentView.addSubview(canvas)
        NSLayoutConstraint.activate(canvas.fillingConstraints(in: loader.contentView))
        let body = NSStackView(views: [actions, labelText, loader, navigation])
        body.orientation = .vertical
        body.alignment = .centerX
        body.spacing = 6
        body.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)
        NSLayoutConstraint.activate(body.fillingConstraints(in: self) + [loader.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -16)])
        loader.setContentHuggingPriority(.defaultLow, for: .vertical)
        canvas.onStroke = { [weak self] points in self?.append(points) }
        canvas.onLabel = { [weak self] point in self?.placeLabel(at: point) }
        update()
        loader.load({
            let document = try await MarkupDocument.open(url, type: type)
            try accepts(document.source)
            return try await (document, document.image(on: 0))
        }, failed: { [weak self] message in self?.status.stringValue = message }, apply: { [weak self] document, image in
            self?.document = document
            self?.canvas.image = image
            self?.update()
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    @objc private func closeEditor() { onClose?() }
    @objc private func previousPage() { show(page - 1) }
    @objc private func nextPage() { show(page + 1) }
    @objc private func selectTool(_ sender: NSSegmentedControl) {
        guard let tool = MarkupCanvas.Tool(rawValue: sender.selectedSegment) else { return }
        canvas.tool = tool
        labelText.isHidden = tool != .text
        if tool == .text { window?.makeFirstResponder(labelText) }
    }

    @objc private func selectInk() {
        if let rgb = ink.color.usingColorSpace(.sRGB) { canvas.color = rgb.cgColor }
    }

    private func placeLabel(at point: CGPoint) {
        record(MarkupAnnotation(page: page, text: labelText.stringValue, at: point, color: canvas.color))
    }

    private func show(_ index: Int) {
        guard let document, !saving, (0..<document.pages).contains(index) else { return }
        page = index
        canvas.image = nil
        update()
        loader.load({ try await document.image(on: index) }, failed: { [weak self] in self?.status.stringValue = $0 },
             apply: { [weak self] image in self?.canvas.image = image; self?.update() })
    }

    func append(_ points: [CGPoint]) {
        record(MarkupAnnotation(page: page, points: points, color: canvas.color))
    }

    private func record(_ annotation: MarkupAnnotation?) {
        guard !saving, canvas.image != nil, strokes.count < MarkupAnnotation.strokeLimit, let stroke = annotation else { return }
        strokes.append(stroke)
        update()
    }

    var canUndoStroke: Bool { !saving && !strokes.isEmpty }

    @objc func undoLast() {
        guard canUndoStroke, let last = strokes.popLast() else { return }
        if last.page != page { show(last.page) } else { update() }
    }

    @objc func saveCopy() {
        guard !saving, let document, !strokes.isEmpty, let window else { return }
        let edits = strokes
        saving = true
        update()
        output.choose(in: window, source: document.source, extension: document.fileExtension, render: {
            try await document.render(edits)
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

    private func update() {
        previous.isHidden = (document?.pages ?? 0) <= 1
        next.isHidden = previous.isHidden
        previous.isEnabled = !saving && page > 0
        next.isEnabled = !saving && page + 1 < (document?.pages ?? 0)
        undoStroke.isEnabled = canUndoStroke
        save.isEnabled = canUndoStroke
        status.stringValue = (document?.pages ?? 0) > 1 ? String(localized: "Page \(page + 1)") : ""
        canvas.strokes = strokes.filter { $0.page == page }
        canvas.acceptsInput = !saving && strokes.count < MarkupAnnotation.strokeLimit
    }

    func stop() {
        loader.stop()
        ink.deactivate()
        output.cancel()
        onClose = nil
    }
}

private final class MarkupCanvas: NSView {
    enum Tool: Int { case draw, line, rectangle, text }
    var tool = Tool.draw { didSet { clearGesture() } }
    var image: CGImage? { didSet { clearGesture() } }
    var strokes: [MarkupAnnotation] = [] { didSet { needsDisplay = true } }
    var acceptsInput = true { didSet { if !acceptsInput { clearGesture() } } }
    var color = MarkupAnnotation.red
    var onLabel: ((CGPoint) -> Void)?
    var onStroke: (([CGPoint]) -> Void)?
    private var points: [CGPoint] = []
    private var imageRect: CGRect {
        guard let image, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = imageRect
        context.draw(image, in: rect)
        for stroke in strokes { stroke.draw(in: context, rect: rect) }
        MarkupAnnotation(page: 0, points: path, color: color)?.draw(in: context, rect: rect)
    }

    private var path: [CGPoint] {
        guard tool == .rectangle, let a = points.first, let b = points.last, points.count > 1 else { return points }
        return [a, CGPoint(x: b.x, y: a.y), b, CGPoint(x: a.x, y: b.y), a]
    }

    private func clearGesture() { points.removeAll(); needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        clearGesture()
        guard acceptsInput, let point = normalized(event), imageRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        if tool == .text { onLabel?(point) } else { points = [point] }
    }

    override func mouseDragged(with event: NSEvent) {
        guard acceptsInput, let first = points.first, let point = normalized(event) else { return }
        if tool == .draw {
            if points.count < MarkupAnnotation.pointLimit, point != points.last { points.append(point) }
        } else { points = [first, point] }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        let completed = path
        clearGesture()
        if completed.count > 1 { onStroke?(completed) }
    }

    private func normalized(_ event: NSEvent) -> CGPoint? {
        let rect = imageRect, point = convert(event.locationInWindow, from: nil)
        guard image != nil, rect.width > 0, rect.height > 0 else { return nil }
        return CGPoint(x: min(1, max(0, (point.x - rect.minX) / rect.width)), y: min(1, max(0, (point.y - rect.minY) / rect.height)))
    }
}
