import Combine
import Foundation
import StrataFiles

/// One store supplies both Settings and a window's menus. Never publish an uncommitted draft.
@MainActor package final class CustomActionStore: ObservableObject {
    @Published package private(set) var catalog: ActionCatalog?
    @Published package private(set) var busy = false
    @Published package private(set) var problem: String?
    package let targets: ActionTargets
    private let repository: ActionRepository
    private(set) var update: Task<Void, Never>?

    package init(storage: SecureStorage.Context, targets: ActionTargets) {
        repository = ActionRepository(storage: storage)
        self.targets = targets
    }

    package var available: ActionCatalog? { busy ? nil : catalog }

    package func reload() async {
        guard !busy, !Task.isCancelled else { return }
        busy = true
        defer { busy = false }
        do {
            let loaded = try await repository.load()
            try Task.checkCancellation()
            catalog = loaded
            problem = nil
        } catch {
            if !Task.isCancelled { unavailable() }
        }
    }

    /// A confirmed removal, reorder or toggle belongs to the store even if Settings closes immediately.
    package func apply(_ actions: [CustomAction], replacing previous: ActionCatalog) {
        guard update == nil, beginSave(replacing: previous) else { return }
        update = Task { [self] in
            defer { update = nil }
            do { try await write(actions, replacing: previous) }
            catch is CancellationError { return }
            catch {
                if catalog == previous { problem = error.localizedDescription }
            }
        }
    }

    package func save(_ actions: [CustomAction], replacing previous: ActionCatalog) async throws {
        // A temporary read or write failure leaves the editor open. Retry that draft only against its original revision.
        try Task.checkCancellation()
        if catalog == nil, problem != nil { await reload() }
        try Task.checkCancellation()
        guard beginSave(replacing: previous) else { throw ActionError.storage }
        try await write(actions, replacing: previous)
    }

    private func beginSave(replacing previous: ActionCatalog) -> Bool {
        guard available == previous else { return false }
        busy = true
        return true
    }

    private func write(_ actions: [CustomAction], replacing previous: ActionCatalog) async throws {
        defer { busy = false }
        do {
            catalog = try await repository.save(actions, replacing: previous.revision)
            problem = nil
        } catch ActionError.storage {
            unavailable()
            throw ActionError.storage
        }
    }

    /// Check for an edit by another app instance as well as a local edit during the read.
    package func confirm(_ revision: UUID) async throws {
        guard available?.revision == revision else { throw ActionError.storage }
        let stored = try? await repository.load()
        try Task.checkCancellation()
        guard available?.revision == revision else { throw ActionError.storage }
        guard stored?.revision == revision else {
            unavailable()
            throw ActionError.storage
        }
    }

    private func unavailable() {
        catalog = nil
        problem = ActionError.storage.localizedDescription
    }
}
