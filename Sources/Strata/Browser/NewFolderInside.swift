import AppKit
import StrataTheme

/// The pane owns one check, name sheet and creation. A late reply cannot approve another request.
@MainActor final class NewFolderInside {
    typealias Choose = @Sendable (URL) async throws -> ChosenFile

    static func destination(in selection: [FileEntry]) -> URL? {
        guard selection.count == 1, let folder = selection.first, folder.isFolder, !folder.isSymlink, !folder.isAlias,
              !Trash.isInTrash(folder.url), !Trash.isTrash(folder.url) else { return nil }
        return folder.url
    }

    private final class Request {
        let selection: PaneSelectionDecision
        weak var window: NSWindow?
        weak var sheet: NSWindow?
        var folder: ChosenFile?
        var task: Task<Void, Never>?

        init(_ selection: PaneSelectionDecision, in window: NSWindow) {
            self.selection = selection
            self.window = window
        }
    }

    private weak var context: (any LocalFileCommandContext)?
    private let files: FileCommands
    private var pending: Request?

    init(context: any LocalFileCommandContext, files: FileCommands) {
        self.context = context
        self.files = files
    }

    isolated deinit { cancel() }

    func cancel() {
        guard let request = pending else { return }
        pending = nil
        request.task?.cancel()
        if let sheet = request.sheet, let window = request.window, sheet.sheetParent === window {
            window.endSheet(sheet, returnCode: .cancel)
        }
    }

    func begin(in url: URL, present: @escaping BrowserWindows.Sheet, choose: @escaping Choose = ChosenFile.chooseDirectory) {
        guard let context, let window = context.commandWindow, context.selectedURLs == [url],
              !ReadOnlyCopies.contains(url, copies: files.copies) else { return }
        let request = Request(context.currentSelectionDecision(), in: window)
        cancel()
        guard pending == nil, window.attachedSheet == nil, request.selection.isCurrent() else { return }
        pending = request
        let task = Task { [weak self, weak request] in
            do {
                let folder = try await choose(url)
                try Task.checkCancellation()
                guard let self, let request else { return }
                ask(for: folder, request: request, present: present)
            } catch {
                if let request { self?.finish(request, error: error) }
            }
        }
        request.task = task
        context.commandWork = task
    }

    private func currentWindow(for request: Request) -> NSWindow? {
        guard pending === request, let window = request.window, context?.commandWindow === window,
              FileAlerts.canStillAsk(in: window), request.selection.isCurrent() else { return nil }
        return window
    }

    private func ask(for folder: ChosenFile, request: Request, present: @escaping BrowserWindows.Sheet) {
        guard let window = currentWindow(for: request), window.attachedSheet == nil else {
            if pending === request { cancel() }
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "New Folder Inside “\(folder.url.lastPathComponent)”", comment: "Alert title: the selected folder's name")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = String(localized: "untitled folder", comment: "Name of a new folder, as Finder names it")
        ThemeStyle.bind(field, to: .preview)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Create", comment: "Button: make the new folder"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        request.folder = folder
        request.sheet = alert.window
        present(alert, window) { [weak self, weak request] response in
            guard let self, let request else { return }
            answer(request, name: response == .alertFirstButtonReturn ? field.stringValue : nil, present: present)
        }
    }

    private func answer(_ request: Request, name: String?, present: BrowserWindows.Sheet) {
        guard pending === request, let folder = request.folder else { return }
        request.folder = nil
        request.sheet = nil
        guard let name, let window = currentWindow(for: request), let context,
              let name = BrowserRename.newName(name, refuse: { present($0, window) { _ in } }) else {
            if pending === request { cancel() }
            return
        }
        let undo = context.undoManager
        let task = Task { [weak self, weak request, files] in
            do {
                try Task.checkCancellation()
                _ = try await files.newFolder(named: name, inside: folder, undo: undo)
                if let request { self?.finish(request) }
            } catch {
                if let request { self?.finish(request, error: error) }
            }
        }
        request.task = task
        context.commandWork = task
    }

    private func finish(_ request: Request, error: Error? = nil) {
        guard pending === request else { return }
        let current = currentWindow(for: request) != nil
        pending = nil
        guard current, !Task.isCancelled else { return }
        if let error { context?.presentFileError(error) }
        else { context?.refresh() }
    }
}
