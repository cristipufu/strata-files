import Foundation

/// Owns a browser's folder reads and their lifetime. AppKit decides when to apply a delivered listing, including
/// deferring it while a native name editor is open; a read completing does not mean those entries are on screen.
@MainActor final class BrowserLoading {
    struct Delivery {
        /// The folder the read listed: the one asked for, or where a link or alias to a folder led.
        let folder: URL
        let entries: [FileEntry]
        /// The first listing since the browser went to this folder: where it has arrived.
        let landed: Bool
        let fromTop: Bool
        /// The order the entries were read in, if they were sorted as they were read.
        let sortedBy: BrowserOrdering.Snapshot?
        var complete = true
        var progressive = false
    }

    let reads: DirectoryReadSession
    private let reader: DirectoryReader
    let space: BrowserVolumeSpace
    private struct ChildRead {
        let node: FileNode
        let session: DirectoryReadSession
    }
    private var children: [ObjectIdentifier: ChildRead] = [:]
    // Refresh may overtake the first read. Its eventual entries still start at the new folder’s top.
    private var opensAtTop = false
    private(set) var directory: URL?
    private(set) var error: Error?
    private(set) var isLoaded = false
    private(set) var isLoadingFolder = false
    private(set) var hasPartialListing = false

    init(reader: DirectoryReader, volumeSpace: VolumeCapacityCache,
         now: @escaping @Sendable () -> Date = Date.init) {
        self.reader = reader
        space = BrowserVolumeSpace(cache: volumeSpace, now: now)
        reads = DirectoryReadSession(reader: reader)
    }

    isolated deinit {
        reads.invalidate()
        for child in children.values { child.session.invalidate() }
    }

    func navigate(to directory: URL, newFolder: Bool) {
        self.directory = directory
        if newFolder {
            hasPartialListing = false
            isLoaded = false
            error = nil
            opensAtTop = true
            isLoadingFolder = true
            space.show(nil)
        }
    }

    func reload(showHidden: Bool, applications: ApplicationsFolders, scrollToTop: Bool, invalidateCopy: Bool = false,
                sortedBy: BrowserOrdering.Snapshot?, after: Task<Void, Never>? = nil,
                receive: @escaping @MainActor @Sendable (Result<Delivery, Error>) -> Void, refreshCapacity: @escaping () -> Void) {
        guard let directory else { return }
        cancelChildren()
        let progressive = opensAtTop
        reads.load(directory, showHidden: showHidden, applications: applications, invalidateCopy: invalidateCopy,
                   sortedBy: sortedBy, after: after, progressive: progressive,
                   progress: { [weak self] listing, _ in
                       self?.deliver(listing, complete: false, progressive: true, scrollToTop: scrollToTop, sortedBy: sortedBy, receive: receive)
                   }) { [weak self] result, generation in
            guard let self else { return }
            isLoadingFolder = false
            switch result {
            case .success(let listing):
                deliver(listing, complete: true, progressive: progressive, scrollToTop: scrollToTop, sortedBy: sortedBy, receive: receive)
            case .failure(let failure):
                error = failure
                isLoaded = true
                receive(.failure(failure))
            }
            // Applying entries can synchronously navigate or replace the folder with results.
            guard reads.generation == generation else { return }
            refreshCapacity()
        }
    }

    private func deliver(_ listing: Listing, complete: Bool, progressive: Bool, scrollToTop: Bool, sortedBy: BrowserOrdering.Snapshot?,
                         receive: (Result<Delivery, Error>) -> Void) {
        error = nil
        directory = listing.folder
        space.show(listing.folder)
        isLoadingFolder = false
        let landed = opensAtTop, fromTop = opensAtTop || (scrollToTop && !hasPartialListing)
        opensAtTop = false
        if !complete { hasPartialListing = true }
        receive(.success(Delivery(folder: listing.folder, entries: listing.entries, landed: landed,
                                  fromTop: fromTop, sortedBy: sortedBy, complete: complete, progressive: progressive)))
    }

    func applied(preservingChildren: Bool = false, complete: Bool = true) {
        if !preservingChildren { cancelChildren() }
        isLoaded = true
        hasPartialListing = !complete
    }

    func showResults(loaded: Bool = true) {
        invalidate()
        isLoadingFolder = false
        error = nil
        isLoaded = loaded
        hasPartialListing = false
    }

    func invalidate() {
        reads.invalidate()
        space.show(nil)
        cancelChildren()
    }

    private func cancelChildren() {
        for child in children.values { child.session.invalidate() }
        children.removeAll()
    }

    /// A collapsed or hidden branch has no owner for an outstanding child read.
    func keepChildReads(for visible: Set<ObjectIdentifier>) {
        for key in children.keys where !visible.contains(key) {
            children.removeValue(forKey: key)?.session.invalidate()
        }
    }

    func invalidateChildren(of node: FileNode) {
        children.removeValue(forKey: ObjectIdentifier(node))?.session.invalidate()
    }

    /// An expanded folder's watcher saw it change: `read` it again now, or once its read under way is delivered.
    func folderChanged(_ node: FileNode, read: @escaping () -> Void) {
        guard let session = children[ObjectIdentifier(node)]?.session else { return read() }
        session.folderChanged(read: read)
    }

    /// Coalesce native outline requests by row identity, not path. A replaced row can use the same path while an
    /// earlier read finishes. Root refreshes invalidate every child session before reusing any surviving rows.
    @discardableResult
    func loadChildren(of node: FileNode, showHidden: Bool, applications: ApplicationsFolders,
                      invalidateCopy: Bool = false, after watched: Task<Void, Never>? = nil,
                      receive: @escaping ([FileEntry]) -> Void) -> Task<Void, Never> {
        let key = ObjectIdentifier(node)
        if invalidateCopy { invalidateChildren(of: node) }
        if let work = children[key]?.session.task { return work }
        let session = DirectoryReadSession(reader: reader)
        children[key] = ChildRead(node: node, session: session)
        return session.load(node.url, showHidden: showHidden, applications: applications,
                            invalidateCopy: invalidateCopy, after: watched) { [weak self, weak session] result, _ in
            guard let self, let session, children[key]?.session === session else { return }
            children.removeValue(forKey: key)
            receive((try? result.get())?.entries ?? [])
        }
    }
}
