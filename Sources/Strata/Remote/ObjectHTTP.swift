import Foundation
import Synchronization

nonisolated final class ObjectHTTP: Sendable {
    private let session: URLSession
    private let requests = Mutex<[UUID: @Sendable () -> Void]?>([:])

    var isOpen: Bool { requests.withLock { $0 != nil } }

    init(configuration: URLSessionConfiguration) {
        configuration.timeoutIntervalForRequest = 60
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }
    func perform<Value: Sendable>(_ operation: @escaping @Sendable (URLSession) async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let id = UUID()
        let task = try requests.withLock { pending in
            guard pending != nil else { throw CancellationError() }
            let task = Task { [session] in
                try Task.checkCancellation()
                return try await operation(session)
            }
            pending?[id] = { task.cancel() }
            return task
        }
        defer { requests.withLock { $0?[id] = nil } }
        return try await withTaskCancellationHandler {
            let value = try await task.value
            try Task.checkCancellation()
            guard isOpen else { throw CancellationError() }
            return value
        } onCancel: { task.cancel() }
    }

    func close() {
        let pending = requests.withLock { current in
            let pending = current
            current = nil
            return pending
        }
        pending?.values.forEach { $0() }
    }

    deinit { session.invalidateAndCancel() }
}


/// Requests are signed for one host: a redirect would send them (and their credentials) somewhere else, so none is
/// followed; the service's answer stands (an error, say, for the wrong region).
nonisolated private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}


nonisolated extension ObjectHTTP {
    func response(_ request: URLRequest, uploading data: Data? = nil, maximum: Int = 16 << 20,
                  progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> (Data, HTTPURLResponse) {
        try await perform { session in
            if let data {
                let (body, response) = try await S3Upload.response(to: session.uploadTask(with: request, from: data),
                                                                  maximumBytes: maximum, progress: progress)
                guard let http = response as? HTTPURLResponse else { throw S3Error.badResponse }
                return (body, http)
            }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw S3Error.badResponse }
            if request.httpMethod == "HEAD" { return (Data(), http) }
            guard response.expectedContentLength <= maximum else { throw S3Error.badResponse }
            var body = Data()
            for try await byte in bytes {
                guard body.count < maximum else { throw S3Error.badResponse }
                body.append(byte)
            }
            return (body, http)
        }
    }
}
