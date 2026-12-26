import AppKit

/// One per sidebar presentation. Only an accepted transfer belongs to the queue. Until
/// then the original folder must still belong to the same share, including file promises.
final class SidebarFileDrops {
    typealias ReceivePromises = @MainActor (NSDraggingInfo, URL, CopyProviders, @escaping @MainActor ([URL]) -> Void) -> Bool

    private let pending = PendingFileDrops()
    private let files: FileCommands
    private let places: PlaceChecks
    private let shares: NetworkShareStore
    private let present: BrowserWindows.Sheet
    private let receivePromises: ReceivePromises
    private var generation = UUID()
    private var aliases: [UUID: Task<Void, Never>] = [:]
    private var trashVerdict: (drag: Int, operation: NSDragOperation)?

    init(services: BrowserServices, receivePromises: @escaping ReceivePromises = FileDrop.dropPromised) {
        files = services.files
        places = services.places
        shares = services.remote.shares
        present = services.windows.sheet
        self.receivePromises = receivePromises
    }

    func allowsTrash(_ info: NSDraggingInfo) -> Bool {
        let offer = DragFacts.of(info).offer(for: info)
        return !offer.modifiers.contains(.option) && !offer.operations(in: files.copies).isDisjoint(with: [.move, .delete])
    }

    /// Cache only the eligibility of the items. The requested operation can change on every drag update.
    func trashOperation(_ info: NSDraggingInfo, canTrash: () -> Bool) -> NSDragOperation {
        guard allowsTrash(info) else { return [] }
        if let verdict = trashVerdict, verdict.drag == info.draggingSequenceNumber { return verdict.operation }
        let operation: NSDragOperation = canTrash() ? .delete : []
        trashVerdict = (info.draggingSequenceNumber, operation)
        return operation
    }

    func accept(_ urls: [URL], into folder: SidebarFolder, info: NSDraggingInfo, in view: NSView) -> Bool {
        guard let target = folder.current(in: places, shares: shares) else { return false }
        let copies = files.copies
        let deliver = { [weak self, weak view, generation] (drop: FileDrop.Transfer) in
            guard let self, let view, self.generation == generation,
                  folder.current(in: places, shares: shares) != nil else { return }
            perform(drop, in: view.window)
        }
        guard !urls.isEmpty else {
            return receivePromises(info, target, copies) { files in
                deliver(FileDrop.Transfer(sources: files, target: target, action: .copy, expected: nil))
            }
        }
        pending.accept(urls, into: target, info: info, copies: copies, then: deliver)
        return true
    }

    private func perform(_ drop: FileDrop.Transfer, in window: NSWindow?) {
        let undo = window?.undoManager
        switch drop.action {
        case .copy, .move:
            _ = files.transfer(drop.sources, into: drop.target, move: drop.action == .move, expected: drop.expected,
                               undo: undo, conflicts: .sheet(for: window))
        case .alias:
            let id = UUID()
            aliases[id] = Task { [weak self, files, weak window, generation] in
                defer { self?.aliases[id] = nil }
                do { try await files.makeAliases(of: drop.sources, in: drop.target, undo: undo, expected: drop.expected) }
                catch {
                    guard let self, self.generation == generation, !Task.isCancelled, !(error is CancellationError),
                          let window, FileAlerts.canStillAsk(in: window) else { return }
                    present(NSAlert(error: error), window) { _ in }
                }
            }
        }
    }

    func cancel() {
        generation = UUID()
        trashVerdict = nil
        pending.cancel()
    }

    func settled() async {
        await pending.settled()
        for task in aliases.values { await task.value }
    }
}
