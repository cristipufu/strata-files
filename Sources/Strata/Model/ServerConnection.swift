import Foundation
import NetFS
import StrataSupport

/// Go ▸ Connect to Server…: mounts an SMB, AFP, NFS or WebDAV share the way Finder does. macOS asks for the name and
/// password itself (and can keep them in the Keychain); Strata never sees them unless they're typed into the address.
nonisolated package enum ServerConnection {
    package static let schemes: Set<String> = ["smb", "cifs", "afp", "nfs", "https", "http"]

    package struct Problem: Error, Equatable {
        package let message: String

        package init(message: String) {
            self.message = message
        }
    }

    /// The address as a URL to mount: "server" alone (or "server/share") means SMB, like Finder; anything but the
    /// supported kinds of server is refused.
    package static func url(from text: String) -> Result<URL, Problem> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(Problem(message: String(localized: "Type a server address, like smb://server/share."))) }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return .failure(Problem(message: String(localized: "That address has characters a server address can’t.")))
        }
        let spelled = trimmed.contains("://") ? trimmed : "smb://" + trimmed
        guard let components = URLComponents(string: spelled), let scheme = components.scheme?.lowercased() else {
            return .failure(Problem(message: String(localized: "That isn’t a server address. Try smb://server/share.")))
        }
        guard schemes.contains(scheme) else {
            return .failure(Problem(message: String(localized: "Strata Files connects to SMB, AFP, NFS and WebDAV (https://) servers, not “\(scheme)://”.")))
        }
        guard let host = components.host, !host.isEmpty else {
            return .failure(Problem(message: String(localized: "The address needs a server name, like smb://server/share.")))
        }
        var normalized = components
        normalized.scheme = scheme
        guard let url = normalized.url, ShareAddress(url) != nil else {
            return .failure(Problem(message: String(localized: "That isn’t a server address.")))
        }
        return .success(url)
    }

    /// The address as it's kept in the recent list: never with a password.
    package static func displayString(_ url: URL) -> String {
        ShareAddress(url)?.string ?? ""
    }

    /// NetFS delivers its completion on the main queue. Serializing start, completion and
    /// cancellation there keeps the native ID confined to the lifetime of the native request.
    @MainActor package final class Request {
        typealias Reply = @MainActor (Int32, String?) -> Void
        typealias Cancel = @MainActor () -> Void
        typealias Start = @MainActor (URL, @escaping Reply) -> Cancel?

        private enum Phase { case idle, mounting, locating, finished }
        private var phase = Phase.idle
        private var stop: Cancel?
        private var continuation: CheckedContinuation<Result<URL, Problem>?, Never>?

        nonisolated package init() {}

        package func cancel() {
            let stop = stop
            finish(nil)
            stop?()
        }

        func run(_ url: URL, start: Start, locate: @escaping @Sendable (URL) async -> URL?) async -> Result<URL, Problem>? {
            guard phase == .idle, !Task.isCancelled else { return nil }
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
                phase = .mounting
                let cancelMount = start(url) { [self] status, path in
                    guard phase == .mounting else { return }
                    stop = nil
                    if status == 0 || status == EEXIST, let folder = Self.mountPoint(path) {
                        finish(.success(folder))
                    } else if status == EEXIST {
                        locateVolume(for: url, using: locate)
                    } else {
                        finish(problem(status == 0 ? EIO : status).map { .failure($0) })
                    }
                }
                // A failed start can deliver its reply synchronously.
                if phase == .mounting { stop = cancelMount }
            }
        }

        private static func mountPoint(_ path: String?) -> URL? {
            guard let path, path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            return FilePathKey(folder).isRoot ? nil : folder
        }

        private func locateVolume(for url: URL, using locate: @escaping @Sendable (URL) async -> URL?) {
            phase = .locating
            let lookup = Task { [weak self] in
                let found = await locate(url)
                guard let self, phase == .locating else { return }
                finish(found.map { .success($0) } ?? problem(EEXIST).map { .failure($0) })
            }
            stop = { lookup.cancel() }
        }

        private func finish(_ result: Result<URL, Problem>?) {
            phase = .finished
            stop = nil
            let waiting = continuation
            continuation = nil
            waiting?.resume(returning: result)
        }
    }

    /// Mounts a share, letting macOS ask for the login. A native cancellation sends no callback.
    @MainActor package static func mount(_ url: URL, request: Request) async -> Result<URL, Problem>? {
        await request.run(url, start: startMount, locate: mounted)
    }

    @MainActor private static func startMount(_ url: URL, reply: @escaping Request.Reply) -> Request.Cancel? {
        let open = NSMutableDictionary()
        open[kNAUIOptionKey] = kNAUIOptionAllowUI
        var id: AsyncRequestID?
        let status = NetFSMountURLAsync(url as CFURL, nil, nil, nil, open, NSMutableDictionary(), &id, DispatchQueue.main) { code, _, mountpoints in
            reply(code, (mountpoints as? [String])?.first)
        }
        guard status == 0 else {
            reply(status, nil)
            return nil
        }
        guard let id else { return nil }
        return { NetFSMountURLCancel(id) }
    }

    /// Read a new URL so a held volume URL cannot supply cached metadata after a remount.
    /// NetFS can provide a remount URL even when Foundation has no resource value.
    package static func remountAddress(of volume: URL) -> URL? {
        guard volume.isFileURL else { return nil }
        let current = URL(filePath: volume.path, directoryHint: .isDirectory)
        // NetFS also answers for a subfolder of a share. A former mount point can now
        // be an ordinary directory on its parent volume.
        guard let root = (try? current.resourceValues(forKeys: [.volumeURLKey]))?.volume,
              FilePathKey(root) == FilePathKey(current) else { return nil }
        if let source = (try? current.resourceValues(forKeys: [.volumeURLForRemountingKey]))?.volumeURLForRemounting {
            return source
        }
        return NetFSCopyURLForRemountingVolume(current as CFURL)?.takeRetainedValue() as URL?
    }

    /// Some servers can stop answering during a lookup. Don't block a cooperative thread, and
    /// never choose between two mounts of the same share based on enumeration order.
    package static func mounted(_ url: URL) async -> URL? {
        guard let wanted = ShareAddress(url)?.key else { return nil }
        return await OwnThread.runUnlessCancelled(checking: { cancelled -> URL? in
            let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey], options: []) ?? []
            var found: URL?
            for volume in volumes {
                guard !cancelled() else { return nil }
                guard (try? volume.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal != true,
                      let source = remountAddress(of: volume), ShareAddress(source)?.key == wanted else { continue }
                guard found == nil else { return nil }
                found = volume
            }
            return found
        }) ?? nil
    }

    /// What a mount error means, in words; nil when you cancelled.
    package static func problem(_ code: Int32) -> Problem? {
        switch code {
        // Cancelled, in the system's login window or here.
        case ECANCELED, -128: return nil
        case EAUTH, EPERM, EACCES: return Problem(message: String(localized: "The server didn’t accept the name or password."))
        case ENOENT: return Problem(message: String(localized: "The server doesn’t have that shared folder."))
        case EHOSTDOWN, EHOSTUNREACH, ENETUNREACH, ETIMEDOUT, ECONNREFUSED:
            return Problem(message: String(localized: "The server couldn’t be reached. Check the address and your network."))
        case EEXIST: return Problem(message: String(localized: "Something else is already mounted there."))
        case -5045: return Problem(message: String(localized: "The server asks you to change your password first."))
        case -5046: return Problem(message: String(localized: "The server’s password rules don’t accept that password."))
        case -5999: return Problem(message: String(localized: "Your account on the server isn’t allowed to connect now."))
        case -5998, -6003: return Problem(message: String(localized: "The server has no shared folders you can open."))
        case -5997: return Problem(message: String(localized: "The server wants a way of signing in that macOS doesn’t offer."))
        case -5996: return Problem(message: String(localized: "The server speaks a version of the protocol macOS doesn’t."))
        case -6004: return Problem(message: String(localized: "The server doesn’t allow guests. Connect with a name and password."))
        default:
            guard code > 0 else {
                return Problem(message: String(localized: "The server couldn’t be connected to (error \(String(code))).",
                                               comment: "The number is the system’s error code"))
            }
            let reason = String(cString: strerror(code))
            return Problem(message: String(localized: "The server couldn’t be connected to (\(reason))."))
        }
    }
}
