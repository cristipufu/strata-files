import AppKit

/// The free space beside each disk in the sidebar, as last read. It is read off the main thread, only while the sidebar
/// is on screen, and only when something that can change it happens: the sidebar coming into view, Strata coming
/// forward, a disk arriving, a copy, a move or the Trash finishing. While Strata is in front it also looks every
/// thirty seconds, for what other programs write, and not at all while it isn't. Network shares are left out of
/// that: asking a share that stopped answering would only pile up threads waiting for it.
@MainActor final class SidebarDiskSpace {
    typealias Pause = @Sendable (Duration) async throws -> Void

    static let interval: Duration = .seconds(30)
    static let wait: Pause = { try await Task.sleep(for: $0, tolerance: .seconds(10)) }

    var changed: (() -> Void)?
    private let reader: VolumeSpaceReader
    private let pause: Pause
    private let isShown: () -> Bool
    private var disks: [Place] = []
    private var spaces: [String: VolumeSpace] = [:]
    private var reads: [String: Task<Void, Never>] = [:]
    private var readAgain: Set<String> = []
    private(set) var ticking: Task<Void, Never>?

    /// `isShown`: whether anyone can see the rows now; nothing is read while they can't.
    init(reader: VolumeSpaceReader, pause: @escaping Pause = SidebarDiskSpace.wait, isShown: @escaping () -> Bool) {
        self.reader = reader
        self.pause = pause
        self.isShown = isShown
    }

    isolated deinit {
        ticking?.cancel()
        for read in reads.values { read.cancel() }
    }

    private static func key(_ url: URL) -> String { url.lexicallyStandardized.path }

    func space(of url: URL) -> VolumeSpace? { spaces[Self.key(url)] }

    /// The disks to keep track of. One that's gone is forgotten, one new is read at once.
    func follow(_ places: [Place]) {
        let known = Set(places.map { Self.key($0.url) })
        disks = places
        spaces = spaces.filter { known.contains($0.key) }
        readAgain.formIntersection(known)
        for (key, read) in reads where !known.contains(key) {
            read.cancel()
            reads[key] = nil
        }
        for disk in places where spaces[Self.key(disk.url)] == nil && reads[Self.key(disk.url)] == nil { read(disk) }
    }

    func refresh() { readAll(includingShares: true) }

    func startTicking() {
        guard ticking == nil else { return }
        let pause = pause
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                do { try await pause(Self.interval) } catch { return }
                guard let self, !Task.isCancelled else { return }
                readAll(includingShares: false)
            }
        }
    }

    func stopTicking() {
        ticking?.cancel()
        ticking = nil
    }

    func finishReads() async {
        while let read = reads.values.first { await read.value }
    }

    private func readAll(includingShares: Bool) {
        for disk in disks where includingShares || disk.symbol != "network" { read(disk) }
    }

    /// A read still under way is followed by one more, so a change made while it ran is never missed.
    private func read(_ disk: Place) {
        guard isShown() else { return }
        let key = Self.key(disk.url)
        guard reads[key] == nil else {
            readAgain.insert(key)
            return
        }
        let capacity = reader.capacity, url = disk.url
        reads[key] = Task { [weak self] in
            let found = await capacity(url)
            guard let self, !Task.isCancelled else { return }
            reads[key] = nil
            if disks.contains(where: { Self.key($0.url) == key }), spaces[key] != found {
                spaces[key] = found
                changed?()
            }
            if readAgain.remove(key) != nil, let disk = disks.first(where: { Self.key($0.url) == key }) { read(disk) }
        }
    }
}
