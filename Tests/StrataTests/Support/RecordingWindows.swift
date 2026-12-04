import AppKit
import Testing
@testable import Strata

/// A window boundary that opens unshown windows and records what it was asked: each `present` (in `opened`), each
/// `show`, the frame each window opened with, and native tab groups and their selected tab.
@MainActor final class RecordingWindows {
    static let availableFrame = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    var opened: [BrowserWindowController] = []
    var shown: [NSWindow] = []
    var framesAtOpening: [NSRect] = []
    var closeBeforeReturning = false
    private var groups: [ObjectIdentifier: [BrowserWindowController]] = [:]
    private var selected: [ObjectIdentifier: NSWindow] = [:]

    var boundary: BrowserWindows {
        BrowserWindows(controllers: { [weak self] in self?.opened ?? [] }, present: { [weak self] folder, second, placement, frame in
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
        groups.removeAll()
        selected.removeAll()
    }
}
