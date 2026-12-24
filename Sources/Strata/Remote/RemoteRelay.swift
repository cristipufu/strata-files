import Foundation

nonisolated protocol RemoteRelaySource: RemoteBackend {
    func send(_ path: String, through pipe: RemoteRelayPipe, stop: StopFlag) async throws
}

nonisolated protocol RemoteRelayDestination: RemoteBackend {
    func receive(_ path: String, through pipe: RemoteRelayPipe, mayReplace: Bool, stop: StopFlag,
                 progress: @escaping @Sendable (Int64) -> Void) async throws
}

/// A server copy uses its live listing. Links and unknown types cannot redirect either end of the transfer.
nonisolated struct RemoteRelay {
    let source: any RemoteRelaySource
    let destination: any RemoteRelayDestination
    let stop: StopFlag
    let validate: @Sendable () async throws -> Void
    let progress: @Sendable (Int64) -> Void

    private struct Item {
        let from: String
        let to: String
        let entry: ListedEntry
    }

    private func scan(_ sourcePath: String, to destinationPath: String) async throws -> [Item] {
        let name = RemotePath.name(sourcePath)
        guard sourcePath != "/", ContainerCopies.isSafeName(name),
              let first = try await source.list(RemotePath.parent(sourcePath)).first(where: { $0.name.utf8.elementsEqual(name.utf8) }) else { throw POSIXError(.ENOENT) }
        let root = Item(from: sourcePath, to: destinationPath, entry: first)
        var pending = [(root, 0)], items: [Item] = []
        let maximumItems = 100_000
        while let (item, depth) = pending.popLast() {
            try await check()
            items.append(item)
            switch item.entry.kind {
            case .file: continue
            case .directory:
                guard depth < 512, try await source.kind(of: item.from) == .folder else { throw POSIXError(.ESTALE) }
                let children = try await source.list(item.from)
                guard children.count <= maximumItems - items.count - pending.count else { throw CocoaError(.fileReadTooLarge) }
                var names = Set<String>()
                for child in children {
                    guard ContainerCopies.isSafeName(child.name), names.insert(child.name).inserted else { throw POSIXError(.EINVAL) }
                    pending.append((Item(from: RemotePath.join(item.from, child.name), to: RemotePath.join(item.to, child.name), entry: child), depth + 1))
                }
            default: throw POSIXError(.ENOTSUP)
            }
        }
        return items
    }

    private func check() async throws {
        try Task.checkCancellation()
        guard !stop.isSet else { throw CancellationError() }
        try await validate()
    }

    func copy(_ sourcePath: String, to destinationPath: String, replacing: Bool, bytes: Counter) async throws {
        let items = try await scan(sourcePath, to: destinationPath)
        for item in items {
            try await check()
            if item.entry.kind == .directory {
                guard try await source.kind(of: item.from) == .folder else { throw POSIXError(.ESTALE) }
                switch try await destination.kind(of: item.to) {
                case nil: try await destination.makeFolder(item.to)
                case .folder where replacing: break
                default: throw RemoteError.exists(item.entry.name)
                }
                continue
            }
            guard try await source.kind(of: item.from) == .file else { throw POSIXError(.ESTALE) }
            let pipe = try RemoteRelayPipe(size: item.entry.size)
            let before = bytes.value
            try await pipe.transfer {
                try await source.send(item.from, through: pipe, stop: stop)
            } receive: {
                try await destination.receive(item.to, through: pipe, mayReplace: replacing, stop: stop) { progress(before.saturatingAdd($0)) }
            }
            bytes.add(item.entry.size)
            progress(bytes.value)
        }
    }
}
