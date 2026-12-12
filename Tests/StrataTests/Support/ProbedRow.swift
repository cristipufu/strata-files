import AppKit

/// Records the real invalid native call before AppKit can throw through a Swift task.
@MainActor final class ProbedRow: NSTableRowView {
    private(set) var invalidColumns: [Int] = []
    private(set) var cellReads = 0

    override func view(atColumn column: Int) -> Any? {
        cellReads += 1
        guard column >= 0, column < numberOfColumns else {
            invalidColumns.append(column)
            return nil
        }
        return super.view(atColumn: column)
    }
}
