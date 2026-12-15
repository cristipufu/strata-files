import AppKit

/// File indexes follow the visible reading order. Collection sections and table headings are presentation only.
struct FileSections {
    struct Section {
        let group: FileGroup?
        let files: Range<Int>
    }

    let entries: [FileEntry]
    let sections: [Section]
    let grouping: FolderGrouping
    var isGrouped: Bool { grouping != .none }

    init(_ files: [FileEntry] = [], grouping: FolderGrouping = .none) {
        self.grouping = grouping
        guard grouping != .none, !files.isEmpty else {
            entries = files
            sections = [Section(group: nil, files: files.indices)]
            return
        }
        var ordered: [FileEntry] = []
        ordered.reserveCapacity(files.count)
        sections = FileGroup.sections(files, grouping: grouping, entry: { $0 }).map { group, members in
            let start = ordered.count
            ordered.append(contentsOf: members)
            return Section(group: group, files: start..<ordered.count)
        }
        entries = ordered
    }

    func index(at path: IndexPath) -> Int? {
        guard path.count == 2, sections.indices.contains(path.section) else { return nil }
        let range = sections[path.section].files
        guard path.item >= 0, path.item < range.count else { return nil }
        return range.lowerBound + path.item
    }

    func path(for index: Int) -> IndexPath? {
        guard entries.indices.contains(index) else { return nil }
        let section = sectionBoundary(in: sections.indices) { sections[$0].files.upperBound > index }
        guard sections.indices.contains(section) else { return nil }
        return IndexPath(item: index - sections[section].files.lowerBound, section: section)
    }

    var rowCount: Int { entries.count + (isGrouped && !entries.isEmpty ? sections.count : 0) }

    /// Table positions for the files and for a heading that may anchor the viewport.
    func indexTableRows(into rows: inout [FilePathKey: Int]) {
        rows.removeAll(keepingCapacity: true)
        for (offset, section) in sections.enumerated() {
            let precedingHeadings = section.group == nil ? 0 : offset + 1
            if let group = section.group { rows[group.viewportKey] = section.files.lowerBound + offset }
            for index in section.files { rows[entries[index].fileViewKey] = index + precedingHeadings }
        }
    }

    func heading(atRow row: Int) -> FileGroup? {
        guard let section = tableSection(atRow: row), sections[section].files.lowerBound + section == row else { return nil }
        return sections[section].group
    }

    func entry(atRow row: Int) -> FileEntry? {
        guard isGrouped else { return entries.indices.contains(row) ? entries[row] : nil }
        guard let section = tableSection(atRow: row) else { return nil }
        let index = row - section - 1
        return sections[section].files.contains(index) ? entries[index] : nil
    }

    /// Each preceding group and this group add one heading before the last file.
    private func tableSection(atRow row: Int) -> Int? {
        guard isGrouped, row >= 0, row < rowCount else { return nil }
        let section = sectionBoundary(in: sections.indices) { sections[$0].files.upperBound + $0 >= row }
        return sections.indices.contains(section) ? section : nil
    }
}

/// Headings can be as numerous as the files. Find the first matching section in ordered
/// file, row or layout ranges, returning the end index when none matches.
func sectionBoundary(in indices: Range<Int>, where starts: (Int) -> Bool) -> Int {
    var lower = indices.lowerBound, upper = indices.upperBound
    while lower < upper {
        let middle = lower + (upper - lower) / 2
        if starts(middle) { upper = middle }
        else { lower = middle + 1 }
    }
    return lower
}
