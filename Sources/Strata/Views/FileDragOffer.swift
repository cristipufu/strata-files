import AppKit

/// A headless drag supplies its own modifiers so tests never observe the user's keyboard.
protocol DragKeys {
    var dragModifiers: NSEvent.ModifierFlags { get }
    var isButtonDown: Bool { get }
}

/// A Strata source can report the operations AppKit filtered out while Command was down.
protocol FileDragSource: AnyObject {
    func permissions(for pasteboard: NSPasteboard) -> FileDragPermissions
}

protocol FileViewDragSource: FileDragSource {
    var copies: CopyProviders { get }
}

extension FileViewDragSource {
    func permissions(for pasteboard: NSPasteboard) -> FileDragPermissions {
        FileDragPermissions(pasteboard, copies: copies)
    }
}

/// A server move is a rename within that server. A different window must never
/// interpret that permission as a local move of the cached file.
struct FileDragPermissions {
    let mask: NSDragOperation
    let serverOwner: UUID?

    init(_ mask: NSDragOperation) {
        self.mask = mask
        serverOwner = nil
    }

    init(_ pasteboard: NSPasteboard, copies: CopyProviders) {
        let urls = FileDrop.urls(pasteboard, copies: copies)
        guard !urls.isEmpty else { self.init([]); return }
        self.init(urls, copies: copies)
    }

    init(_ urls: [URL], allowing operations: NSDragOperation = FileDrop.sourceOperations(local: true), copies: CopyProviders) {
        if !urls.isEmpty, urls.allSatisfy({ copies.remoteCopies.server(containing: $0) != nil }) {
            mask = operations.intersection([.copy, .move])
            serverOwner = copies.remoteCopies.ownerID
        } else {
            let restricted = urls.contains { ReadOnlyCopies.contains($0, copies: copies) }
            mask = restricted ? operations.intersection(.copy) : operations
            serverOwner = nil
        }
    }
}

/// Only values survive an AppKit callback. Neither the pasteboard nor the view or its
/// providers are retained while a disk answers.
struct FileDragOffer {
    private let mask: NSDragOperation
    private let serverOwner: UUID?
    let modifiers: NSEvent.ModifierFlags

    init(_ info: NSDraggingInfo) {
        let keys = (info as? DragKeys)?.dragModifiers ?? NSEvent.modifierFlags
        modifiers = keys
        let native = info.draggingSourceOperationMask
        let command = keys.intersection([.command, .option, .control]) == .command
        guard keys.contains(.command) || native.contains(.move),
              let source = info.draggingSource as? any FileDragSource else {
            mask = command ? native.subtracting(.move) : native
            serverOwner = nil
            return
        }
        let allowed = source.permissions(for: info.draggingPasteboard)
        mask = command ? allowed.mask : native.intersection(allowed.mask)
        serverOwner = allowed.serverOwner
    }

    func operations(in copies: CopyProviders) -> NSDragOperation {
        if let serverOwner, serverOwner != copies.remoteCopies.ownerID { return mask.intersection(.copy) }
        return mask
    }
}
