import CoreServices
import Foundation

/// Owns a started native file-event stream. CoreServices takes and releases its own references to the callback
/// object, including when it abandons a partially created stream.
nonisolated package final class FileEventSubscription {
    private let stream: FSEventStreamRef

    package init?(owner: AnyObject, queue: DispatchQueue, start: (FSEventStreamRef) -> Bool = FSEventStreamStart,
                  create: (UnsafeMutablePointer<FSEventStreamContext>) -> FSEventStreamRef?) {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(owner).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<AnyObject>.fromOpaque(info).retain()
                return info
            }, release: { info in
                guard let info else { return }
                Unmanaged<AnyObject>.fromOpaque(info).release()
            }, copyDescription: nil)
        guard let stream = withExtendedLifetime(owner, { create(&context) }) else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard start(stream) else {
            Self.releaseScheduledStream(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        Self.releaseScheduledStream(stream)
    }

    private static func releaseScheduledStream(_ stream: FSEventStreamRef) {
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
