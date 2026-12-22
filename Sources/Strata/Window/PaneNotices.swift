import AppKit

/// One tab can have a folder notice and a temporary operation over it. Only the current operation has a button.
@MainActor final class PaneNotices {
    struct Archive {
        let id = UUID()
        let url: URL
        let revision: Int
        let stop: (() -> Void)?
    }

    enum Source: Equatable {
        case opening(ObjectIdentifier)
        case archive(UUID)
        case folder(FolderNotice)
    }

    private let readTrashes: () async -> [Trash.Contents]
    private var folder: URL?
    private var source: Source?
    private(set) var bar: NoticeBar?
    private(set) var trashRead: Task<Void, Never>?
    private(set) var otherTrashes: FolderNotice?
    var problem: FolderNotice?
    var archive: Archive?

    init(readTrashes: @escaping () async -> [Trash.Contents] = Trash.contents) {
        self.readTrashes = readTrashes
    }

    isolated deinit { trashRead?.cancel() }

    /// The other side gaining focus leaves this read alone. A hidden tab checks again when shown.
    func visit(_ url: URL?, changed: @escaping () -> Void) {
        guard folder != url else { return }
        leaveFolder()
        folder = url
        guard let url, Trash.isTrash(url) else { return }
        trashRead = Task { [weak self, readTrashes] in
            guard !Task.isCancelled else { return }
            let trashes = await readTrashes()
            guard !Task.isCancelled, let self else { return }
            trashRead = nil
            otherTrashes = FolderNotice.otherTrashes(trashes, besides: url)
            changed()
        }
    }

    /// A native button retained while tracking a click must not acquire another request's action.
    func show(_ next: Source, at placement: PaneAccessory.Placement, configure: (NoticeBar) -> Void) -> NoticeBar {
        if next == source, let bar, bar.placement == placement { return bar }
        dismiss()
        let nextBar = NoticeBar(placement: placement)
        configure(nextBar)
        bar = nextBar
        source = next
        return nextBar
    }

    func dismiss() {
        bar?.hide()
        bar = nil
        source = nil
    }

    func tabWillHide() {
        leaveFolder()
        dismiss()
    }

    func stop() {
        tabWillHide()
        archive = nil
        problem = nil
    }

    private func leaveFolder() {
        folder = nil
        trashRead?.cancel()
        trashRead = nil
        otherTrashes = nil
    }
}
