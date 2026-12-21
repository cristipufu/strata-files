import AppKit
import Quartz
import Testing
import UniformTypeIdentifiers
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataPreviews

/// Quick Look builds some documents whole in Strata's process; the in-process view takes those only within its limit.
@MainActor struct QuickLookBudgetTests {
    private let limit = QuickLookPreviewView.inProcessByteLimit

    @Test func quickLookBuildsTextAndWordDocumentsHereOnlyWithinTheLimit() throws {
        let identifiers = ["public.plain-text", "public.rtf", "com.apple.flat-rtfd",
                           "org.oasis-open.opendocument.text", "com.microsoft.word.doc",
                           "org.openxmlformats.wordprocessingml.document", "com.apple.webarchive", "public.json",
                           "public.xml", "com.apple.property-list", "com.apple.log", "net.daringfireball.markdown",
                           "public.swift-source", "public.tab-separated-values-text", "public.vcard"]
        let builtHere: [UTType?] = identifiers.compactMap { UTType($0) } + [nil]
        #expect(builtHere.count == identifiers.count + 1)
        for type in builtHere {
            let name = type?.identifier ?? "no type"
            #expect(QuickLookPreviewView.canShow(size: 0, contentType: type), "\(name)")
            #expect(QuickLookPreviewView.canShow(size: limit, contentType: type), "\(name)")
            #expect(!QuickLookPreviewView.canShow(size: limit + 1, contentType: type), "\(name)")
            #expect(!QuickLookPreviewView.canShow(size: nil, contentType: type), "\(name)")
        }
        let cameraRaw = ["com.adobe.raw-image"].compactMap { UTType($0) }
        #expect(cameraRaw.count == 1)
        let elsewhere: [UTType] = [.quickTimeMovie, .mpeg4Movie, .mp3, .wav, .jpeg, .png, .tiff, .heic, .svg, .pdf,
                                   .html, .commaSeparatedText, .rtfd, .zip, .folder] + cameraRaw
        for type in elsewhere {
            for size: Int64? in [nil, 0, limit + 1, 20 << 30] {
                #expect(QuickLookPreviewView.canShow(size: size, contentType: type), "\(type.identifier) \(String(describing: size))")
            }
        }
    }

    @Test func theNativeViewIsNeverGivenWhatItWouldBuildHerePastTheLimit() throws {
        _ = NSApplication.shared
        let tree = try TestTree("notes.txt", "log.txt", "movie.mov", "note.rtfd/TXT.rtf")
        let notes = tree.url("notes.txt"), log = tree.url("log.txt"), movie = tree.url("movie.mov")
        try Data("a few words".utf8).write(to: notes)
        let first = window(), second = window()
        defer { first.contentView = nil; second.contentView = nil }
        let preview = QuickLookPreviewView(frame: first.frame, style: .normal)
        first.contentView = preview
        #expect(preview.show(notes, size: 11, contentType: .plainText))
        #expect(preview.previewItem?.previewItemURL == notes)
        // Refused after a shown file: nothing of that one stays on show.
        #expect(!preview.show(log, size: limit + 1, contentType: .plainText))
        #expect(preview.previewItem == nil)
        #expect(!preview.show(log, size: nil, contentType: .flatRTFD))
        #expect(preview.show(tree.url("note.rtfd"), size: nil, contentType: .rtfd))
        #expect(preview.previewItem?.previewItemURL == tree.url("note.rtfd"))
        #expect(preview.show(movie, size: 20 << 30, contentType: .quickTimeMovie))
        #expect(preview.previewItem?.previewItemURL == movie)
        // A shown file that grew past the limit is let go rather than read again, and another window doesn't revive it.
        #expect(preview.show(notes, size: 11, contentType: .plainText))
        #expect(!preview.refreshPreviewItem(size: limit + 1, contentType: .plainText))
        #expect(preview.previewItem == nil)
        first.contentView = nil
        second.contentView = preview
        #expect(preview.previewItem == nil)
        first.close()
        second.close()
        #expect(tree.snapshot() == ["log.txt", "movie.mov", "note.rtfd/", "note.rtfd/TXT.rtf", "notes.txt"])
    }

