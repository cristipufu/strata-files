import AppKit
import UniformTypeIdentifiers

extension BrowserViewController {
    /// Opens the stream address of `url` (a placeholder of a video or song on a server) in the app that opens files of
    /// its kind; QuickTime Player, IINA, VLC and other players read it with byte ranges as they play.
    /// The app that opens files of `url`'s kind, asked away from the main thread (Launch Services can take a while).
    @concurrent private static func player(for url: URL) async -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: UTType(filenameExtension: url.pathExtension) ?? .movie)
    }

    func openStreaming(_ url: URL, whileCurrent: @escaping () -> Bool) {
        let files = services.remote.files
        Task { [weak self] in
            do {
                let stream = try await files.streamURL(for: url)
                guard let self, whileCurrent() else { return }
                guard let app = await Self.player(for: url) else { throw POSIXError(.ENOENT) }
                FileApplications.openReportingFailure([stream], in: app) { [weak self] error in
                    guard let self, whileCurrent(), let window = viewIfLoaded?.window, window.isVisible else { return }
                    FileAlerts.reportOpenFailure(error, for: [url], in: window)
                }
            } catch is CancellationError {
            } catch {
                guard let self, whileCurrent(), let window = viewIfLoaded?.window, window.isVisible else { return }
                let alert = NSAlert()
                alert.messageText = String(localized: "“\(url.lastPathComponent)” couldn’t be read from the server.",
                                           comment: "A file on an SFTP server or in a bucket couldn't be fetched")
                alert.informativeText = RemoteFiles.message(for: error)
                FileAlerts.present(alert, in: window) { _ in }
            }
        }
    }
}
