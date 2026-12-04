import Foundation

/// Copying files from this Mac onto a server, in the Transfers list with progress and a Stop button. Items read from a
/// another server stream directly to a staged destination. Container sources are prepared by their owning provider.
package final class RemoteUploadJob {
    package let sources: [URL]
    package let folder: URL
    package let skipping: Set<String>
    private let replacing: Set<String>
    private let sourceServers: [URL: RemoteServer]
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
         replacing: Set<String> = [], files: RemoteFiles, copies: CopyProviders) {
        sourceServers = sources.reduce(into: [:]) { result, url in
            result[url] = files.copies.server(containing: url)?.server
        }
        self.replacing = replacing
        self.sources = sources
        self.folder = folder
        self.skipping = skipping
        self.files = files
        self.copies = copies
        expectedServer = expected ?? files.copies.server(containing: folder)?.server
        serverName = expectedServer?.name ?? ""
    }

    package func start(using tickets: UploadTickets) {
        self.tickets = tickets
        start()
    }

    package func restore(_ ticket: UploadTicket, tickets: UploadTickets) {
        self.tickets = tickets
        self.ticket = ticket
        state = .paused
    }

    package func start() {
        guard state == .queued else { return }
        state = .running
        pauseRequested = false
        errorMessage = nil
        stop = StopFlag()
        let sources = sources.filter { !skipping.contains($0.lastPathComponent) }
        let files = files
        let copies = copies
        let expectedServer = expectedServer
        task = Task {
            var prepSource: URL?
            do {
                try Task.checkCancellation()
                if let expectedServer, files.copies.server(containing: folder)?.server != expectedServer {
                    throw CancellationError()
                }
                let elsewhere = sources.filter(copies.contains)
                if let tickets, let server = expectedServer, server.kind.isObjectStorage, elsewhere.isEmpty, sources.count == 1 {
                    if let ticket { try await tickets.validate(ticket) }
                    else { ticket = try await tickets.create(source: sources[0], folder: folder, server: server, mayReplace: replacing.contains(sources[0].lastPathComponent)) }
                    try Task.checkCancellation()
                }
                let otherProviders = elsewhere.filter { sourceServers[$0] == nil }
                for url in otherProviders {
                    prepSource = url
                    try await copies.prepareForCopying([url])
                }
                guard try await !copies.containsPlaceholderOffMain(in: otherProviders) else { throw CocoaError(.fileReadUnknown) }
                prepSource = nil
                try Task.checkCancellation()
                if sourceServers.isEmpty {
                    totalBytes = await Self.size(of: sources)
                    try Task.checkCancellation()
                    let journal = ticket.flatMap { tickets?.journal(for: $0) }
                    placed = try await files.upload(sources, into: folder, replacing: replacing, expected: expectedServer, stop: stop,
                                                    journal: journal) { [sent] bytes in sent.set(bytes) }
                } else {
                    placed = try await copyBetweenProviders(sources)
                }
                if let ticket, let tickets {
                    try await tickets.remove(ticket)
                    self.ticket = nil
                }
                state = .finished
            } catch {
                if pauseRequested, !stop.isSet {
                    state = .paused
                } else if stop.isSet {
                    await discardTicket()
                    if errorMessage == nil { state = .cancelled }
                } else {
                    state = ticket == nil && (Task.isCancelled || error is CancellationError) ? .cancelled : .failed
                }
                if state == .failed && errorMessage == nil {
                    errorMessage = prepSource.map { copies.message(for: error, about: $0) } ?? RemoteFiles.message(for: error)
                }
            }
            finish()
        }
        onChange?(self)
    }

    private func copyBetweenProviders(_ sources: [URL]) async throws -> [URL] {
        var completed: [URL] = []
        let aggregate = Counter()
        for url in sources {
            try Task.checkCancellation()
            let before = aggregate.value
            let current = Counter()
            let report: @Sendable (Int64) -> Void = { [sent] bytes in
                current.set(bytes)
                sent.set(before.saturatingAdd(bytes))
            }
            if let origin = sourceServers[url], let expectedServer,
               let landed = try await files.relay(url, from: origin, into: folder, expected: expectedServer,
                                                  mayReplace: replacing.contains(url.lastPathComponent), stop: stop, progress: report) {
                completed.append(landed)
            } else {
                if sourceServers[url] != nil {
                    try await copies.prepareForCopying([url])
                    guard try await !copies.containsPlaceholderOffMain(in: [url]) else { throw CocoaError(.fileReadUnknown) }
                }
                try Task.checkCancellation()
                completed += try await files.upload([url], into: folder, replacing: replacing, expected: expectedServer, stop: stop, progress: report)
            }
            aggregate.add(current.value)
        }
        return completed
    }

    /// Bytes in `urls` (folders with all they hold, links not followed), off the main thread.
    private static func size(of urls: [URL]) async -> Int64 {
        let worker = Task.detached(priority: .utility) {
            var total: Int64 = 0
            var pending = urls.map(\.path)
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
        stop.set()
        task?.cancel()
        if task == nil, ticket != nil {
            state = .running
            task = Task {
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
                try await files.discardUpload(ticket.source, into: folder, expected: ticket.server, journal: journal)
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
        onChange?(self)
        if state != .paused { onFinish?(self) }
        finishWaiters.release()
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
