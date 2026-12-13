import AppKit
import Testing
@testable import Strata
@testable import StrataModel

extension InspectorCard {
    func clickChevron() throws {
        func button(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.target === self { return button }
            for child in view.subviews {
                if let found = button(in: child) { return found }
            }
            return nil
        }
        let chevron = try #require(button(in: self))
        try #require(chevron.sendAction(chevron.action, to: chevron.target))
    }
}

@MainActor struct InspectorSectionDefaultsTests {
    private func card(_ section: InspectorCard.Section, in preferences: Prefs) -> InspectorCard {
        InspectorCard(section: section, title: section.rawValue, symbol: "info.circle",
                      content: NSView(), preferences: preferences)
    }

    @Test func onlyInformationStartsExpandedAndEachChevronPersistsItsOwnChoice() throws {
        _ = NSApplication.shared
        let preferences = try Prefs.isolated(), other = try Prefs.isolated()
        defer { withExtendedLifetime(preferences) {} }
        for section in InspectorCard.Section.allCases {
            let key = "inspector.collapsed." + section.rawValue
            let collapsed = section != .info
            let original = card(section, in: preferences)
            #expect(original.isCollapsed == collapsed)
            #expect(original.content.isHidden == collapsed)
            #expect(preferences.defaults.object(forKey: key) == nil)

            try original.clickChevron()
            #expect(original.isCollapsed == !collapsed)
            #expect(original.content.isHidden == !collapsed)
            #expect(preferences.defaults.object(forKey: key) as? Bool == !collapsed)
            #expect(card(section, in: other).isCollapsed == collapsed)
        }

        let reopened = Prefs(defaults: try #require(UserDefaults(suiteName: preferences.domainName)),
                             domainName: preferences.domainName)
        for section in InspectorCard.Section.allCases {
            let restored = card(section, in: reopened)
            #expect(restored.content.isHidden == (section == .info))
            try restored.clickChevron()
            #expect(card(section, in: preferences).content.isHidden == (section != .info))
        }
    }

    @Test func changingSelectionAndReceivingMetadataNeverOpensACollapsedSection() async throws {
        _ = NSApplication.shared
        let tree = try TestTree("one.txt", "two.txt")
        let environment = try IndependentEnvironment()
        let inspector = InspectorViewController(services: environment.services, previewScheduler: { _ in })
        _ = inspector.view
        defer { inspector.stopPreviewing(); withExtendedLifetime(environment) {} }
        let first = try #require(FileEntry(url: tree.url("one.txt")))
        let second = try #require(FileEntry(url: tree.url("two.txt")))
        func select(_ entries: [FileEntry]) async {
            inspector.show(entries: entries, folder: nil, folderSize: { _ in nil }, canMeasure: { _ in false })
            await inspector.infoEditor.factsTask?.value
        }
        await select([first])
        #expect(!inspector.infoCard.content.isHidden)
        #expect(!inspector.commentsCard.isHidden && inspector.commentsCard.content.isHidden)
        await select([second])
        #expect(inspector.commentsCard.content.isHidden)
        #expect(environment.preferences.defaults.object(forKey: "inspector.collapsed.comments") == nil)
        try inspector.commentsCard.clickChevron()
        #expect(!inspector.commentsCard.content.isHidden)
        #expect(environment.preferences.defaults.object(forKey: "inspector.collapsed.comments") as? Bool == false)
        await select([first, second])
        #expect(inspector.commentsCard.isHidden)
        await select([first])
        #expect(!inspector.commentsCard.isHidden && !inspector.commentsCard.content.isHidden)
        #expect(inspector.permissionsCard.content.isHidden && inspector.tagsCard.content.isHidden)
        #expect(tree.snapshot() == ["one.txt", "two.txt"])
    }
}
