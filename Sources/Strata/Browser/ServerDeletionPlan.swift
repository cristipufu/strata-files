import Foundation

/// The confirmation names one server. Every selected item must be removable on that server.
nonisolated struct ServerDeletionPlan: Sendable {
    let server: RemoteServer
    let items: RemoteChangeScope.Items

    init?(_ selection: [URL], on server: RemoteServer, copies: RemoteCopyStore) {
        guard !Task.isCancelled else { return nil }
        let targets = FileOps.outermost(selection)
        guard !targets.isEmpty else { return nil }
        for url in targets {
            guard !Task.isCancelled, let (owner, top) = copies.server(containing: url),
                  owner == server,
                  FilePathKey(url) != FilePathKey(top),
                  !server.browsesBuckets || FilePathKey(url.deletingLastPathComponent()) != FilePathKey(top) else { return nil }
        }
        self.server = server
        items = RemoteChangeScope.Items(targets)
    }

    @concurrent static func batch(_ selection: [URL], on server: RemoteServer, copies: RemoteCopyStore) async -> Self? {
        Self(selection, on: server, copies: copies)
    }
}
