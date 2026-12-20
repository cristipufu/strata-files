import Foundation
import Synchronization

/// What a stream of a file on a server needs before the first byte: how big it is, and a version to hold reads to.
package nonisolated struct RemoteStreamInfo: Sendable, Equatable {
    package let size: Int64
    /// A strong entity tag; reads are made `If-Match` it, so a file replaced mid-play fails instead of mixing versions.
    package let etag: String?
}

/// A server whose files can be read a byte range at a time, so a video plays while it streams instead of after it's
/// fetched whole.
package nonisolated protocol RemoteStreamSource: RemoteBackend {
    func streamInfo(_ path: String) async throws -> RemoteStreamInfo
    /// The bytes `range` of `path`, in chunks as they arrive. Ends early (throws) when the file changed.
    func read(_ path: String, range: ClosedRange<Int64>, info: RemoteStreamInfo) async throws -> RemoteByteStream
}

/// One HTTP request's body, handed over in the chunks the network delivers. At most `window` bytes wait to be read:
/// past that the request is paused, so a player that has buffered enough (and stops reading) never makes Strata hold
/// the rest of a film in memory.
package nonisolated final class RemoteByteStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Check = @Sendable (HTTPURLResponse) throws -> Void
    private struct State {
        var response: CheckedContinuation<Void, Error>?
        var answered = false
        var chunks: [Data] = []
        var buffered = 0
        var finished: Result<Void, Error>?
        var reader: CheckedContinuation<Data?, Error>?
        var paused = false
        var received: Int64 = 0
    }
    static let window = 8 << 20
    private let state = Mutex(State())
    private let check: Check
    private let limit: Int64
    private let task: URLSessionDataTask

    private init(task: URLSessionDataTask, limit: Int64, check: @escaping Check) {
        self.task = task
        self.check = check
        self.limit = limit
    }

    /// Starts `task` and returns once its response passed `check`; read the body with `next()`.
    static func start(_ task: URLSessionDataTask, limit: Int64, check: @escaping Check) async throws -> RemoteByteStream {
        let stream = RemoteByteStream(task: task, limit: limit, check: check)
        task.delegate = stream
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Void, Error>) in
                stream.state.withLock { $0.response = waiting }
                task.resume()
            }
        } onCancel: { task.cancel() }
        return stream
    }

    /// The next chunk; nil at the end.
    package func next() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Data?, Error>) in
                let (ready, resume) = state.withLock { state -> (Result<Data?, Error>?, Bool) in
                    if !state.chunks.isEmpty {
                        let chunk = state.chunks.removeFirst()
                        state.buffered -= chunk.count
                        let resume = state.paused && state.buffered < Self.window / 2
                        if resume { state.paused = false }
                        return (.success(chunk), resume)
                    }
                    if let finished = state.finished { return (finished.map { nil }, false) }
                    state.reader = waiting
                    return (nil, false)
                }
                if resume { task.resume() }
                if let ready { waiting.resume(with: ready) }
            }
        } onCancel: { cancel() }
    }

    package func cancel() {
        task.cancel()
        finish(.failure(CancellationError()))
    }

    private func answer(_ result: Result<Void, Error>) {
        let waiting = state.withLock { state -> CheckedContinuation<Void, Error>? in
            guard !state.answered else { return nil }
            state.answered = true
            defer { state.response = nil }
            return state.response
        }
        waiting?.resume(with: result)
    }

    private func finish(_ result: Result<Void, Error>) {
        let reader = state.withLock { state -> CheckedContinuation<Data?, Error>? in
            if state.finished == nil { state.finished = result }
            defer { state.reader = nil }
            return state.chunks.isEmpty ? state.reader : nil
        }
        reader?.resume(with: result.map { nil })
    }

    package func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw WebDAVError.badResponse }
            try check(http)
            answer(.success(()))
            completionHandler(.allow)
        } catch {
            answer(.failure(error))
            finish(.failure(error))
            completionHandler(.cancel)
        }
    }

    package func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (reader, overflow, pause) = state.withLock { state -> (CheckedContinuation<Data?, Error>?, Bool, Bool) in
            state.received += Int64(data.count)
            guard state.received <= limit else { return (nil, true, false) }
            if let reader = state.reader {
                state.reader = nil
                return (reader, false, false)
            }
            state.chunks.append(data)
            state.buffered += data.count
            let pause = !state.paused && state.buffered >= Self.window
            if pause { state.paused = true }
            return (nil, false, pause)
        }
        if overflow {
            dataTask.cancel()
            finish(.failure(S3Error.changed))
        } else if let reader {
            reader.resume(returning: data)
        } else if pause {
            dataTask.suspend()
        }
    }

    package func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let failure: Error = (error as? URLError)?.code == .cancelled ? CancellationError() : error
            answer(.failure(failure))
            finish(.failure(failure))
        } else {
            answer(.failure(WebDAVError.badResponse))
            let short = state.withLock { $0.received } < limit
            finish(short ? .failure(WebDAVError.badResponse) : .success(()))
        }
    }
}
