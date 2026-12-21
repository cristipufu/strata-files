import AppKit

/// A menu keeps exactly the eligible items present when it opened. A later selection or provider update can't add one.
struct CloudMenuSelection {
    let origin: BrowserViewController.SelectionTarget
    let targets: [CloudAction.Target]
}

extension BrowserViewController {
    @objc func downloadNow(_ sender: Any?) { performCloudAction(.download, sender: sender) }
    @objc func removeDownload(_ sender: Any?) { performCloudAction(.removeDownload, sender: sender) }

    func cloudTargets(_ action: CloudAction, in entries: [FileEntry]) -> [CloudAction.Target] {
        entries.compactMap { action.target($0, status: services.cloud.status(for: $0.url)) }
    }

    private func performCloudAction(_ action: CloudAction, sender: Any?) {
        guard let selection = (sender as? NSMenuItem)?.representedObject as? CloudMenuSelection,
              selection.origin.matches(self), let window = viewIfLoaded?.window else { return }
        cloudCommands.start(action, targets: selection.targets) { [weak self, weak window] failures in
            guard let window, self?.viewIfLoaded?.window === window, window.isVisible else { return }
            FileAlerts.report(failures, action == .download ? .download : .removeDownload, in: window)
        }
    }
}

/// A pane owns its pending requests. Once a provider accepts an item, only the provider owns that transfer.
@MainActor final class CloudCommands {
    typealias Perform = @Sendable (CloudAction, [CloudAction.Target], URL) async -> [CloudAction.Failure]
    private let cloud: CloudStore
    private let home: URL
    private let perform: Perform
    private var requests: [UUID: Task<Void, Never>] = [:]

    init(cloud: CloudStore, home: URL,
         perform: @escaping Perform = { action, targets, home in await action.perform(targets, home: home) }) {
        self.cloud = cloud
        self.home = home
        self.perform = perform
    }

    isolated deinit { cancel() }

    func cancel() {
        let pending = requests.values
        requests.removeAll()
        for request in pending { request.cancel() }
    }

    @discardableResult
    func start(_ action: CloudAction, targets: [CloudAction.Target], report: @escaping ([CloudAction.Failure]) -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { [weak self, perform, home] in
            defer { self?.requests[id] = nil }
            guard !Task.isCancelled, !targets.isEmpty else { return }
            let failures = await perform(action, targets, home)
            guard !Task.isCancelled, let self else { return }
            let urls = targets.map(\.url)
            cloud.refresh(Set(urls.map { $0.deletingLastPathComponent() } + urls))
            if !Task.isCancelled, !failures.isEmpty { report(failures) }
        }
        requests[id] = task
        return task
    }
}
