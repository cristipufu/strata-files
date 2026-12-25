import AppKit

/// A headless drag supplies its own modifiers so tests never observe the user's keyboard.
protocol DragKeys {
    var dragModifiers: NSEvent.ModifierFlags { get }
    var isButtonDown: Bool { get }
}

/// A view of Strata's that files are dragged out of.
protocol FileDragSource: AnyObject {
    /// What it offers within Strata for the files on `pasteboard`, whatever keys are held.
    func sourceMask(_ pasteboard: NSPasteboard) -> NSDragOperation
}

/// A drop can outlive AppKit's drag session while the disk answers. Keep exactly what was
/// offered, where it landed and the keys held on release, without retaining NSDraggingInfo.
struct FileDrop {
    /// One pass for the original paths, one for a resolved destination and one final decision.
    private static let decisionPasses = 3
    private let urls: [URL]
    private let target: URL
    private let mask: NSDragOperation
    private let modifiers: NSEvent.ModifierFlags
    private let copies: CopyProviders

    init(_ urls: [URL], into target: URL, mask: NSDragOperation, modifiers: NSEvent.ModifierFlags, copies: CopyProviders) {
        self.urls = urls
        self.target = target
        self.mask = mask
        self.modifiers = modifiers
        self.copies = copies
    }

    init(_ urls: [URL], into target: URL, info: NSDraggingInfo, copies: CopyProviders) {
        let offer = Self.offer(of: info)
        self.init(urls, into: target, mask: offer.mask, modifiers: offer.modifiers, copies: copies)
    }

    struct Offer {
        let mask: NSDragOperation
        let modifiers: NSEvent.ModifierFlags
    }

    /// The keys can go up before a busy main thread takes the drop. Once the button is up, what was read last while it
    /// was down counts, which is what the pointer showed.
    private static func offer(of info: NSDraggingInfo) -> Offer {
        let drag = DragFacts.of(info)
        if !isButtonDown(info), let shown = drag.offer { return shown }
        let offer = Offer(mask: offered(by: info), modifiers: modifiers(info))
        drag.offer = offer
        return offer
    }

    private static func isButtonDown(_ info: NSDraggingInfo) -> Bool {
        (info as? DragKeys)?.isButtonDown ?? (NSEvent.pressedMouseButtons != 0)
    }

    /// While Command is held, macOS takes out of the offer whether the files may be moved. A view of Strata's says it
    /// itself. Another app's offer can't be read, so its files are then never moved.
    private static func offered(by info: NSDraggingInfo) -> NSDragOperation {
        guard modifiers(info).intersection([.command, .option, .control]) == .command,
              let source = info.draggingSource as? any FileDragSource else { return info.draggingSourceOperationMask }
        return source.sourceMask(info.draggingPasteboard)
    }

    private static func modifiers(_ info: NSDraggingInfo) -> NSEvent.ModifierFlags {
        (info as? DragKeys)?.dragModifiers ?? NSEvent.modifierFlags
    }

    /// Command and Option ask for an alias and nothing else: a drop that can't make one never copies or moves instead.
    /// Only the keys say so. While they're held, macOS takes `.link` out of what the source offers.
    static func asksForAlias(_ info: NSDraggingInfo) -> Bool { asksForAlias(offer(of: info).modifiers) }

    private static func asksForAlias(_ modifiers: NSEvent.ModifierFlags) -> Bool { modifiers.contains([.command, .option]) }

    static func operation(_ urls: [URL], into target: URL, info: NSDraggingInfo, copies: CopyProviders) -> NSDragOperation {
        if urls.isEmpty, promises(info, copies: copies) {
            return promisedOperation(into: target, info: info, copies: copies)
        }
        return FileDrop(urls, into: target, info: info, copies: copies).operation(using: DragFacts.of(info))
    }

    enum Action { case copy, move, alias }

    struct Transfer {
        let sources: [URL]
        let target: URL
        let action: Action
    }

    func prepare(using facts: DragFacts) async -> Transfer? {
        let operation = await decided(using: facts)
        guard !operation.isEmpty else { return nil }
        let sources = urls.count > 1 ? await Self.outermost(urls) : urls
        guard !Task.isCancelled else { return nil }
        return Transfer(sources: sources, target: target, action: Self.action(for: operation))
    }

    private static func action(for operation: NSDragOperation) -> Action {
        switch operation {
        case .move: .move
        case .link: .alias
        default: .copy
        }
    }

    /// Validate the whole drag, then transfer each selected tree once. A selected child must
    /// travel inside its parent even if the pasteboard lists the child first.
    @concurrent private static func outermost(_ urls: [URL]) async -> [URL] {
        FileOps.outermost(urls)
    }

    /// The pointer can use provisional paths. Committing a move must wait for the real paths
    /// and volumes of this drop alone. Resolving a path can reveal one further batch of reads.
    func decided(using facts: DragFacts) async -> NSDragOperation {
        for _ in 0..<Self.decisionPasses {
            guard !Task.isCancelled else { return [] }
            let (operation, unknown) = facts.answer { self.operation(using: $0) }
            if unknown.isEmpty { return operation }
            await facts.read(unknown)
        }
        return []
    }

