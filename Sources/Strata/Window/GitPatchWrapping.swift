import CoreText
import Foundation

/// Core Text measures against the same font and width as the cells. Visual rows retain their original source row.
nonisolated struct GitPatchWrapping: Sendable {
    struct Fragment: Sendable {
        let line: Int
        let offset: Int
        let text: String
    }
    private(set) var rows: [Fragment] = []
    private var starts: [Int] = []

    func firstRow(of line: Int) -> Int { starts[line] }

    func row(of line: Int, near offset: Int) -> Int {
        let first = firstRow(of: line)
        let end = starts[line + 1]
        var row = first
        while row + 1 < end, rows[row + 1].offset <= offset { row += 1 }
        return row
    }

    @concurrent static func layout(_ patch: GitPatch, width: CGFloat, fontName: String, size: CGFloat) async -> Self? {
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        var layout = Self()
        layout.starts.reserveCapacity(patch.lines.count + 1)
        layout.rows.reserveCapacity(patch.lines.count)
        for (index, line) in patch.lines.enumerated() {
            guard !Task.isCancelled else { return nil }
            layout.starts.append(layout.rows.count)
            let text = line.displayText
            if text.isEmpty {
                layout.rows.append(Fragment(line: index, offset: 0, text: ""))
                continue
            }
            let source = text as NSString
            let typesetter = CTTypesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            var offset = 0
            while offset < source.length {
                guard !Task.isCancelled else { return nil }
                let length = CTTypesetterSuggestLineBreak(typesetter, offset, Double(width))
                let count = length > 0 ? length : source.rangeOfComposedCharacterSequence(at: offset).length
                let range = NSRange(location: offset, length: min(count, source.length - offset))
                layout.rows.append(Fragment(line: index, offset: offset, text: source.substring(with: range)))
                offset += range.length
            }
        }
        layout.starts.append(layout.rows.count)
        return layout
    }
}
