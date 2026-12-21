import AVFoundation
import Foundation
import StrataSupport
import UniformTypeIdentifiers

/// Give AVFoundation one already-open file. It never receives the original path, even for a seek.
/// The descriptor is borrowed until every read on the delegate queue has ended.
package final class PinnedMediaResource: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private static let chunkSize = 64 << 10
    private let queue = DispatchQueue(label: "dev.strata.media.read", qos: .utility)
    private let descriptor: Int32
    private let length: Int64
    private let type: String
    private let url: URL

    // Only the serial delegate queue touches these properties or a loading request.
    private var remaining: Int64
    private var closed = false
    private var requests: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]

    private init(descriptor: Int32, length: Int64, type: String, byteLimit: Int64) throws {
        guard descriptor >= 0, length >= 0, byteLimit >= 0, let base = URL(string: "strata-media://file/media") else {
            throw POSIXError(.EINVAL)
        }
        self.descriptor = descriptor
        self.length = length
        self.type = type
        self.remaining = byteLimit
        self.url = base.appendingPathExtension(UTType(type)?.preferredFilenameExtension ?? "mov")
    }

    package static func read<Value: Sendable>(
        descriptor: Int32, length: Int64, type: String, byteLimit: Int64 = .max,
        _ work: @Sendable (AVURLAsset) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let resource = try PinnedMediaResource(descriptor: descriptor, length: length, type: type, byteLimit: byteLimit)
        let asset = AVURLAsset(url: resource.url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        asset.resourceLoader.setDelegate(resource, queue: resource.queue)
        return try await withTaskCancellationHandler {
            let result: Result<Value, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await work(asset))
            } catch { result = .failure(error) }
            asset.resourceLoader.setDelegate(nil, queue: nil)
            await resource.close()
            try Task.checkCancellation()
            return try result.get()
        } onCancel: { asset.cancelLoading() }
    }

    private func close() async {
        await withCheckedContinuation { done in
            queue.async { [self] in
                closed = true
                let pending = requests.values
                requests.removeAll()
                for request in pending where !request.isCancelled && !request.isFinished {
                    request.finishLoading(with: CancellationError())
                }
                done.resume()
            }
        }
    }

    package func resourceLoader(_ loader: AVAssetResourceLoader,
                                shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !closed, request.request.url == url, !request.isCancelled, !request.isFinished else { return false }
        request.contentInformationRequest?.contentType = type
        request.contentInformationRequest?.contentLength = length
        request.contentInformationRequest?.isByteRangeAccessSupported = true
        let key = ObjectIdentifier(request)
        requests[key] = request
        respond(to: key)
        return true
    }

    package func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests[ObjectIdentifier(request)] = nil
    }

    // One chunk per turn lets AVFoundation cancel a read-to-end request as soon as it decides to seek.
    private func respond(to key: ObjectIdentifier) {
        guard let request = requests[key] else { return }
        guard !request.isCancelled, !request.isFinished else { requests[key] = nil; return }
        do {
            if let data = request.dataRequest, try sendChunk(to: data, for: request) {
                queue.async { [weak self] in self?.respond(to: key) }
                return
            }
            requests[key] = nil
            if !request.isCancelled, !request.isFinished { request.finishLoading() }
        } catch {
            requests[key] = nil
            if !request.isCancelled, !request.isFinished { request.finishLoading(with: error) }
        }
    }

    private func sendChunk(to data: AVAssetResourceLoadingDataRequest, for request: AVAssetResourceLoadingRequest) throws -> Bool {
        let start = data.requestedOffset, offset = data.currentOffset
        guard start >= 0, offset >= start, offset <= length, data.requestedLength >= 0 else { throw POSIXError(.EINVAL) }
        let end = data.requestsAllDataToEndOfResource ? length : start + min(Int64(data.requestedLength), length - start)
        guard offset < end else { return false }
        guard remaining > 0 else { throw POSIXError(.EFBIG) }
        let count = min(Int64(Self.chunkSize), remaining, end - offset)
        let bytes = try readChunk(count: Int(count), at: offset)
        guard !request.isCancelled, !request.isFinished else { return false }
        remaining -= Int64(bytes.count)
        data.respond(with: bytes)
        return Int64(bytes.count) < end - offset
    }

    private func readChunk(count: Int, at offset: Int64) throws -> Data {
        try DatalessFile.withoutMaterializing {
            guard DatalessFile.materializesNothing else { throw POSIXError(.EDEADLK) }
            var bytes = Data(count: count)
            var size: Int
            repeat {
                size = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, offset) }
            } while size < 0 && errno == EINTR
            guard size > 0 else { throw POSIXError(.EIO) }
            return bytes.prefix(size)
        }
    }
}