    func operation(using disk: DragFacts) -> NSDragOperation {
        guard !urls.isEmpty else { return [] }
        let destination = disk.destination(target, for: urls)
        if destination == .insideSelection { return [] }
        if crossesProviderBoundary(using: disk) { return [] }
        let operation = transfer(using: disk)
        return operation == .move && destination == .currentFolder ? [] : operation
    }

    /// A link into a provider's private files would bypass its fetch and write rules.
    /// Resolve only the source parent so the link itself stays draggable.
    private func crossesProviderBoundary(using disk: DragFacts) -> Bool {
        if let folder = disk.redirectedFolder(target), ReadOnlyCopies.contains(folder, copies: copies) { return true }
        return urls.contains { url in
            guard let parent = disk.redirectedFolder(url.deletingLastPathComponent()) else { return false }
            return ReadOnlyCopies.contains(parent.appending(path: url.lastPathComponent), copies: copies)
        }
    }

    private func transfer(using disk: DragFacts) -> NSDragOperation {
        if copies.remoteCopies.contains(target) { return Self.asksForAlias(modifiers) ? [] : serverOperation() }
        if ReadOnlyCopies.contains(target, copies: copies) { return [] }
        guard disk.allowsChanges(in: target) else { return [] }
        if Self.asksForAlias(modifiers) { return alias }
        guard allowsMove, !urls.contains(where: { ReadOnlyCopies.contains($0, copies: copies) }) else { return copy }

        switch disk.location(of: urls, relativeTo: target) {
        case .sameVolume: return .move
        case .differentVolumes: return modifiers.contains(.command) ? .move : copy
        case .unavailable: return copy
        }
    }

    private var allowsMove: Bool { mask.contains(.move) && !modifiers.contains(.option) }

    private var alias: NSDragOperation {
        mask.isEmpty || urls.contains(where: { ReadOnlyCopies.contains($0, copies: copies) }) ? [] : .link
    }

    private var copy: NSDragOperation { mask.contains(.copy) || mask.contains(.generic) ? .copy : [] }

    /// A server can rename its own files. Uploads and transfers from another server keep the originals.
    private func serverOperation() -> NSDragOperation {
        let servers = copies.remoteCopies
        guard let id = servers.server(containing: target)?.server.id else { return [] }
        guard allowsMove, urls.allSatisfy({ servers.server(containing: $0)?.server.id == id }) else { return copy }
        return .move
    }
}

extension FileDrop {
    /// What dragging files out of a file view offers: within Strata a copy or a move, elsewhere an alias too.
    static func sourceOperations(local: Bool) -> NSDragOperation {
        local ? [.copy, .move, .generic] : [.copy, .move, .link, .generic]
    }

    /// Out of an archive opened as a folder, things are only copied: no move, no alias to a temporary copy, and no
    /// dropping on the Dock's Trash.
    static func sourceMask(_ mask: NSDragOperation, _ session: NSDraggingSession, copies: CopyProviders) -> NSDragOperation {
        sourceMask(mask, session.draggingPasteboard, copies: copies)
    }

    static func sourceMask(_ mask: NSDragOperation, _ pasteboard: NSPasteboard, copies: CopyProviders) -> NSDragOperation {
        let urls = urls(pasteboard, copies: copies)
        // A server's items can also move within that server (a rename there); out of it, they're copied.
        if !urls.isEmpty, urls.allSatisfy({ copies.remoteCopies.server(containing: $0) != nil }) {
            return mask.intersection([.copy, .move])
        }
        return urls.contains(where: { ReadOnlyCopies.contains($0, copies: copies) }) ? mask.intersection(.copy) : mask
    }

    static func localSourceMask(_ pasteboard: NSPasteboard, copies: CopyProviders) -> NSDragOperation {
        sourceMask(sourceOperations(local: true), pasteboard, copies: copies)
    }

    static func urls(_ info: NSDraggingInfo, copies: CopyProviders) -> [URL] {
        urls(info.draggingPasteboard, copies: copies)
    }

    /// Dragged files, and items of containers' files dragged within Strata.
    static func urls(_ pasteboard: NSPasteboard, copies: CopyProviders) -> [URL] {
        ((pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? [])
            + containerItems(pasteboard, copies: copies)
    }

    /// What can be dropped as files that exist.
    static let fileTypes: [NSPasteboard.PasteboardType] = [.fileURL, .strataContainerItem]

    /// What file views accept dropped on them: files, and files an app promises to write.
    static let types: [NSPasteboard.PasteboardType] = fileTypes + promiseTypes

    /// Whether `target` is one of `urls` or inside one of them while a drag moves, however either is spelled (`/tmp` is
    /// `/private/tmp`), from what `DragFacts` has read of the disk.
    static func isInside(_ urls: [URL], _ target: URL, during info: NSDraggingInfo) -> Bool {
        DragFacts.of(info).destination(target, for: urls) == .insideSelection
    }
}
