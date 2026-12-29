import StrataArchives
import AppKit
import StrataModel
import StrataPreviews
import VisionKit

/// The same native and rich file renderers used by Get Info, owned by this preview window's lifetime.
@MainActor final class PreviewFileView: NSView {
    private let thumbnails: FileThumbnails
    private let copies: CopyProviders
    private let preferences: Prefs
    private let clipboard: Clipboard
    private let media: MediaAnalysisReader
    private lazy var imageAnalyzer = ImageAnalyzer()
    private let native = QuickLookPreviewView(frame: .zero, style: .normal)
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let sizeSummary = NSTextField(labelWithString: "")
    private let summary = NSStackView()
    private var rich: NSView?
    var onSearchAvailabilityChanged: (() -> Void)?
    var documentSearch: (any PreviewDocumentSearch)? { (rich as? PreviewView)?.documentSearch }
    var imagePreview: LiveTextImagePreview? { rich as? LiveTextImagePreview }
    var hasSelectedImageText: Bool { (rich as? LiveTextImagePreview)?.hasFocusedTextSelection == true }
    private(set) var shownURL: URL?
    private var generation = 0
    private var isClosed = false
    private var appIsActive = true
    private var mayAutoplayAudio = true

    init(thumbnails: FileThumbnails, copies: CopyProviders, preferences: Prefs, clipboard: Clipboard, media: MediaAnalysisReader = MediaAnalysisReader()) {
        self.thumbnails = thumbnails
        self.copies = copies
        self.preferences = preferences
        self.clipboard = clipboard
        self.media = media
        super.init(frame: .zero)
        ThemeStyle.bind(self, to: .preview)
        icon.imageScaling = .scaleProportionallyDown
        icon.setAccessibilityElement(false)
        icon.translatesAutoresizingMaskIntoConstraints = false
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle
        sizeSummary.font = .systemFont(ofSize: 12)
        sizeSummary.textColor = .secondaryLabelColor
        sizeSummary.lineBreakMode = .byTruncatingTail
        sizeSummary.isHidden = true
        summary.orientation = .vertical
        summary.alignment = .centerX
        summary.spacing = 10
        for child in [icon, title, detail, sizeSummary] { summary.addArrangedSubview(child) }
        summary.translatesAutoresizingMaskIntoConstraints = false
        native.translatesAutoresizingMaskIntoConstraints = false
        addSubview(native)
        addSubview(summary)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 96),
            icon.heightAnchor.constraint(equalToConstant: 96),
            summary.centerXAnchor.constraint(equalTo: centerXAnchor),
            summary.centerYAnchor.constraint(equalTo: centerYAnchor),
            summary.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            native.leadingAnchor.constraint(equalTo: leadingAnchor),
            native.trailingAnchor.constraint(equalTo: trailingAnchor),
            native.topAnchor.constraint(equalTo: topAnchor),
            native.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(applicationWillResignActive),
                                               name: NSApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationDidBecomeActive),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        preferences.notifications.addObserver(self, selector: #selector(audioAutoplayChanged),
                                              name: .autoplayAudioPreviewsChanged, object: preferences)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // A download can replace the renderer without starting a new selection.
    func beginSelection() { mayAutoplayAudio = appIsActive }

    func cancelAudioAutoplay() {
        mayAutoplayAudio = false
        (rich as? MediaPreviewView)?.pauseAutoplay()
    }

    @objc func applicationWillResignActive() {
        appIsActive = false
        cancelAudioAutoplay()
    }

    @objc func applicationDidBecomeActive() { appIsActive = true }

    @objc private func audioAutoplayChanged() {
        if !preferences.autoplayAudioPreviews { cancelAudioAutoplay() }
    }

    func copySelectedImageText() -> Bool {
        guard let text = (rich as? LiveTextImagePreview)?.selectedText else { return false }
        clipboard.copyText(text)
        return true
    }

    func show(_ item: PreviewItem?, root: FileEntry?, materialized: URL? = nil) {
        guard !isClosed else { return }
        defer { onSearchAvailabilityChanged?() }
        generation += 1
        let generation = generation
        (rich as? PreviewView)?.stop()
        rich?.removeFromSuperview()
        rich = nil
        native.clear()
        native.isHidden = true
        summary.isHidden = false
        shownURL = nil
        setSizeSummary(nil)
        guard let root else { title.stringValue = ""; detail.stringValue = ""; icon.image = nil; return }
        let entry = materialized.flatMap(FileEntry.init(url:)) ?? item?.entry ?? (item == nil ? root : nil)
        title.stringValue = item?.name ?? root.displayName
        detail.stringValue = item?.kind ?? root.kind
        icon.image = entry.map(thumbnails.icon) ?? item?.icon(thumbnails)
        guard let entry, entry.isRegular, !copies.isPlaceholder(entry.url), Self.isStillRegular(entry.url) else { return }
        // The session already lists a root archive. Its side pane stays a summary until a member is selected.
        guard item != nil || ArchiveKind(fileName: entry.name) == nil else { return }
        let url = entry.url
        shownURL = url
        let fallback = { [weak self] in
            guard let self, self.generation == generation, shownURL == url else { return }
            (self.rich as? PreviewView)?.stop()
            self.rich?.removeFromSuperview()
            self.rich = nil
            showNative(entry)
            onSearchAvailabilityChanged?()
        }
        let renderer: NSView?
        if LiveTextImagePreview.supports(entry.contentType) {
            renderer = LiveTextImagePreview(url: url, analyzer: imageAnalyzer, fallback: fallback)
        } else {
            renderer = RichPreview.makeView(for: url, contentType: entry.contentType, preferences: preferences,
                                            clipboard: clipboard, media: media, autoplayVideo: preferences.autoplayVideoPreviews,
                                            autoplayAudio: mayAutoplayAudio && preferences.autoplayAudioPreviews,
                                            fallback: fallback)
        }
        if let rich = renderer {
            if let media = rich as? MediaPreviewView {
                media.onAudioPlay = { [weak self] in self?.mayAutoplayAudio = false }
            }
            self.rich = rich
            rich.translatesAutoresizingMaskIntoConstraints = false
            addSubview(rich)
            NSLayoutConstraint.activate(rich.fillingConstraints(in: self))
            summary.isHidden = true
        } else {
            showNative(entry)
        }
    }

    func setSizeSummary(_ text: String?) {
        guard !isClosed else { return }
        sizeSummary.stringValue = text ?? ""
        sizeSummary.isHidden = text == nil
    }

    func close() {
        isClosed = true
        NotificationCenter.default.removeObserver(self)
        preferences.notifications.removeObserver(self, name: .autoplayAudioPreviewsChanged, object: preferences)
        generation += 1
        shownURL = nil
        (rich as? PreviewView)?.stop()
        rich?.removeFromSuperview()
        rich = nil
        native.close()
    }

    private func showNative(_ entry: FileEntry) {
        guard !copies.isPlaceholder(entry.url), Self.isStillRegular(entry.url),
              native.show(entry.url, size: entry.size, contentType: entry.contentType) else {
            shownURL = nil
            summary.isHidden = false
            return
        }
        native.isHidden = false
        summary.isHidden = true
    }


    /// Whether `url` is still a plain file, just before a renderer opens it by path: one listed as one may have been
    /// replaced by a pipe (opening it would hang) or a link since.
    nonisolated static func isStillRegular(_ url: URL) -> Bool {
        var info = stat()
        return url.isFileURL && lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }
}
