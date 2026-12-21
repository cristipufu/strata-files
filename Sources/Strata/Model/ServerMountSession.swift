import Foundation
import StrataSupport

/// NetFS still owns mounting and its login dialogs. Supplying the mount operation lets headless sheets exercise
/// cancellation without contacting a server or presenting authentication UI.
nonisolated package struct ServerMounter: Sendable {
    package typealias Result = Swift.Result<URL, ServerConnection.Problem>?
    package enum ExistingMount: Sendable {
        case verify(URL)
        case search
    }

    package struct Mounted: Sendable {
        package let folder: URL
        package let address: ShareAddress
        /// A workspace can reuse pending folder reads only when it didn't have to mount the share.
        package let reused: Bool
    }

    package typealias Outcome = Swift.Result<Mounted, ServerConnection.Problem>?
    private let mount: @Sendable (URL, ServerConnection.Request) async -> Result
    private let remountAddress: @Sendable (URL) async -> URL?
    private let findMounted: @Sendable (URL) async -> URL?

    package init(remountAddress: @escaping @Sendable (URL) async -> URL? = { _ in nil },
                 findMounted: @escaping @Sendable (URL) async -> URL? = { _ in nil },
                 mount: @escaping @Sendable (URL, ServerConnection.Request) async -> Result) {
        self.mount = mount
        self.remountAddress = remountAddress
        self.findMounted = findMounted
    }

    package static let unavailable = ServerMounter { _, _ in nil }
    package static let live = ServerMounter(remountAddress: { folder in
        await OwnThread.runUnlessCancelled { ServerConnection.remountAddress(of: folder) } ?? nil
    }, findMounted: ServerConnection.mounted, mount: { await ServerConnection.mount($0, request: $1) })

    /// A sidebar snapshot only suggests a mount point. Workspaces may be opening before a
    /// snapshot exists, so they search the mounted volumes by the same exact share identity.
    private func existingVolume(_ choice: ExistingMount, for address: ShareAddress) async -> URL? {
        switch choice {
        case .search:
            return await findMounted(address.url)
        case .verify(let candidate):
            guard Self.isPossibleMountPoint(candidate) else { return nil }
            let current = await remountAddress(candidate)
            if current.flatMap(ShareAddress.init)?.key == address.key { return candidate }
            return nil
        }
    }

    private static func isPossibleMountPoint(_ folder: URL) -> Bool {
        folder.isFileURL && !FilePathKey(folder).isRoot
    }

    package func open(_ url: URL, reusing existing: ExistingMount? = nil) async -> Outcome {
        guard let address = ShareAddress(url) else {
            return .failure(.init(message: String(localized: "That isn’t a server address.")))
        }
        if let existing {
            let found = await existingVolume(existing, for: address)
            guard !Task.isCancelled else { return nil }
            if let found, Self.isPossibleMountPoint(found) {
                return .success(Mounted(folder: found, address: address, reused: true))
            }
        }
        let request = ServerConnection.Request()
        let result = await withTaskCancellationHandler {
            await mount(url, request)
        } onCancel: {
            Task { @MainActor in request.cancel() }
        }
        guard !Task.isCancelled, let result else { return nil }
        switch result {
        case .failure(let problem): return .failure(problem)
        case .success(let folder):
            guard Self.isPossibleMountPoint(folder) else { return ServerConnection.problem(EIO).map { .failure($0) } }
            var selected = address
            if address.asksForShare, let source = await remountAddress(folder), let actual = ShareAddress(source) {
                selected = address.resolvingSelection(actual)
            }
            return Task.isCancelled ? nil : .success(Mounted(folder: folder, address: selected, reused: false))
        }
    }
}

/// A sheet owns one mount at a time. Cancelling or replacing it detaches the old result before asking NetFS to stop;
/// a late success, failure or cancellation cannot update a newer attempt's controls or recent addresses.
@MainActor package final class ServerMountSession {
    private let mounter: ServerMounter
    private var request: UUID?
    package private(set) var task: Task<Void, Never>?
    package var isConnecting: Bool { request != nil }

    package init(mounter: ServerMounter) { self.mounter = mounter }

    isolated deinit { cancel() }

    @discardableResult
    package func connect(_ url: URL, receive: @escaping (ServerMounter.Outcome) -> Void) -> Task<Void, Never> {
        cancel()
        let request = UUID(), mounter = mounter
        self.request = request
        let work = Task { [weak self] in
            let result = await mounter.open(url)
            guard let self, self.request == request else { return }
            self.request = nil
            task = nil
            if !Task.isCancelled { receive(result) }
        }
        task = work
        return work
    }

    package func cancel() {
        let task = task
        request = nil
        self.task = nil
        // The task's cancellation handler owns the NetFS cancel call, including cancellation before it starts.
        task?.cancel()
    }
}
