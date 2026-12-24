import Foundation

/// Copies files onto a server. Other servers can stream to a staged destination, while container
/// sources are prepared by their owning provider.
package final class RemoteUploadJob {
    package let sources: [URL]
    package let folder: URL
    package let skipping: Set<String>
    private let replacing: Set<String>
    private var selection: RemoteUploadSelection?
    private weak var queue: TransferQueue?
    package let files: RemoteFiles
    package let copies: CopyProviders
    package let expectedServer: RemoteServer?
    package let serverName: String
    package private(set) var state: TransferState = .queued
    package private(set) var errorMessage: String?
    package private(set) var placed: [URL] = []
    private var task: Task<Void, Never>?
    private var stop = StopFlag()
    private var pauseRequested = false
    private var tickets: UploadTickets?
    package private(set) var ticket: UploadTicket?
    private let sent = Counter()
    private var shownBytes: Int64 = 0
    private var totalBytes: Int64 = 0
    package var onChange: ((RemoteUploadJob) -> Void)?
    package var onFinish: ((RemoteUploadJob) -> Void)?
    private let finishWaiters = Waiters()

    package init(_ sources: [URL], into folder: URL, skipping: Set<String> = [], expected: RemoteServer? = nil,
                 replacing: Set<String> = [], files: RemoteFiles, copies: CopyProviders, selected: RemoteUploadSelection) {
        selection = selected
        self.replacing = replacing
        self.sources = sources
        self.folder = folder
        self.skipping = skipping
        self.files = files
        self.copies = copies
        expectedServer = expected ?? files.copies.server(containing: folder)?.server
        serverName = expectedServer?.name ?? ""
    }

    func start(on queue: TransferQueue) {
        guard state == .queued else { return }
        self.queue = queue
        tickets = queue.uploadTickets
        start()
    }

    init(restoring ticket: UploadTicket, on queue: TransferQueue, files: RemoteFiles) {
        sources = [ticket.source]
        folder = ticket.folder
        skipping = []
        replacing = ticket.replacements
        expectedServer = ticket.server
        serverName = ticket.server.name
        self.files = files
        copies = queue.copies
        self.queue = queue
        tickets = queue.uploadTickets
        self.ticket = ticket
        state = .paused
    }

    package func start() {
        guard state == .queued else { return }
        state = .running
        pauseRequested = false
        errorMessage = nil
        stop = StopFlag()
        task = Task { [queue] in
            defer { withExtendedLifetime(queue) {} }
            do {
                try Task.checkCancellation()
                let plan = try await planUpload()
                try await prepareTicket(for: plan)
                try await Self.prepareProviders(for: plan, using: copies)
                try Task.checkCancellation()
                if plan.usesRelay {
                    placed = try await copyBetweenProviders(plan)
                } else {
                    totalBytes = await Self.size(of: plan.items)
                    try Task.checkCancellation()
                    let journal = ticket.flatMap { tickets?.journal(for: $0) }
                    placed = try await files.upload(plan, stop: stop, journal: journal) { [sent] bytes in sent.set(bytes) }
                }
                if let ticket, let tickets {
                    try await tickets.remove(ticket)
                    self.ticket = nil
                }
                state = .finished
            } catch {
                await handleFailure(error)
            }
            finish()
        }
        onChange?(self)
    }

    private func planUpload() async throws -> RemoteFiles.Upload {
        defer { selection = nil }
        guard let expectedServer, files.copies.server(containing: folder)?.server == expectedServer else { throw CancellationError() }
        let approved = try ticket?.approvedPath(under: files.copies.top(of: expectedServer.id))
        return try await files.planUpload(sources, into: folder, skipping: skipping, replacing: replacing,
                                          expected: expectedServer, selected: selection, resumingAt: approved)
    }

    private func prepareTicket(for plan: RemoteFiles.Upload) async throws {
        if let ticket, let tickets {
            guard let item = plan.single, !copies.contains(item.source), !item.isRemote else { throw S3Error.changed }
            try await tickets.validate(ticket)
        } else if let tickets, let server = expectedServer, server.kind.isObjectStorage,
                  let item = plan.single, !copies.contains(item.source), !item.isRemote {
            ticket = try await tickets.create(source: item.source, folder: folder, server: server,
                                              destination: item.destination, mayReplace: item.mayReplace)
        }
        try Task.checkCancellation()
    }

    @concurrent private static func prepareProviders(for plan: RemoteFiles.Upload, using copies: CopyProviders) async throws {
        var sources: [URL] = []
        for item in plan.items {
            try Task.checkCancellation()
            if !item.isRemote && copies.contains(item.source) { sources.append(item.source) }
        }
        try await prepare(sources, using: copies)
    }

    @concurrent private static func prepare(_ sources: [URL], using copies: CopyProviders) async throws {
        guard var current = sources.first else { return }
        do {
            for source in sources {
                current = source
                try Task.checkCancellation()
                try await copies.prepareForCopying([source])
            }
            // Preparing a later source can turn an earlier one back into a placeholder.
            for source in sources {
                current = source
                guard try !copies.containsPlaceholder(in: [source]) else { throw CocoaError(.fileReadUnknown) }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RemoteError.refused(copies.message(for: error, about: current))
        }
    }

    private func handleFailure(_ error: Error) async {
        if pauseRequested, !stop.isSet {
            state = .paused
        } else if stop.isSet {
            await discardTicket()
            if errorMessage == nil { state = .cancelled }
        } else {
            state = ticket == nil && (Task.isCancelled || error is CancellationError) ? .cancelled : .failed
        }
        if state == .failed && errorMessage == nil { errorMessage = RemoteFiles.message(for: error) }
    }

    private func copyBetweenProviders(_ plan: RemoteFiles.Upload) async throws -> [URL] {
        try await files.validateUpload(plan)
        var completed: [URL] = []
        let aggregate = Counter()
        for part in plan.individually() {
            try Task.checkCancellation()
            guard let item = part.single else { throw POSIXError(.EINVAL) }
            let before = aggregate.value
            let current = Counter()
            let report: @Sendable (Int64) -> Void = { [sent] bytes in
                current.set(bytes)
                sent.set(before.saturatingAdd(bytes))
            }
            if item.isRemote, let landed = try await files.relay(part, stop: stop, progress: report) {
                completed.append(landed)
            } else {
                if item.isRemote { try await Self.prepare([item.source], using: copies) }
                try Task.checkCancellation()
                completed += try await files.upload(part, stop: stop, progress: report)
            }
            aggregate.add(current.value)
        }
        return completed
    }

    /// Bytes in the upload, including folder contents. Don't follow links.
    private static func size(of items: [RemoteFiles.Upload.Item]) async -> Int64 {
        let worker = Task.detached(priority: .utility) {
            var total: Int64 = 0
            var pending = items.map(\.source.path)
            while let path = pending.popLast() {
                if Task.isCancelled { break }
                var info = stat()
                guard lstat(path, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFREG: total = total.saturatingAdd(max(0, Int64(info.st_size)))
                case S_IFDIR:
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
                    pending.append(contentsOf: names.map { path + "/" + $0 })
                default: break
                }
            }
            return total
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    package func cancel() {
        guard canCancel else { return }
        stop.set()
        task?.cancel()
        if task == nil, ticket != nil {
            state = .running
            task = Task { [queue] in
                defer { withExtendedLifetime(queue) {} }
                await discardTicket()
                if errorMessage == nil { state = .cancelled }
                finish()
            }
            onChange?(self)
        } else if state == .queued {
            state = .cancelled
            finish()
        }
    }

    private func discardTicket() async {
        guard let ticket, let tickets else { return }
        do {
            try await Task {
                let journal = tickets.journal(for: ticket)
                if try await blocking({ try journal.retire(onlyIfUnstarted: true) }) { return }
                let approved = try ticket.approvedPath(under: files.copies.top(of: ticket.server.id))
                try await files.discardUpload(ticket.source, into: folder, expected: ticket.server, destination: approved, journal: journal)
                try await tickets.remove(ticket)
            }.value
            self.ticket = nil
            errorMessage = nil
        } catch {
            errorMessage = RemoteFiles.message(for: error)
            state = .failed
        }
    }

    package func finished() async {
        guard task != nil else { return }
        await finishWaiters.waitForRelease()
    }

    private func finish() {
        task = nil
        selection = nil
        let changed = onChange, finished = state == .paused ? nil : onFinish
        if ticket == nil {
            onChange = nil
            onFinish = nil
        }
        finishWaiters.release()
        changed?(self)
        finished?(self)
    }
}

extension RemoteUploadJob: QueueJob {
    package var title: String {
        state.isActive ? String(localized: "Copying to “\(serverName)”", comment: "Transfers list: files being uploaded to a server")
            : String(localized: "Copied to “\(serverName)”", comment: "Transfers list: files uploaded to a server")
    }

    package var statusText: String {
        switch state {
        case .paused: String(localized: "Paused")
        case .queued, .scanning, .running:
            totalBytes > 0 ? String(localized: "\(Format.bytes(shownBytes)) of \(Format.bytes(totalBytes))", comment: "Transfers list: bytes sent of the total")
                : (shownBytes > 0 ? Format.bytes(shownBytes) : String(localized: "Working…", comment: "Transfers list: a job in progress"))
        case .finished: String(localized: "Done", comment: "Transfers list: job status")
        case .failed: errorMessage ?? String(localized: "Failed", comment: "Transfers list: job status")
        case .cancelled: String(localized: "Stopped", comment: "Transfers list: job status (cancelled)")
        }
    }

    package var failureSummary: String? { errorMessage }
    package var symbolName: String { "arrow.up.circle" }
    package var fractionCompleted: Double? {
        if state == .finished { return 1 }
        return totalBytes > 0 ? min(1, Double(shownBytes) / Double(totalBytes)) : nil
    }
    package var failureCount: Int { 0 }
    package var canPause: Bool { ticket != nil && state == .running && !pauseRequested && !stop.isSet }
    package var canResume: Bool { state == .paused && ticket != nil && task == nil }
    package var canCancel: Bool { state.isActive || (ticket != nil && state == .failed) }
    package var canRetry: Bool { state == .failed && ticket != nil && task == nil }
    package var createdItems: [URL] { placed }
    package var destination: URL { folder }
    package var totalWork: Double { Double(max(totalBytes, 1)) }
    package var completedWork: Double { state.isActive ? Double(shownBytes) : totalWork }
    package func pause() {
        guard canPause else { return }
        pauseRequested = true
        task?.cancel()
        onChange?(self)
    }

    package func resume() {
        guard canResume else { return }
        state = .queued
        start()
    }

    package func retryFailed() {
        guard canRetry else { return }
        state = .queued
        start()
    }

    package func sample(_ now: TimeInterval) {
        let bytes = sent.value
        guard bytes != shownBytes else { return }
        shownBytes = bytes
        onChange?(self)
    }
}
