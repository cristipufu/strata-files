import AppKit
import Combine
import StrataActions

/// The pane owns verification and its sheet. Once approved, the queue alone owns the running action.
@MainActor final class CustomActionSession {
    @MainActor private final class Pending {
        let request: CustomActionRequest
        let definition: CustomAction
        let store: CustomActionStore
        weak var window: NSWindow?
        weak var sheet: NSWindow?
        var review: ActionReview?
        var observation: AnyCancellable?

        init?(_ request: CustomActionRequest) {
            guard let browser = request.origin.selection.browser, let window = browser.commandWindow,
                  FileAlerts.canStillAsk(in: window), let definition = request.origin.action(request.id, in: browser),
                  request.claim() else { return nil }
            self.request = request
            self.definition = definition
            self.window = window
            store = browser.services.customActions
        }

        var browser: BrowserViewController? {
            guard let browser = request.origin.selection.browser, let window, browser.commandWindow === window,
                  FileAlerts.canStillAsk(in: window), request.origin.matches(browser) else { return nil }
            return browser
        }

        var canSkipConfirmation: Bool {
            guard !request.origin.requiresConfirmation, let browser, window?.attachedSheet == nil else { return false }
            return !browser.services.preferences.confirmCustomActions
        }

        enum Decision {
            case ask(ActionReview)
            case launch(ActionInvocation)
        }

        func decision(after approved: ActionReview?) async throws -> Decision {
            let review = try await verify()
            if let approved { return .launch(try review.approved(by: approved)) }
            guard canSkipConfirmation else { return .ask(review) }

            // Even when confirmation returns during the second read, reject a replacement before offering Run.
            let final = try await verify()
            let invocation = try final.approved(by: review)
            return canSkipConfirmation ? .launch(invocation) : .ask(final)
        }

        private func verify() async throws -> ActionReview {
            try await ActionReview(actionID: request.id, revision: request.origin.revision,
                                   inputs: request.origin.inputs, store: store, isCurrent: { self.browser != nil })
        }

        func canReport(_ problem: ActionError) -> Bool {
            // A failed catalog check withdraws the snapshot itself. Other errors belong only to that snapshot.
            store.available?.revision == request.origin.revision || (problem == .storage && store.problem != nil)
        }

        func dismiss() {
            observation = nil
            review = nil
            let dismissed = sheet
            sheet = nil
            if let window, let dismissed, dismissed.sheetParent === window { window.endSheet(dismissed, returnCode: .cancel) }
        }
    }

    private var pending: Pending?
    private weak var menuLookup: CustomActionsMenu?
    private(set) var task: Task<Void, Never>?

    isolated deinit { cancel() }

    func replaceLookup(with menu: CustomActionsMenu?) {
        let previous = menuLookup
        menuLookup = menu
        previous?.cancelLookup()
    }

    func cancel() {
        replaceLookup(with: nil)
        replacePending(with: nil)
    }

    private func replacePending(with next: Pending?) {
        // Cancellation and ending a native sheet can call back into the pane synchronously.
        let previous = pending, oldTask = task
        pending = next
        task = nil
        oldTask?.cancel()
        previous?.dismiss()
    }

    func start(_ request: CustomActionRequest) {
        guard let work = Pending(request) else { return }
        replaceLookup(with: nil)
        replacePending(with: work)
        guard pending === work else { return }
        work.observation = request.origin.observeChanges(in: work.store) { [weak self, weak work] change in
            guard let self, let work, pending === work else { return }
            // An in-flight disk check reports its own failure when it withdraws an unreadable catalog.
            if change == .editing || work.review != nil { replacePending(with: nil) }
        }
        verify(work, approved: nil)
    }

    private func verify(_ work: Pending, approved: ActionReview?) {
        task = Task { [weak self] in
            do {
                let decision = try await work.decision(after: approved)
                guard let self, pending === work else { return }
                task = nil
                switch decision {
                case .ask(let review): ask(work, review: review)
                case .launch(let invocation): handoff(work, invocation: invocation)
                }
            } catch {
                guard let self, pending === work else { return }
                task = nil
                replacePending(with: nil)
                report(error, for: work)
            }
        }
    }

    private func report(_ error: Error, for work: Pending) {
        let problem = error as? ActionError ?? .failed
        guard !Task.isCancelled, !(error is CancellationError), pending == nil, work.canReport(problem),
              let browser = work.browser, let window = work.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = work.definition.name
        alert.informativeText = problem.localizedDescription
        if case .input(let path) = problem { alert.accessoryView = PlainTextDetails.scrollView(CustomAction.displayPath(path)) }
        browser.services.windows.sheet(alert, window) { _ in }
    }

    private func ask(_ work: Pending, review: ActionReview) {
        guard let browser = work.browser, let window = work.window, window.attachedSheet == nil else { return cancel() }
        let alert = ActionReviewSheet.alert(name: work.definition.name, review: review)
        work.sheet = alert.window
        work.review = review
        browser.services.windows.sheet(alert, window) { [weak self, weak work] response in
            guard let self, let work, pending === work, let approved = work.review else { return }
            work.review = nil
            work.sheet = nil
            guard response == .alertFirstButtonReturn, work.browser != nil else { return cancel() }
            verify(work, approved: approved)
        }
    }

    private func handoff(_ work: Pending, invocation: ActionInvocation) {
        guard let browser = work.browser, work.store.available?.revision == work.request.origin.revision else { return cancel() }
        replacePending(with: nil)
        let job = CustomActionJob(name: work.definition.name, symbol: work.definition.icon,
                                  invocation: invocation, runner: browser.services.actionRunner)
        if browser.isShowingResults {
            let current = browser.currentPresentation()
            job.onFinish = { [weak browser] _ in
                guard current(), let browser, browser.isShowingResults else { return }
                browser.refreshResults()
            }
        }
        browser.services.transfers.add(job)
    }
}
