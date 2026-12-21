import AppKit

/// One per sidebar presentation. Only an accepted transfer belongs to the queue. Until
/// then the original folder must still belong to the same share, including file promises.
final class SidebarFileDrops {
    typealias ReceivePromises = @MainActor (NSDraggingInfo, URL, CopyProviders, @escaping @MainActor ([URL]) -> Void) -> Bool

    private let pending = PendingFileDrops()
    private let transfers: TransferQueue
    private let places: PlaceChecks
    private let shares: NetworkShareStore
    private let receivePromises: ReceivePromises
    private var generation = UUID()

    init(transfers: TransferQueue, places: PlaceChecks, shares: NetworkShareStore,
         receivePromises: @escaping ReceivePromises = FileDrop.dropPromised) {
        self.transfers = transfers
        self.places = places
        self.shares = shares
        self.receivePromises = receivePromises
    }

    func accept(_ urls: [URL], into folder: SidebarFolder, info: NSDraggingInfo, in view: NSView) -> Bool {
        guard let target = folder.current(in: places, shares: shares) else { return false }
        let copies = transfers.copies
        let deliver = { [weak self, weak view, generation] (drop: FileDrop.Transfer) in
            guard let self, let view, self.generation == generation,
                  folder.current(in: places, shares: shares) != nil else { return }
            transfers.enqueue(drop.sources, to: drop.target, mode: drop.mode,
                              undo: view.window?.undoManager, conflicts: .sheet(for: view.window))
        }
        guard !urls.isEmpty else {
            return receivePromises(info, target, copies) { files in
                deliver(FileDrop.Transfer(sources: files, target: target, mode: .copy))
            }
        }
        pending.accept(urls, into: target, info: info, copies: copies, then: deliver)
        return true
    }

    func cancel() {
        generation = UUID()
        pending.cancel()
    }

    func settled() async { await pending.settled() }
}
