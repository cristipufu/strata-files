import AppKit

/// Files another app promises to write where they're dropped (BetterZip's archive contents, Mail's attachments, Photos):
/// they're received into a folder of Strata's own and then copied like any other dragged files, so a name clash asks
/// first and Undo and History see an ordinary copy.
extension FileDrop {
    static let promiseTypes: [NSPasteboard.PasteboardType] = NSFilePromiseReceiver.readableDraggedTypes.map { .init($0) }

    /// Whether the drag brings files only as promises: one that also names the files (Strata's own, Finder's) is
    /// dropped as those files.
    static func promises(_ info: NSDraggingInfo, copies: CopyProviders) -> Bool {
        promises(info.draggingPasteboard, copies: copies)
    }

    static func promises(_ pasteboard: NSPasteboard, copies: CopyProviders) -> Bool {
        pasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil) && urls(pasteboard, copies: copies).isEmpty
    }

    /// What dropping promised files on `target` does: they're copied, never moved, and not into what can't change.
    static func promisedOperation(into target: URL, mask: NSDragOperation, copies: CopyProviders) -> NSDragOperation {
        guard mask.contains(.copy) || mask.contains(.generic) else { return [] }
        guard !Trash.isTrash(target) else { return [] }
        let remoteCopies = copies.remoteCopies
        if remoteCopies.contains(target) {
            // An account lists buckets. Files can only be uploaded inside one.
            guard remoteCopies.server(containing: target) != nil, remoteCopies.account(at: target) == nil else { return [] }
            return .copy
        }
        return ReadOnlyCopies.contains(target, copies: copies) ? [] : .copy
    }

    /// `promisedOperation` while the drag moves, which also has the folder the files will be received into made, away
    /// from the main thread.
    static func promisedOperation(into target: URL, info: NSDraggingInfo, copies: CopyProviders) -> NSDragOperation {
        let operation = promisedOperation(into: target, offer: DragFacts.of(info).offer(for: info), copies: copies)
        if !operation.isEmpty { copies.promisedDrops.prepare(for: info.draggingSequenceNumber) }
        return operation
    }

    private static func promisedOperation(into target: URL, offer: FileDragOffer, copies: CopyProviders) -> NSDragOperation {
        guard !asksForAlias(offer.modifiers) else { return [] }
        return promisedOperation(into: target, mask: offer.operations(in: copies), copies: copies)
    }

    /// Takes the promised files of a drag, and hands `act` the files once they're all received. Nothing is received
    /// for a drag that names its files or when the target takes no copy, nor before the drag's folder is made: AppKit
    /// only lets files be received while the drop is taken, and the main thread doesn't make folders.
    static func dropPromised(_ info: NSDraggingInfo, into target: URL, copies: CopyProviders,
                             then act: @escaping @MainActor ([URL]) -> Void) -> Bool {
        guard promises(info, copies: copies),
              !promisedOperation(into: target, offer: DragFacts.of(info).offer(for: info), copies: copies).isEmpty,
              let folder = copies.promisedDrops.takeFolder(for: info.draggingSequenceNumber) else { return false }
        let receivers = (info as? PromisedDrag)?.promised
            ?? (info.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver]) ?? []
        guard !receivers.isEmpty else { return false }
        PromiseStaging.receive(receivers, into: folder, then: act)
        return true
    }
}

/// What writes a file that was promised.
protocol PromisedFileReceiving: AnyObject {
    var fileNames: [String] { get }
    func receivePromisedFiles(atDestination: URL, options: [AnyHashable: Any], operationQueue: OperationQueue,
                              reader: @escaping (URL, (any Error)?) -> Void)
}

extension NSFilePromiseReceiver: PromisedFileReceiving {}

/// A drag that says what it promises (a test's: files can only be received while a real drop is taken).
protocol PromisedDrag {
    var promised: [any PromisedFileReceiving] { get }
}

enum PromiseStaging {
    /// Asks each receiver to write what it promised into `folder` (to be called while the drop is taken), and calls `then`
    /// with the files, once, when each has been written or has failed. Whatever arrived is handed on; a drop that
    /// received nothing beeps.
    static func receive(_ receivers: [any PromisedFileReceiving], into folder: URL, then: @escaping @MainActor ([URL]) -> Void) {
        let arrivals = Arrivals(then: then)
        let queue = OperationQueue()
        let inside = folder.lexicallyStandardized.path
        var expected = 0
        for receiver in receivers {
            // A legacy receiver can deliver multiple callbacks, including failures, for one pasteboard item.
            receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { @Sendable url, error in
                let landed = error == nil && url.isFileURL && url.deletingLastPathComponent().lexicallyStandardized.path == inside
                Task { @MainActor in arrivals.add(landed ? url : nil) }
            }
            // AppKit doesn't expose the names until the promise has been requested.
            expected += max(receiver.fileNames.count, 1)
        }
        arrivals.finishRegistration(expecting: expected)
    }

    /// Callback order is independent of registration order. Only the main actor owns the batch
    /// and releases its action once, after registration and the last callback have both finished.
    private final class Arrivals {
        private var files: [URL] = []
        private var failures = 0
        private var expected: Int?
        private var then: (@MainActor ([URL]) -> Void)?

        init(then: @escaping @MainActor ([URL]) -> Void) { self.then = then }

        func finishRegistration(expecting count: Int) {
            expected = count
            finishIfReady()
        }

        func add(_ file: URL?) {
            guard then != nil else { return }
            if let file { files.append(file) } else { failures += 1 }
            finishIfReady()
        }

        private func finishIfReady() {
            guard let expected, files.count + failures >= expected, let then else { return }
            self.then = nil
            if failures > 0 { Sounds.beep() }
            guard !files.isEmpty else { return }
            Task { [files] in then(await Self.ordered(files)) }
        }

        @concurrent private static func ordered(_ files: [URL]) async -> [URL] {
            files.sorted { $0.path < $1.path }
        }
    }
}
