import Foundation

/// Providers report the contiguous bytes accepted for this upload. Each new read binds to the same local revision.
nonisolated protocol StagedObjectWriter: ObjectBucketClient {
    var uploadScope: [String] { get }
    func begin(for key: String, size: Int64, publication: UUID, replacing version: String?) async throws -> String
    func accepted(for key: String, receipt: UploadReceipt) async throws -> Int64
    func stage(_ data: Data, offset: Int64, key: String, receipt: UploadReceipt, progress: @escaping @Sendable (Int64) -> Void) async throws
    func publish(key: String, receipt: UploadReceipt) async throws
    func abandon(key: String, receipt: UploadReceipt) async throws
    func smallUpload(_ data: Data, key: String, condition: ObjectWriteCondition, progress: @escaping @Sendable (Int64) -> Void) async throws
    func currentVersion(for key: String) async throws -> String?
}

nonisolated extension StagedObjectWriter {
    func upload(_ url: URL, to key: String, mayReplace: Bool? = nil, journal: UploadJournal?, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let source = try UploadSource(url)
        let size = source.fingerprint.size
        guard journal?.expectedSource.map({ $0 == source.fingerprint }) != false, !key.isEmpty else { throw S3Error.changed }
        guard !stop.isSet else { throw CancellationError() }
        if journal == nil && size < S3Client.multipartThreshold {
            let bytes = size > 0 ? try source.read(offset: 0, length: Int(size)) : Data()
            let condition = try await ObjectWriteCondition.resolve(mayReplace: mayReplace) { try await self.currentVersion(for: key) }
            return try await smallUpload(bytes, key: key, condition: condition, progress: progress)
        }
        let lease = try journal?.lease(for: uploadScope + [key, url.path])
        try await stagedUpload(UploadPayload(source), key: key, lease: lease, mayReplace: journal?.mayReplace ?? mayReplace ?? true, stop: stop, progress: progress)
    }

    func receive(_ source: UploadPayload, key: String, mayReplace: Bool, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await stagedUpload(source, key: key, lease: nil, mayReplace: mayReplace, stop: stop, progress: progress)
    }

    func stagedUpload(_ source: UploadPayload, key: String, lease: UploadJournal.Lease?, mayReplace: Bool, stop: StopFlag,
                      progress: @escaping @Sendable (Int64) -> Void) async throws {
        let size = source.size
        var receipt: UploadReceipt
        let prior = try lease?.read()
        if let prior {
            guard prior.fingerprint == source.fingerprint, prior.partSize > 0, prior.partSize <= 64 << 20 else { throw S3Error.changed }
            if prior.completed { progress(size); return }
            receipt = prior
        } else {
            let version = try await currentVersion(for: key)
            if version != nil && !mayReplace { throw RemoteError.exists(RemotePath.name(key)) }
            let publication = UUID()
            let session = try await begin(for: key, size: size, publication: publication, replacing: version)
            receipt = UploadReceipt(publicationID: publication, uploadID: session, fingerprint: source.fingerprint,
                                    streamSize: size, partSize: 8 << 20, destinationETag: version)
            do { try lease?.save(receipt) }
            catch {
                try await Task { [receipt] in try await abandon(key: key, receipt: receipt) }.value
                throw error
            }
        }
        do {
            var offset = prior == nil ? 0 : try await accepted(for: key, receipt: receipt)
            guard (0...size).contains(offset) else { throw S3Error.badResponse }
            progress(offset)
            if size == 0 {
                try await source.verify()
                try await stage(Data(), offset: 0, key: key, receipt: receipt, progress: progress)
            }
            while offset < size {
                try Task.checkCancellation()
                guard !stop.isSet else { throw CancellationError() }
                let base = offset
                let length = Int(min(Int64(receipt.partSize), size - offset))
                let bytes = try await source.read(offset, length)
                try await stage(bytes, offset: offset, key: key, receipt: receipt) { progress(base + min(Int64(length), max(0, $0))) }
                offset += Int64(length)
                progress(offset)
            }
            try Task.checkCancellation()
            try await source.verify()
            guard !stop.isSet else { throw CancellationError() }
            try await publish(key: key, receipt: receipt)
            receipt.completed = true
            try lease?.save(receipt)
        } catch {
            if lease == nil || stop.isSet {
                try await Task { [receipt] in try await abandon(key: key, receipt: receipt) }.value
                try lease?.clear()
            }
            throw error
        }
    }

    func discardUpload(_ source: URL, key: String, journal: UploadJournal) async throws {
        let lease = try journal.lease(for: uploadScope + [key, source.path])
        guard let receipt = try lease.read() else { return }
        if !receipt.completed { try await abandon(key: key, receipt: receipt) }
        try lease.clear()
    }
}
