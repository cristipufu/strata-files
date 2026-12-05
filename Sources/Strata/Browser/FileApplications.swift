import AppKit

nonisolated struct FileApplications {
    typealias Opener = @MainActor ([URL], URL, @escaping @MainActor (Error) -> Void) -> Void
    let candidates: @MainActor ([URL]) async -> [OpenWithApp]
    let launch: Opener

    init(candidates: @escaping @MainActor ([URL]) async -> [OpenWithApp] = { await OpenWithApp.all(opening: $0, limit: 24) },
         launch: @escaping Opener = FileApplications.openReportingFailure) {
        self.candidates = candidates
        self.launch = launch
    }

    static func defaultApplication(for url: URL) -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: url)
    }

    @MainActor static func openReportingFailure(_ urls: [URL], in application: URL, onFailure: @escaping @MainActor (Error) -> Void) {
        NSWorkspace.shared.open(urls, withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error { Task { @MainActor in onFailure(error) } }
        }
    }

    @MainActor static func open(_ urls: [URL], in application: URL) {
        openReportingFailure(urls, in: application) { _ in }
    }
}
