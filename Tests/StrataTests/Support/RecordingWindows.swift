import AppKit
import Testing
@testable import Strata

/// A window boundary that opens unshown windows and records what it was asked: each `present` (in `opened`), each
/// `show`, the frame each window opened with, native tab groups and their selected tab, each alert (left unanswered
/// until a test answers it) and each request for the system's Quick Look panel.
@MainActor final class RecordingWindows {
    static let availableFrame = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    struct Alert {
        let message: String
        let accessoryView: NSView?
        let window: NSWindow?
        let answer: (NSApplication.ModalResponse) -> Void
    }

    var opened: [BrowserWindowController] = []
    var alerts: [Alert] = []
    var sheets: [NSViewController] = []
    var systemPreviews = 0
    var shown: [NSWindow] = []
    var framesAtOpening: [NSRect] = []
    var closeBeforeReturning = false
    private var groups: [ObjectIdentifier: [BrowserWindowController]] = [:]
    private var selected: [ObjectIdentifier: NSWindow] = [:]

    var boundary: BrowserWindows {
        var boundary = BrowserWindows(controllers: { [weak self] in self?.opened ?? [] }, present: { [weak self] folder, second, placement, frame in
            guard let self else { return nil }
            let owner = BrowserWindowController(location: folder, secondPane: second, services: placement.services, frame: frame)
            owner.split.splitView.autosaveName = nil
            if let window = owner.window {
                window.isReleasedWhenClosed = false
                let group: [BrowserWindowController] = switch placement {
                case .separateWindow: []
                case .tab(let parent): parent.window.flatMap { groups[ObjectIdentifier($0)] } ?? []
                }
                for member in group + [owner] {
                    if let window = member.window { groups[ObjectIdentifier(window)] = group + [owner] }
                }
                framesAtOpening.append(window.frame)
            }
            opened.append(owner)
            if closeBeforeReturning { owner.window?.close() }
            return owner
        }, show: { [weak self] window in self?.shown.append(window) },
        tabs: { [weak self] window in self?.groups[ObjectIdentifier(window)] ?? [] },
        selectedTab: { [weak self] window in self?.selected[ObjectIdentifier(window)] ?? window },
        selectTab: { [weak self] window in
            guard let self else { return }
            for owner in groups[ObjectIdentifier(window)] ?? [] {
                if let member = owner.window { selected[ObjectIdentifier(member)] = window }
            }
        }, frameBounds: { [RecordingWindows.availableFrame] })
        boundary.alert = { [weak self] alert, window, answer in
            self?.alerts.append(Alert(message: alert.messageText, accessoryView: alert.accessoryView, window: window, answer: answer))
        }
        boundary.sheet = { [weak self] alert, window, answer in
            self?.alerts.append(Alert(message: alert.messageText, accessoryView: alert.accessoryView, window: window, answer: answer))
        }
        boundary.presentSheet = { [weak self] _, sheet in self?.sheets.append(sheet) }
        boundary.openSystemPreview = { [weak self] _ in
            self?.systemPreviews += 1
            return true
        }
        return boundary
    }

    func open(_ folder: URL, services: BrowserServices, second: URL? = nil) throws -> BrowserWindowController {
        try #require(boundary.openWindow(at: folder, secondPane: second, services: services))
    }

    func detach() {
        for owner in opened {
            owner.window?.delegate = nil
            owner.allPanes.forEach { $0.stopBackgroundWork() }
            owner.window?.contentViewController = nil
            owner.window?.close()
        }
        opened.removeAll()
        shown.removeAll()
        alerts.removeAll()
        sheets.removeAll()
        systemPreviews = 0
        groups.removeAll()
        selected.removeAll()
    }
}
