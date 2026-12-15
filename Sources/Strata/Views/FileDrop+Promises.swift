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
        let remoteCopies = copies.remoteCopies
        // Strata's Servers folder, or what a removed server left: nothing goes there.
        if remoteCopies.contains(target) { return remoteCopies.server(containing: target) == nil ? [] : .copy }
        return ReadOnlyCopies.contains(target, copies: copies) ? [] : .copy
    }

    /// `promisedOperation` while the drag moves, which also has the folder the files will be received into made, away
    /// from the main thread.
    static func promisedOperation(into target: URL, info: NSDraggingInfo, copies: CopyProviders) -> NSDragOperation {
        let operation = promisedOperation(into: target, mask: info.draggingSourceOperationMask, copies: copies)
        if !operation.isEmpty { PromiseStaging.prepare(for: info.draggingSequenceNumber, in: PromiseStaging.folder) }
        return operation
    }

    /// Takes the promised files of a drag, and hands `act` the files once they're all received. Nothing is received
    /// for a drag that names its files or when the target takes no copy, nor before the drag's folder is made: AppKit
    /// only lets files be received while the drop is taken, and the main thread doesn't make folders.
    static func dropPromised(_ info: NSDraggingInfo, into target: URL, copies: CopyProviders,
                             then act: @escaping @MainActor ([URL]) -> Void) -> Bool {
        guard promises(info, copies: copies),
              !promisedOperation(into: target, mask: info.draggingSourceOperationMask, copies: copies).isEmpty,
              let folder = PromiseStaging.readyFolder(for: info.draggingSequenceNumber) else { return false }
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

/// Where promised files are written before they're copied to where they were dropped. Each drag gets a folder of its
/// own, which stays until the copy no longer needs it: a paused or retried copy reads from it.
enum PromiseStaging {
    static let folder = FileManager.default.temporaryDirectory.appending(path: "Strata Dropped Files", directoryHint: .isDirectory)
    nonisolated static let lifetime: TimeInterval = 24 * 3600

    private final class Preparation {
        let sequence: Int
        let folder: URL
        var ready = false

        init(sequence: Int, folder: URL) {
            self.sequence = sequence
            self.folder = folder
        }
    }

    /// One drag moves at a time; a few more are kept so a test's drags don't take each other's place.
    private static var preparations: [Preparation] = []

    /// Starts making the folder the drag `sequence` is received into, once.
    static func prepare(for sequence: Int, in root: URL) {
        guard !preparations.contains(where: { $0.sequence == sequence }) else { return }
        let preparation = Preparation(sequence: sequence, folder: root.appending(path: UUID().uuidString, directoryHint: .isDirectory))
        preparations = Array((preparations + [preparation]).suffix(8))
        Task {
            preparation.ready = await make(preparation.folder, under: root)
        }
    }

    /// The folder of drag `sequence`, once it exists.
    static func readyFolder(for sequence: Int) -> URL? {
        preparations.first { $0.sequence == sequence && $0.ready }?.folder
    }

    @concurrent
    private static func make(_ folder: URL, under root: URL) async -> Bool {
        sweep(root, olderThan: lifetime)
        return (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil
    }

    /// Asks each receiver to write what it promised into `folder` (to be called while the drop is taken), and calls `then`
    /// with the files, once, when each has been written or has failed. Whatever arrived is handed on; a drop that
    /// received nothing beeps.
    static func receive(_ receivers: [any PromisedFileReceiving], into folder: URL, then: @escaping @MainActor ([URL]) -> Void) {
        let arrivals = Arrivals(expected: receivers.reduce(0) { $0 + max($1.fileNames.count, 1) })
        arrivals.finish = { @Sendable received in
            Task { @MainActor in
                if received.failures > 0 { Sounds.beep() }
                if !received.files.isEmpty { then(received.files) }
            }
        }
        let queue = OperationQueue()
        let inside = folder.lexicallyStandardized
        for receiver in receivers {
            // The URL comes from the source's file name: only what landed directly in the folder is taken.
            receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { @Sendable url, error in
                let landed = error == nil && url.deletingLastPathComponent().lexicallyStandardized == inside
                arrivals.add(landed ? url : nil)
            }
        }
    }

    /// Removes the drops' folders nothing needs any more: Strata's own, named by a UUID, and not a link (which isn't
    /// a directory to `isDirectory`, whatever it points at).
    nonisolated static func sweep(_ root: URL, olderThan lifetime: TimeInterval, now: Date = Date()) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey]
        let found = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)) ?? []
        for candidate in found where UUID(uuidString: candidate.lastPathComponent) != nil {
            guard let values = try? candidate.resourceValues(forKeys: Set(keys)), values.isDirectory == true,
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) > lifetime else { continue }
            try? FileManager.default.removeItem(at: candidate)
        }
    }

    /// What has been received so far; the receivers call back on one queue, but nothing says only one at a time.
    private nonisolated final class Arrivals: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [URL] = []
        private var failures = 0
        private var remaining: Int
        private var finished = false
        var finish: @Sendable ((files: [URL], failures: Int)) -> Void = { _ in }

        init(expected: Int) { remaining = expected }

        func add(_ file: URL?) {
            lock.lock()
            if let file { files.append(file) } else { failures += 1 }
            remaining -= 1
            let done = remaining <= 0 && !finished ? (files: files.sorted { $0.path < $1.path }, failures: failures) : nil
            if done != nil { finished = true }
            lock.unlock()
            if let done { finish(done) }
        }
    }
}
