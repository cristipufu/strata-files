import AppKit
import StrataPreviews
import UniformTypeIdentifiers

nonisolated enum PreviewAction: CaseIterable, Sendable {
    case open, showInStrata, copy, copyPath, systemQuickLook, compareImages, markup, rotateLeft, rotateRight

    @MainActor var title: String {
        switch self {
        case .rotateLeft: String(localized: "Rotate Left")
        case .rotateRight: String(localized: "Rotate Right")
        case .markup: String(localized: "Markup")
        case .systemQuickLook: StrataCommand.previewWithMacOS.title
        case .compareImages: StrataCommand.compareImages.title
        case .open: String(localized: "Open")
        case .showInStrata: String(localized: "Show in Strata Files", comment: "Preview action: reveal the chosen item in its originating Strata Files pane")
        case .copy: String(localized: "Copy")
        case .copyPath: String(localized: "Copy Path")
        }
    }
}

/// A menu keeps the item it was built for. A replacement root, selection or on-disk item refuses that old command.
@MainActor final class PreviewCommandTarget {
    let generation: Int
    let root: FileEntry
    let item: PreviewItem?
    let entry: FileEntry?
    let imagePair: ImageComparisonPanel.Pair?
    private weak var owner: PreviewSession?
    private let chosen: ChosenFile?
    private let rootIdentity: FileIdentity?

    init?(session: PreviewSession, imagePair: ImageComparisonPanel.Pair? = nil) {
        self.imagePair = imagePair
        guard !session.isClosed, let root = session.root else { return nil }
        generation = session.generation
        owner = session
        self.root = root
        item = session.selected
        entry = item?.entry ?? (item == nil ? root : nil)
        chosen = entry.flatMap { try? ChosenFile($0.url) }
        rootIdentity = session.rootIdentity
    }

    func isActive(in session: PreviewSession) -> Bool {
        owner === session && !session.isClosed && session.generation == generation
            && session.selected === item && session.root?.url == root.url
    }

    func matches(_ session: PreviewSession) -> Bool {
        guard isActive(in: session), let rootIdentity, FileIdentity.read(root.url.path) == rootIdentity else { return false }
        guard let entry else { return true }
        if entry.url.path == "/" { return true }
        return (try? chosen?.withParent { _, _, _ in true }) == true
    }

    var editType: UTType? {
        if let entry { return entry.isRegular && !entry.isSymlink ? entry.contentType : nil }
        guard let item, case .member(let node, _) = item.source, !node.isDirectory else { return nil }
        return node.contentType
    }

    var entryIdentity: FileIdentity? { chosen?.identity }

    func permits(_ action: PreviewAction, copies: CopyProviders) -> Bool {
        switch action {
        case .markup, .rotateLeft, .rotateRight: return MarkupDocument.supports(editType)
        case .compareImages: return imagePair != nil
        case .copyPath: return path(copies: copies) != nil
        case .showInStrata: return entry != nil
        case .systemQuickLook:
            guard let entry else { return item?.isDirectory == false }
            return !entry.isSymlink && (entry.isRegular || entry.isDirectory && !copies.contains(entry.url))
        case .copy: return entry.map { !copies.contains($0.url) || !$0.isSymlink } ?? (item != nil)
        case .open:
            return entry.map { !copies.contains($0.url) || !$0.isSymlink || $0.isFolder } ?? (item?.isDirectory == false)
        }
    }

    func path(copies: CopyProviders) -> String? {
        if let entry { return copies.clipboardPath(entry.url) }
        guard case .member(_, let path) = item?.source, let base = copies.clipboardPath(root.url) else { return nil }
        return base + "!/" + path.joined(separator: "/")
    }
}
