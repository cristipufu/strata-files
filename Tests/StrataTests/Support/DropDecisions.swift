import AppKit
@testable import Strata
@testable import StrataFiles

extension FileDrop {
    /// What dropping `urls` on `target` does when a Strata view offers `mask` for them, decided the way a drop is: from
    /// what the disk says, read away from the main thread.
    static func dropped(_ urls: [URL], into target: URL, mask: NSDragOperation, modifiers: NSEvent.ModifierFlags,
                        copies: CopyProviders) async -> NSDragOperation {
        let drop = FileDrop(urls, into: target, info: FileDrag(urls, from: OfferingSource(mask), modifiers: modifiers), copies: copies)
        return await drop.decided(using: DragFacts(sequence: 0, read: DragFacts.read))
    }
}
