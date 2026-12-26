import Foundation
import Testing
@testable import Strata
@testable import StrataModel
@testable import StrataPreviews

/// Let the real decoder reject the selected file. The test controls when the Inspector hears about it.
@MainActor final class DeferredQuickLookFallback {
    private var pending: (() -> Void)?

    func factory(for target: URL, in services: BrowserServices) -> InspectorViewController.PreviewFactory {
        { entry, fallback in
            let onFailure: () -> Void = entry.url == target ? { self.pending = fallback } : fallback
            return RichPreview.makeView(for: entry.url, contentType: entry.contentType, preferences: services.preferences,
                                        clipboard: services.clipboard, media: services.mediaAnalysis, fallback: onFailure)
        }
    }

    func deliver() throws {
        let fallback = try #require(pending)
        pending = nil
        fallback()
    }
}
