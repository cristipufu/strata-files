import AppKit

/// A keyboard cursor independent of the native selection. A row that now holds another file
/// must never inherit the old file's cursor.
final class FileKeyboardFocus {
    private var position: (index: Int, key: FilePathKey)?
    private let ring = FileKeyboardFocusRing()

    func reset() {
        position = nil
        ring.removeFromSuperview()
    }

    private func matches(_ keyAt: (Int) -> FilePathKey?) -> Bool {
        guard let position else { return false }
        return keyAt(position.index) == position.key
    }

    func update(in view: NSView, keyAt: (Int) -> FilePathKey?, frameAt: (Int) -> NSRect?) {
        guard let position, matches(keyAt), let frame = frameAt(position.index), !frame.isEmpty else {
            ring.removeFromSuperview()
            return
        }
        let inset = frame.insetBy(dx: 2, dy: 2)
        let ringFrame = inset.isEmpty ? frame : inset
        if ring.frame != ringFrame { ring.frame = ringFrame }
        if ring.superview == nil { view.addSubview(ring, positioned: .above, relativeTo: nil) }
    }

    /// Returns true for the file selection shortcuts even in an empty view or when the toggle key repeats.
    func handle(_ event: NSEvent, in view: NSView, count: Int, selected: @autoclosure () -> Int?,
                keyAt: (Int) -> FilePathKey?, frameAt: (Int) -> NSRect?, toggle: (Int) -> Void) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers == .option else { return false }
        let step: Int
        switch event.keyCode {
        case KeyCode.upArrow: step = -1
        case KeyCode.downArrow: step = 1
        case KeyCode.rightArrow: step = 0
        default: return false
        }
        if step == 0, event.isARepeat { return true }

        let current = matches(keyAt) ? position?.index : nil
        if step == 0, position != nil, current == nil { return true }
        let start = current ?? selected()
        let first = start.map { $0 + step } ?? (step < 0 ? count - 1 : 0)
        var next = first
        while (0..<count).contains(next) {
            if let key = keyAt(next) {
                position = (next, key)
                update(in: view, keyAt: keyAt, frameAt: frameAt)
                if let frame = frameAt(next) { view.scrollToVisible(frame) }
                if step == 0 { toggle(next) }
                return true
            }
            next += step == 0 ? 1 : step
        }
        return true
    }
}

private final class FileKeyboardFocusRing: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
        path.lineWidth = 2
        path.setLineDash([4, 2], count: 2, phase: 0)
        ThemeStyle.accent.setStroke()
        path.stroke()
    }
}

extension NSTableView {
    func fileKeyboardFrame(at row: Int) -> NSRect? {
        guard (0..<numberOfRows).contains(row) else { return nil }
        return rect(ofRow: row).intersection(NSRect(x: visibleRect.minX, y: bounds.minY,
                                                    width: visibleRect.width, height: bounds.height))
    }

    func toggleKeyboardRow(_ row: Int) {
        if selectedRowIndexes.contains(row) {
            deselectRow(row)
        } else {
            selectRowIndexes([row], byExtendingSelection: true)
        }
    }
}
