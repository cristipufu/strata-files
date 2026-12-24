import AppKit
import SwiftUI
import Testing
@testable import Strata
@testable import StrataActions

@MainActor struct CustomActionSettingsTests {
    @Test func onlyAnExplicitBooleanCanTurnOffConfirmation() throws {
        let preferences = try Prefs.isolated()
        #expect(preferences.confirmCustomActions)
        for invalid in [0, 0.0, "false", Data(), []] as [Any] {
            preferences.defaults.set(invalid, forKey: "confirmCustomActions")
            #expect(preferences.confirmCustomActions)
        }
        preferences.confirmCustomActions = false
        let reopened = Prefs(defaults: preferences.defaults, domainName: preferences.domainName)
        #expect(!reopened.confirmCustomActions)
        preferences.confirmCustomActions = true
        #expect(reopened.confirmCustomActions)
    }

    @Test func settingsOpensTheActionsPageAndSwitchesOnlyItsOwnAction() async throws {
        _ = NSApplication.shared
        let first = try IndependentEnvironment(), second = try IndependentEnvironment()
        let store = first.services.customActions
        await store.reload()
        await second.services.customActions.reload()
        let original = ActionFixtures.action()
        try await store.save([original], replacing: .empty)
        let controller = first.settingsWindow()
        let window = try #require(controller.window)
        defer { window.close() }
        controller.reveal(.customActions, present: false)
        let tabs = try #require(window.contentViewController as? NSTabViewController)
        let tab = try #require(tabs.tabViewItems.first { $0.identifier as? String == SettingsPage.actions.rawValue })
        #expect(tabs.selectedTabViewItemIndex == tabs.tabViewItems.firstIndex(of: tab))
        #expect(controller.settingsFocus.request?.entry.id == .customActions)
        let view = try #require(tab.viewController?.view)
        for _ in 0..<100 {
            await layout(view)
            if descendants(view, as: NSSwitch.self).count == 2 { break }
        }
        let switches = descendants(view, as: NSSwitch.self)
        controller.reveal(.confirmCustomActions, present: false)
        #expect(controller.settingsFocus.request?.entry.id == .confirmCustomActions)
        #expect(tabs.selectedTabViewItemIndex == tabs.tabViewItems.firstIndex(of: tab))
        let marker = try #require(controller.settingsFocus.anchor(for: .confirmCustomActions))
        let confirmation = try #require(switches.first { marker.bounds.intersects(marker.convert($0.bounds, from: $0)) })
        let toggle = try #require(switches.first { $0 !== confirmation })
        #expect(toggle.state == .on && !window.isVisible)
        #expect(confirmation.state == .on && first.preferences.confirmCustomActions)
        confirmation.performClick(nil)
        await layout(view)
        let reopened = Prefs(defaults: first.defaults, domainName: first.preferences.domainName)
        #expect(!reopened.confirmCustomActions && second.preferences.confirmCustomActions)
        first.preferences.confirmCustomActions = true
        await layout(view)
        #expect(confirmation.state == .on)
        #expect(store.available?.actions == [original])
        toggle.performClick(nil)
        for _ in 0..<100 where store.available?.actions.first?.enabled != false { await layout(view) }
        let updated = try #require(store.available?.actions.first)
        #expect(updated.id == original.id && !updated.enabled && updated.target == original.target)
        #expect(second.services.customActions.available == .empty)
        #expect(first.services.transfers.jobs.isEmpty)
        await store.reload()
        #expect(store.available?.actions == [updated])
    }

    @Test func editorRendersBothAppearancesAndLongNamesWithoutSavingOrRunning() async throws {
        let shortcut = CustomAction.Shortcut(id: UUID(), name: String(repeating: "Wide ", count: 40))
        let targets = ActionTargets(inspect: { _ in Issue.record("Unexpected tool read"); throw ActionError.tool },
                                    shortcuts: { [shortcut, .init(id: UUID(), name: shortcut.name)] })
        let long = String(repeating: "A", count: 64)
        let tool = ActionFixtures.action(long, extensions: ["jpg", "png"], background: true)
        let photo = ActionFixtures.action("Contact Sheet", scope: .files, target: .shortcut(shortcut))
        var saved = 0
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            for draft in [ActionDraft(), ActionDraft(tool), ActionDraft(photo)] {
                let editor = ActionEditor(draft: draft, actions: [tool, photo], targets: targets, save: { _ in saved += 1 })
                let host = NSHostingView(rootView: editor)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 536, height: 600),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: theme)
                window.isReleasedWhenClosed = false
                window.contentView = host
                defer { window.contentView = nil; window.close() }
                for _ in 0..<4 {
                    window.setContentSize(host.fittingSize)
                    await layout(host)
                }
                #expect(!window.isVisible && host.bounds.width == 536 && host.bounds.height > 300)
                let switches = descendants(host, as: NSSwitch.self)
                #expect(!switches.isEmpty)
                #expect(switches.allSatisfy { host.bounds.contains(host.convert($0.bounds, from: $0)) })
                if draft.kind == .tool {
                    #expect(descendants(host, as: NSButton.self).contains { $0.title == String(localized: "Choose…") })
                }
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
            }
        }
        #expect(saved == 0)
    }

    @Test func switchingBackToToolCancelsTheEditorsShortcutLookup() async throws {
        _ = NSApplication.shared
        let held = PreviewReadGate<[CustomAction.Shortcut]>()
        let targets = ActionTargets(inspect: ActionTargets.unavailable.inspect, shortcuts: { try await held.read() })
        let tool = ActionFixtures.action()
        let editor = ActionEditor(draft: ActionDraft(tool), actions: [tool], targets: targets,
                                  save: { _ in Issue.record("Switching the target saved a draft") })
        let host = NSHostingView(rootView: editor)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 536, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func choose(_ segment: Int) async throws {
            for _ in 0..<4 { await layout(host) }
            let picker = try #require(descendants(host, as: NSSegmentedControl.self).first { $0.segmentCount == 2 })
            picker.selectedSegment = segment
            try #require(picker.sendAction(picker.action, to: picker.target))
        }
        try await choose(1)
        await held.waitUntilStarted()
        defer { held.finish(.failure(CancellationError())) }
        try await choose(0)
        await held.waitUntilCancelled()
        held.finish(.failure(ActionError.shortcut))
        for _ in 0..<4 { await layout(host) }
        let picker = try #require(descendants(host, as: NSSegmentedControl.self).first { $0.segmentCount == 2 })
        #expect(picker.selectedSegment == 0)
        let buttons = descendants(host, as: NSButton.self)
        #expect(buttons.contains { !($0 is NSPopUpButton) && $0.title == String(localized: "Choose…") && $0.isEnabled })
        #expect(!window.isVisible)
    }

    private func layout(_ view: NSView) async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        view.layoutSubtreeIfNeeded()
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) { view.cacheDisplay(in: view.bounds, to: bitmap) }
    }

    private func descendants<T: NSView>(_ view: NSView, as type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, as: type) }
    }
}
