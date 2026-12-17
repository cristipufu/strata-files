import AppKit

extension AppDelegate {
    func registerScriptingHandlers() {
        let manager = NSAppleEventManager.shared()
        for event in BrowserScript.Event.allCases {
            manager.setEventHandler(self, andSelector: #selector(handleScript(_:reply:)),
                                    forEventClass: BrowserScript.suite, andEventID: event.id)
        }
    }

    /// In-process senders can dispatch on their own thread. Decode the event there and only carry values across.
    @objc nonisolated private func handleScript(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        let request: BrowserScript
        do {
            request = try BrowserScript(event)
        } catch {
            if reply.descriptorType != typeNull {
                reply.setParam(NSAppleEventDescriptor(int32: error.number), forKeyword: keyErrorNumber)
            }
            return
        }

        let wantsReply = reply.descriptorType != typeNull
        let suspension = wantsReply ? NSAppleEventManager.shared().suspendCurrentAppleEvent() : nil
        if wantsReply, suspension == nil {
            reply.setParam(NSAppleEventDescriptor(int32: BrowserScript.Failure.failed.number), forKeyword: keyErrorNumber)
            return
        }
        Task { @MainActor [weak self] in
            let result = await self?.execute(request) ?? .failure(.cancelled)
            guard let suspension else { return }
            let manager = NSAppleEventManager.shared()
            defer { manager.resume(withSuspensionID: suspension) }
            let reply = manager.replyAppleEvent(forSuspensionID: suspension)
            switch result {
            case .success(let value):
                if let value { reply.setParam(value, forKeyword: keyDirectObject) }
            case .failure(let failure):
                reply.setParam(NSAppleEventDescriptor(int32: failure.number), forKeyword: keyErrorNumber)
            }
        }
    }

    func execute(_ request: BrowserScript) async -> Result<NSAppleEventDescriptor?, BrowserScript.Failure> {
        let copies = browserServices.copies
        switch request {
        case .frontPane:
            let side = browserServices.windowSession.browserWindows.first.map { ScriptedBrowser.Side($0.pane) }
            return .success(await ScriptedBrowser.front(side, copies: copies))
        case .windows:
            let primaryScreenTop = browserServices.windows.primaryScreenTop()
            let windows = browserServices.windowSession.browserWindows.compactMap {
                ScriptedBrowser($0, primaryScreenTop: primaryScreenTop)
            }
            return .success(await ScriptedBrowser.windows(windows, copies: copies))
        case .navigate(let urls, let action, let placement):
            var result: Result<NSAppleEventDescriptor?, BrowserScript.Failure> = .failure(.cancelled)
            let work = navigate(urls, action: action, placement: placement, reader: { paths, action in
                try await ScriptedBrowser.locations(paths, action: action, copies: copies)
            }) { outcome in
                switch outcome {
                case .success: result = .success(nil)
                case .failure(let error as CocoaError) where error.code == .fileNoSuchFile: result = .failure(.missing)
                case .failure(is CancellationError): result = .failure(.cancelled)
                case .failure: result = .failure(.failed)
                }
            }
            await withTaskCancellationHandler {
                await work.value
            } onCancel: { work.cancel() }
            return result
        }
    }
}
