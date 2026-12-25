import AppKit

/// One per sidebar presentation. Only an accepted transfer belongs to the queue. Until
/// then the original folder must still belong to the same share, including file promises.
final class SidebarFileDrops {
    typealias ReceivePromises = @MainActor (NSDraggingInfo, URL, CopyProviders, @escaping @MainActor ([URL]) -> Void) -> Bool

    private let pending = PendingFileDrops()
    private let files: FileCommands
    private let places: PlaceChecks
    private let shares: NetworkShareStore
    private let receivePromises: ReceivePromises
    private var generation = UUID()

    init(files: FileCommands, places: PlaceChecks, shares: NetworkShareStore,
         receivePromises: @escaping ReceivePromises = FileDrop.dropPromised) {
        self.files = files
        self.places = places
        self.shares = shares
        self.receivePromises = receivePromises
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
                deliver(FileDrop.Transfer(sources: files, target: target, action: .copy))
            }
        }
        pending.accept(urls, into: target, info: info, copies: copies, then: deliver)
        return true
    }

    private func perform(_ drop: FileDrop.Transfer, in window: NSWindow?) {
        let undo = window?.undoManager
        switch drop.action {
        case .copy, .move:
            let transfers = files.transfers
            transfers.enqueue(drop.sources, to: drop.target, mode: drop.action == .move ? .move : .copy,
                              undo: undo, conflicts: .sheet(for: window))
        case .alias:
            Task { [files, weak window] in
                do { try await files.makeAliases(of: drop.sources, in: drop.target, undo: undo) }
                catch { if let window { NSAlert(error: error).beginSheetModal(for: window) { _ in } } }
            }
        }
    }

    func cancel() {
        generation = UUID()
        pending.cancel()
    }

    func settled() async { await pending.settled() }
}
