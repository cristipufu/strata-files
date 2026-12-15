import Foundation
import StrataFiles

/// Only two matching observations, one before the decision and one after it, can supply a runnable invocation.
package nonisolated struct ActionReview: Sendable {
    package let target: CustomAction.Target
    package let paths: [String]
    private let actionID: UUID
    private let revision: UUID
    private let receipts: [ActionSelection.Receipt]
    private let invocation: ActionInvocation

    @MainActor package init(actionID: UUID, revision: UUID, inputs: ActionSelection, store: CustomActionStore,
                            isCurrent: () -> Bool) async throws {
        func check() throws {
            try Task.checkCancellation()
            guard isCurrent(), store.available?.revision == revision else { throw CancellationError() }
        }

        try check()
        guard let action = store.available?.actions.first(where: { $0.id == actionID }),
              inputs.matches(action) else { throw ActionError.selection }
        self.actionID = actionID
        self.revision = revision
        paths = inputs.paths
        target = try await store.targets.verify(action.target)
        try check()
        invocation = try ActionInvocation(target: target, paths: paths)
        receipts = try await inputs.verify()
        try check()
        // A different app instance may have changed the catalog while the tool or files were being read.
        try await store.confirm(revision)
        try check()
    }

    package func approved(by decision: ActionReview) throws -> ActionInvocation {
        guard actionID == decision.actionID, revision == decision.revision else { throw ActionError.storage }
        guard target == decision.target else { throw invocation.isShortcut ? ActionError.shortcut : ActionError.changed }
        guard paths.count == receipts.count, paths.count == decision.paths.count, paths.count == decision.receipts.count else {
            throw ActionError.selection
        }
        for index in paths.indices {
            guard FilePathKey(paths[index]) == FilePathKey(decision.paths[index]),
                  receipts[index] == decision.receipts[index] else { throw ActionError.input(paths[index]) }
        }
        return invocation
    }
}