    @Test func galleryShowsItsThumbnailForTextQuickLookWouldBuildHerePastTheLimit() async throws {
        let (tree, folder) = try files()
        let env = try environment(tree)
        let gallery = GalleryViewController(thumbnails: env.services.thumbnails, copies: env.services.copies,
                                            clipboard: env.services.clipboard, statuses: try .isolated())
        let host = window()
        host.contentViewController = gallery
        defer { host.close(); host.contentViewController = nil }
        let preview = try #require(nativeHost(in: gallery.view))
        let entries = try Self.items.map { try #require(FileEntry(url: folder.appending(path: $0))) }
        gallery.setEntries(entries)
        for entry in entries {
            gallery.select([entry.url], scroll: false)
            try await waitForPreview(in: gallery)
            let shown = !Self.pastTheLimit.contains(entry.name)
            #expect(preview.previewItem?.previewItemURL == (shown ? entry.url : nil), "\(entry.name)")
            #expect(preview.isHidden == !shown && gallery.iconView.isHidden == shown, "\(entry.name)")
        }

        // The notes, shown, grow past the limit: the refresh lets them go and the thumbnail comes back.
        let notes = folder.appending(path: "notes.txt")
        gallery.select([notes], scroll: false)
        try await waitForPreview(in: gallery)
        #expect(preview.previewItem?.previewItemURL == notes)
        try pad(notes, to: limit + 1)
        gallery.setEntries(try Self.items.map { try #require(FileEntry(url: folder.appending(path: $0))) })
        #expect(preview.previewItem == nil && preview.isHidden && !gallery.iconView.isHidden)
        try await waitForPreview(in: gallery)
        #expect(preview.previewItem == nil && preview.isHidden && !gallery.iconView.isHidden)
        #expect(TestTree.listing(of: folder) == Self.listing)
        withExtendedLifetime(env) {}
    }

    private func waitForPreview(in gallery: GalleryViewController) async throws {
        // Gallery already submitted this work. Performing it again can cancel the availability check we await.
        let work = try #require(gallery.previewWork)
        await withCheckedContinuation { done in
            work.notify(queue: .main) { done.resume() }
        }
        await gallery.previewAvailability.task?.value
        try #require(gallery.previewWork === work && !work.isCancelled)
    }

    @Test func theInspectorShowsTheIconOfTextQuickLookWouldBuildHerePastTheLimit() async throws {
        let (tree, folder) = try files()
        let env = try environment(tree)
        let draft = folder.appending(path: "draft.txt")
        try Data().write(to: draft)
        try pad(draft, to: limit + 1)
        var scheduled: [DispatchWorkItem] = []
        var fallback: (() -> Void)?
        let inspector = InspectorViewController(services: env.services, previewScheduler: { scheduled.append($0) },
                                                makePreview: { entry, onFailure in
            guard entry.url == draft else { return nil }
            fallback = onFailure
            return NSView()
        })
        let host = window()
        host.contentViewController = inspector
        defer { host.close(); host.contentViewController = nil }
        for name in Self.items {
            let entry = try #require(FileEntry(url: folder.appending(path: name)))
            inspector.show(entries: [entry], folder: nil, folderSize: { _ in nil }, canMeasure: { _ in false })
            try #require(scheduled.last).perform()
            await inspector.previewAvailability.task?.value
            scheduled.removeAll()
            let shown = !Self.pastTheLimit.contains(name)
            #expect(inspector.preview.previewItem?.previewItemURL == (shown ? entry.url : nil), "\(name)")
            #expect(inspector.preview.isHidden == !shown && inspector.iconView.isHidden == shown, "\(name)")
        }

        // A rich preview that gives up hands its file to Quick Look; past the limit, the icon shows in its place.
        inspector.show(entries: [try #require(FileEntry(url: draft))], folder: nil, folderSize: { _ in nil },
                       canMeasure: { _ in false })
        try #require(scheduled.last).perform()
        await inspector.previewAvailability.task?.value
        #expect(inspector.richPreview != nil && inspector.iconView.isHidden)
        let giveUp = try #require(fallback)
        giveUp()
        #expect(inspector.richPreview == nil && inspector.preview.previewItem == nil)
        #expect(inspector.preview.isHidden && !inspector.iconView.isHidden)
        #expect(TestTree.listing(of: folder) == (["draft.txt"] + Self.listing).sorted())
        withExtendedLifetime(env) {}
    }

    @Test func theSpacePreviewShowsItsSummaryForTextQuickLookWouldBuildHerePastTheLimit() throws {
        let (tree, folder) = try files()
        let env = try environment(tree)
        let view = PreviewFileView(thumbnails: env.services.thumbnails, copies: env.services.copies,
                                   preferences: env.preferences, clipboard: env.services.clipboard)
        let host = window()
        host.contentView = view
        defer { view.close(); host.close(); host.contentView = nil }
        let native = try #require(nativeHost(in: view))
        let summary = try #require(view.subviews.compactMap { $0 as? NSStackView }.first)
        for name in Self.items {
            let entry = try #require(FileEntry(url: folder.appending(path: name)))
            view.show(nil, root: entry)
            // Strata's own previews come first; Quick Look is what one falls back to.
            if let rich = view.subviews.compactMap({ $0 as? PreviewView }).first {
                let giveUp = try #require(rich.fallback)
                giveUp()
            }
            // The Space preview opens plain files only: a package shows its summary, as it always has.
            let shown = !Self.pastTheLimit.contains(name) && !entry.isPackage
            #expect(view.shownURL == (shown ? entry.url : nil), "\(name)")
            #expect(native.previewItem?.previewItemURL == (shown ? entry.url : nil), "\(name)")
            #expect(native.isHidden == !shown && summary.isHidden == shown, "\(name)")
        }
        #expect(TestTree.listing(of: folder) == Self.listing)
        withExtendedLifetime(env) {}
    }

    /// A short note and letter; text and a letter just past the limit; a movie and a photo past it (all sparse); and
    /// an RTFD package, whose size isn't known.
    private static let items = ["letter.rtf", "log.txt", "long-letter.rtf", "movie.mov", "note.rtfd", "notes.txt", "photo.jpg"]
    private static let pastTheLimit: Set = ["log.txt", "long-letter.rtf"]
    private static let listing = (items.filter { $0 != "note.rtfd" } + ["note.rtfd/", "note.rtfd/TXT.rtf"]).sorted()

    private func files() throws -> (TestTree, URL) {
        let tree = try TestTree(Self.listing.map { "files/" + $0 })
        let folder = tree.url("files")
        try Data("a few words".utf8).write(to: folder.appending(path: "notes.txt"))
        try Data("{\\rtf1 A short letter.}".utf8).write(to: folder.appending(path: "letter.rtf"))
        try pad(folder.appending(path: "log.txt"), to: limit + 1)
        try pad(folder.appending(path: "long-letter.rtf"), to: limit + 1)
        try pad(folder.appending(path: "movie.mov"), to: limit + 1)
        try pad(folder.appending(path: "photo.jpg"), to: limit + 1)
        return (tree, folder)
    }

    private func pad(_ url: URL, to size: Int64) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(size))
    }

    private func environment(_ tree: TestTree) throws -> PreviewEnvironment {
        try PreviewEnvironment(tree, makeThumbnails: { copies, store in
            FileThumbnails(copies: copies, cloud: CloudStore(), containerStore: store, generate: { _, complete in complete(nil, false) })
        })
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func nativeHost(in view: NSView) -> QuickLookPreviewView? {
        if let preview = view as? QuickLookPreviewView { return preview }
        return view.subviews.lazy.compactMap { nativeHost(in: $0) }.first
    }
}
