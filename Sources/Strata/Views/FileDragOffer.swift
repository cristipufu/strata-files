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
    let serverRoot: FilePathKey?

    init(_ mask: NSDragOperation) {
        self.mask = mask
        serverRoot = nil
    }

    init(_ pasteboard: NSPasteboard, copies: CopyProviders) {
        let urls = FileDrop.urls(pasteboard, copies: copies)
        guard !urls.isEmpty else { self.init([]); return }
        self.init(urls, copies: copies)
    }

    init(_ urls: [URL], allowing operations: NSDragOperation = FileDrop.sourceOperations(local: true), copies: CopyProviders) {
        if !urls.isEmpty, urls.allSatisfy({ copies.remoteCopies.server(containing: $0) != nil }) {
            mask = operations.intersection([.copy, .move])
            serverRoot = copies.remoteCopies.root.fileViewKey
        } else {
            let restricted = urls.contains { ReadOnlyCopies.contains($0, copies: copies) }
            mask = restricted ? operations.intersection(.copy) : operations
            serverRoot = nil
        }
    }
}

/// Only values survive an AppKit callback. Neither the pasteboard nor the view or its
/// providers are retained while a disk answers.
struct FileDragOffer {
    private let mask: NSDragOperation
    private let serverRoot: FilePathKey?
    let modifiers: NSEvent.ModifierFlags

    init(_ info: NSDraggingInfo) {
        let keys = (info as? DragKeys)?.dragModifiers ?? NSEvent.modifierFlags
        modifiers = keys
        let native = info.draggingSourceOperationMask
        let command = keys.intersection([.command, .option, .control]) == .command
        guard keys.contains(.command) || native.contains(.move),
              let source = info.draggingSource as? any FileDragSource else {
            mask = command ? native.subtracting(.move) : native
            serverRoot = nil
            return
        }
        let allowed = source.permissions(for: info.draggingPasteboard)
        mask = command ? allowed.mask : native.intersection(allowed.mask)
        serverRoot = allowed.serverRoot
    }

    func operations(in copies: CopyProviders) -> NSDragOperation {
        if let serverRoot, serverRoot != copies.remoteCopies.root.fileViewKey { return mask.intersection(.copy) }
        return mask
    }
}
