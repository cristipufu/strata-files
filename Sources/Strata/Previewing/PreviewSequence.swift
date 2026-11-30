import AppKit

/// The order belongs to the originating selection. Moving through it never selects or opens a browser row.
@MainActor final class PreviewSequence {
    private nonisolated static let slideInterval: Duration = .seconds(4)

    private(set) var entries: [FileEntry] = []
    private(set) var position = 0
    private(set) var showsIndex = false
    private(set) var inSlideshow = false
    private(set) var playback: Task<Void, Never>?
    private let waitForNextSlide: @Sendable () async throws -> Void
    var onItem: ((FileEntry) -> Void)?
    var onChange: (() -> Void)?
    var onFullScreen: ((Bool) -> Void)?

    init(waitForNextSlide: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: PreviewSequence.slideInterval) }) {
        self.waitForNextSlide = waitForNextSlide
    }

    isolated deinit { playback?.cancel() }

    var hasMultipleItems: Bool { entries.count > 1 }
    var current: FileEntry? { entries.indices.contains(position) ? entries[position] : nil }

    func replace(with selection: [FileEntry], preservingCurrent: Bool) {
        let currentKey = preservingCurrent ? current.map { BrowserListing.key($0.url) } : nil
        endSlideshow()
        showsIndex = false
        entries = selection
        position = currentKey.flatMap { key in selection.firstIndex { BrowserListing.key($0.url) == key } } ?? 0
        if let current { onItem?(current) }
        onChange?()
    }

    func hasSelection(_ selection: [FileEntry]) -> Bool {
        entries.count == selection.count && entries.elementsEqual(selection) { BrowserListing.key($0.url) == BrowserListing.key($1.url) }
    }

    func choose(_ index: Int) {
        guard entries.indices.contains(index) else { return }
        let wasInIndex = showsIndex
        showsIndex = false
        if wasInIndex || position != index {
            position = index
            onItem?(entries[index])
        }
        onChange?()
    }

    func toggleIndex() {
        guard hasMultipleItems else { return }
        endSlideshow()
        showsIndex.toggle()
        if !showsIndex, let current { onItem?(current) }
        onChange?()
    }

    func togglePlayback() {
        guard hasMultipleItems else { return }
        if playback != nil { pause(); onChange?(); return }
        if showsIndex || position == entries.count - 1 { choose(position == entries.count - 1 ? 0 : position) }
        if !inSlideshow {
            inSlideshow = true
            onFullScreen?(true)
        }
        guard inSlideshow else { return }
        playback = Task { [weak self, waitForNextSlide] in
            while !Task.isCancelled {
                do { try await waitForNextSlide() } catch { break }
                guard !Task.isCancelled, let self else { return }
                if position == entries.count - 1 { break }
                choose(position + 1)
            }
            guard !Task.isCancelled, let self else { return }
            pause()
            onChange?()
        }
        onChange?()
    }

    func endSlideshow() {
        pause()
        guard inSlideshow else { return }
        inSlideshow = false
        onFullScreen?(false)
        onChange?()
    }

    private func pause() {
        playback?.cancel()
        playback = nil
    }
}
