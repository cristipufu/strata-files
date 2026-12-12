import Foundation

/// Capture the requested location before yielding. The saved folder can be on a disconnected disk.
nonisolated struct WindowStart: Sendable {
    private let candidate: URL
    private let home: URL

    @MainActor init(services: BrowserServices, current: URL? = nil) {
        let preferences = services.preferences
        let home = Places.home
        self.home = home
        candidate = preferences.newWindowLocation.folder(custom: preferences.customWindowFolder,
                                                         last: preferences.lastLocation, current: current, home: home,
                                                         available: { !ReadOnlyCopies.contains($0, copies: services.copies) })
    }

    func location(available: @escaping @Sendable (URL) -> Bool = NewWindowLocation.isAvailable) async -> URL {
        guard candidate != home else { return home }
        return await OwnThread.run(within: .seconds(2), otherwise: home) {
            available(candidate) ? candidate : home
        }
    }
}
