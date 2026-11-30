import AppKit
import StrataModel

/// One editor owns its folder chooser and export. A committed copy always receives its original window's Undo and History.
final class PreviewEditSave {
    typealias Render = @Sendable () async throws -> Data
    private let files: FileCommands
    private let windows: BrowserWindows
    private weak var undo: UndoManager?
    private let suggestedFolder: URL?
    private let isCurrent: () -> Bool
    private var cancelChooser: (() -> Void)?
    private var request: UUID?
    private(set) var task: Task<Void, Never>?

    init(files: FileCommands, windows: BrowserWindows, undo: UndoManager?, suggestedFolder: URL?, isCurrent: @escaping () -> Bool) {
        self.files = files
        self.windows = windows
        self.undo = undo
        self.suggestedFolder = suggestedFolder
        self.isCurrent = isCurrent
    }

    isolated deinit { cancel() }

    func choose(in window: NSWindow, source: FileReadSource, extension fileExtension: String, render: @escaping Render,
                completion: @escaping (Result<URL?, Error>) -> Void) {
        guard request == nil else { return }
        guard isCurrent() else { completion(.failure(POSIXError(.ESTALE))); return }
        let id = UUID()
        request = id
        let cancel = windows.chooseExportFolder(window, suggestedFolder) { [weak self] directory in
            guard let self, request == id, task == nil else { return }
            cancelChooser = nil
            guard let directory, isCurrent() else { request = nil; completion(.success(nil)); return }
            let files = files, undo = undo
            task = Task { [weak self] in
                let result: Result<URL?, Error>
                do {
                    let destination = try await Self.destination(directory, source: source, extension: fileExtension, copies: files.copies)
                    try Task.checkCancellation()
                    let bytes = try await render()
                    try Task.checkCancellation()
                    guard self?.isCurrent() == true else { throw CancellationError() }
                    let receipt = try await destination.publish(from: source) { output in
                        var offset = 0
                        while offset < bytes.count {
                            try Task.checkCancellation()
                            let end = offset + min(bytes.count - offset, 1 << 20)
                            try output.write(contentsOf: bytes[offset..<end])
                            offset = end
                        }
                    }
                    await FileOps.recordExport(receipt.url, identity: receipt.identity, undo: undo, copies: files.copies, history: files.history)
                    result = .success(receipt.url)
                } catch { result = .failure(error) }
                guard let self, request == id else { return }
                request = nil
                task = nil
                completion(result)
            }
        }
        if request == id, task == nil { cancelChooser = cancel }
    }

    @concurrent private static func destination(_ directory: URL, source: FileReadSource, extension fileExtension: String,
                                               copies: CopyProviders) async throws -> PreviewExportDestination {
        try PreviewExportDestination(folder: directory, name: source.chosen.url.lastPathComponent, extension: fileExtension, copies: copies)
    }

    func cancel() {
        request = nil
        let cancel = cancelChooser
        cancelChooser = nil
        task?.cancel()
        task = nil
        cancel?()
    }
}
