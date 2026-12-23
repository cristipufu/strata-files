import Foundation

/// Changes on a WebDAV server. `MOVE` with `Overwrite: T` deletes whatever is at its destination, a whole folder
/// included, so every move here says `Overwrite: F` and a replacement moves the old file aside first.
nonisolated extension WebDAVBackend: RemotePublisher {
    /// Copying or deleting a large folder can keep a server busy long before it answers.
    private static let changeTimeout: TimeInterval = 300

    func makeFolder(_ path: String) async throws {
        try Self.requireChangeable(path)
        // Some servers (rclone) answer that they made a folder that was already there.
        guard try await item(path) == nil else { throw RemoteError.exists(RemotePath.name(path)) }
        try await change("MKCOL", url(path, folder: true))
    }

    func rename(_ path: String, to newPath: String) async throws {
        try Self.requireChangeable(path)
        try Self.requireChangeable(newPath)
        guard try !Self.components(newPath).starts(with: Self.components(path)) else { throw POSIXError(.EINVAL) }
        guard let source = try await item(path) else { throw POSIXError(.ENOENT) }
        guard try await item(newPath) == nil else { throw RemoteError.exists(RemotePath.name(newPath)) }
        try Task.checkCancellation()
        try await move(path, to: newPath, folder: source.isCollection)
    }

    /// One request: the server removes a folder with everything in it, into its own trash if it has one.
    func remove(_ path: String, progress: RemoteChangeProgress) async throws {
        try Self.requireChangeable(path)
        try progress.checkCancellation()
        guard let item = try await item(path) else { throw POSIXError(.ENOENT) }
        progress.changing(count: 1)
        try progress.checkCancellation()
        // Holds a file's deletion to the file just seen: a folder that took its place would go with all it holds.
        let version = item.isCollection ? nil : item.strongTag
        try await change("DELETE", url(path, folder: item.isCollection), headers: version.map { ["If-Match": $0] } ?? [:])
        progress.confirmed()
    }

    func upload(_ source: URL, to path: String, modified: Date?, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        try await publish(source, to: path, modified: modified, mayReplace: false, stop: stop, progress: progress)
    }

    func publish(_ source: URL, to path: String, modified: Date?, mayReplace: Bool, stop: StopFlag,
                 progress: @escaping @Sendable (Int64) -> Void) async throws {
        try Self.requireChangeable(path)
        let original = try await item(path)
        guard original == nil || (mayReplace && original?.isCollection == false) else {
            throw RemoteError.exists(RemotePath.name(path))
        }
        let staged = Self.scratch(".strata-upload-", beside: path)
        do {
            try await store(source, at: staged, modified: modified, stop: stop, progress: progress)
            try Task.checkCancellation()
            guard !stop.isSet else { throw CancellationError() }
            // Once the old file is moved aside, stopping halfway would leave its name empty.
            try await Task { try await self.place(staged, at: path, replacing: original) }.value
        } catch let recovery as SFTPEditRecovery {
            throw recovery
        } catch {
            try? await change("DELETE", url(staged, folder: false))
            throw stop.isSet ? CancellationError() : error
        }
    }

    private func store(_ file: URL, at staged: String, modified: Date?, stop: StopFlag,
                       progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard isAlive, !stop.isSet else { throw CancellationError() }
        let source = try await blocking { try UploadSource(file) }
        var request = request("PUT", try url(staged, folder: false))
        request.timeoutInterval = Self.changeTimeout
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        // Nextcloud, ownCloud and rclone keep the date sent this way; other servers ignore it.
        if let modified { request.setValue(String(Int64(modified.timeIntervalSince1970)), forHTTPHeaderField: "X-OC-Mtime") }
        let task = session.uploadTask(with: request, fromFile: file)
        let (_, response) = try await S3Upload.response(to: task, maximumBytes: 1 << 20) { sent in
            if stop.isSet { task.cancel() } else { progress(sent) }
        }
        guard let response = response as? HTTPURLResponse else { throw WebDAVError.badResponse }
        try Self.check(response)
        try await blocking { try source.verify() }
        guard let landed = try await item(staged), !landed.isCollection, landed.size == source.fingerprint.size else {
            throw WebDAVError.changed
        }
    }

    private func place(_ staged: String, at path: String, replacing original: WebDAVListing.Item?) async throws {
        guard let original else { return try await move(staged, to: path, folder: false) }
        guard let current = try await item(path), current.hasSameTag(as: original), current.isSameFile(as: original) else {
            throw WebDAVError.changed
        }
        let backup = Self.scratch(".strata-backup-", beside: path)
        do {
            try await move(path, to: backup, folder: false)
            guard let claimed = try await item(backup), claimed.isSameFile(as: original) else { throw WebDAVError.changed }
            try await move(staged, to: path, folder: false)
        } catch {
            try await restore(backup, to: path, staged: staged, after: error)
            throw error
        }
        try? await change("DELETE", url(backup, folder: false))
    }

    /// Puts back what was moved aside. A lost reply can hide a move that was made, so the server is asked what's there.
    private func restore(_ backup: String, to path: String, staged: String, after cause: Error) async throws {
        do {
            guard let kept = try await item(backup) else {
                guard try await item(path) != nil else { throw POSIXError(.ENOENT) }
                return
            }
            try await move(backup, to: path, folder: kept.isCollection)
        } catch {
            throw SFTPEditRecovery(previous: backup, staged: staged, cause: cause)
        }
    }

    private func move(_ path: String, to newPath: String, folder: Bool) async throws {
        do {
            try await change("MOVE", url(path, folder: folder),
                             headers: ["Destination": url(newPath, folder: folder).absoluteString, "Overwrite": "F"])
        } catch WebDAVError.changed {
            throw RemoteError.exists(RemotePath.name(newPath))
        }
    }

    /// A change already sent may have been made, so its reply is waited for even when the caller stops.
    private func change(_ method: String, _ url: URL, headers: [String: String] = [:]) async throws {
        guard isAlive else { throw CancellationError() }
        var request = request(method, url)
        request.timeoutInterval = Self.changeTimeout
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let sent = request
        let (data, response) = try await Task { try await self.body(for: sent, maximum: Self.maxListing) }.value
        try Self.check(response)
        // "Multi-Status" to a change lists the items it failed for.
        if response.statusCode == 207, let failure = try WebDAVListing.failure(data) { try Self.check(status: failure) }
    }

    private static func scratch(_ prefix: String, beside path: String) -> String {
        RemotePath.join(RemotePath.parent(path), prefix + UUID().uuidString)
    }

    /// Never the share's top folder.
    private static func requireChangeable(_ path: String) throws {
        guard try !components(path).isEmpty else { throw POSIXError(.EPERM) }
    }
}

private nonisolated extension WebDAVListing.Item {
    func hasSameTag(as other: Self) -> Bool {
        guard let tag = strongTag, let otherTag = other.strongTag else { return true }
        return tag == otherTag
    }

    /// Whether this is `other`, perhaps under another name: some servers give a moved file a new tag, so either its
    /// tag or its date may prove it.
    func isSameFile(as other: Self) -> Bool {
        guard !isCollection, !other.isCollection, size == other.size else { return false }
        if let etag, etag == other.etag { return true }
        if let modified, let otherModified = other.modified { return modified == otherModified }
        return etag == nil && other.etag == nil
    }
}
