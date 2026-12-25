import AppKit
import Synchronization
import UniformTypeIdentifiers
@testable import Strata

/// A drag of files a test makes, for the native drop delegates without posting a drag: a private pasteboard, the
/// operations its source offers, and its modifiers, so nothing depends on the keyboard of the Mac the tests
/// run on. Held keys narrow the offer as AppKit does (measured on macOS 27.3). Each is a drag of its own (`DragFacts` keeps what one drag has read). No drag images. Promised files are
/// the app dragging them (`init(promising:)`): written when received, as BetterZip does.
final class FileDrag: NSObject, NSDraggingInfo, DragKeys, PromisedDrag {
    private static let drags = Mutex(0)

    let draggingPasteboard = NSPasteboard.withUniqueName()
    /// nil when the source says it itself.
    private let offered: NSDragOperation?
    var draggingSourceOperationMask: NSDragOperation {
        let offered = offered ?? (draggingSource as? any FileDragSource)?.permissions(for: draggingPasteboard).mask ?? []
        let narrowing: [(NSEvent.ModifierFlags, NSDragOperation)] = [
            (.command, .generic), (.option, .copy), ([.command, .option], [.copy, .generic]), (.control, .link)]
        let keys = dragModifiers.intersection([.command, .option, .control])
        guard !keys.isEmpty else { return offered }
        return offered.intersection(narrowing.first { $0.0 == keys }?.1 ?? [])
    }
    var dragModifiers: NSEvent.ModifierFlags
    var isButtonDown = true
    let draggingSequenceNumber: Int
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint = .zero
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any?
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(_ urls: [URL], offering mask: NSDragOperation? = .copy, modifiers: NSEvent.ModifierFlags = []) {
        offered = mask
        dragModifiers = modifiers
        draggingSequenceNumber = Self.drags.withLock { count in
            count += 1
            return 1_000_000 + count
        }
        super.init()
        draggingPasteboard.writeObjects(urls as [NSURL])
    }

    /// A drag out of one of Strata's own views.
    convenience init(_ urls: [URL], from source: any FileDragSource, modifiers: NSEvent.ModifierFlags = []) {
        self.init(urls, offering: nil, modifiers: modifiers)
        draggingSource = source
    }

    convenience init(_ url: URL) {
        self.init([url])
    }

    isolated deinit { draggingPasteboard.releaseGlobally() }

    private var sources: [PromisedFileSource] = []
    var promised: [any PromisedFileReceiving] { sources }

    /// A drag of files that don't exist yet: each name is written with its text when the drop receives it, and `failing`
    /// names the ones the source fails to write.
    convenience init(promising files: [String: String], failing: Set<String> = [], offering mask: NSDragOperation = .copy) {
        self.init([], offering: mask)
        sources = files.keys.sorted().map { PromisedFileSource(name: $0, text: files[$0] ?? "", fails: failing.contains($0)) }
        draggingPasteboard.writeObjects(sources.map(\.provider))
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

/// A Strata view that offers `mask` for whatever is dragged out of it.
final class OfferingSource: FileDragSource {
    private let mask: NSDragOperation

    init(_ mask: NSDragOperation) { self.mask = mask }

    func permissions(for pasteboard: NSPasteboard) -> FileDragPermissions { FileDragPermissions(mask) }
}

/// What an app that drags files it hasn't written yet does: names the file, and writes it where the drop says. Receiving
/// is what a drop does, which AppKit allows only inside a real one: here it's the source writing the file itself.
final class PromisedFileSource: NSObject, NSFilePromiseProviderDelegate, PromisedFileReceiving {
    var fileNames: [String] { [name] }

    func receivePromisedFiles(atDestination destination: URL, options: [AnyHashable: Any], operationQueue: OperationQueue,
                              reader: @escaping (URL, (any Error)?) -> Void) {
        let file = destination.appending(path: name), text = text, fails = fails
        nonisolated(unsafe) let reader = reader
        operationQueue.addOperation {
            if fails { return reader(file, CocoaError(.fileWriteUnknown)) }
            reader(file, Result { try Data(text.utf8).write(to: file) }.failure)
        }
    }

    let name: String
    let text: String
    let fails: Bool
    let provider: NSFilePromiseProvider

    init(name: String, text: String, fails: Bool = false) {
        self.name = name
        self.text = text
        self.fails = fails
        provider = NSFilePromiseProvider()
        super.init()
        provider.fileType = UTType.plainText.identifier
        provider.delegate = self
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { name }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        if fails { return completionHandler(CocoaError(.fileWriteUnknown)) }
        completionHandler(Result { try Data(text.utf8).write(to: url) }.failure)
    }
}

private extension Result {
    nonisolated var failure: Failure? {
        if case .failure(let error) = self { error } else { nil }
    }
}
