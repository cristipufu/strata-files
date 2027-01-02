import AppKit
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

struct SearchFiltersTests {
    @Test func quotedTermsRoundTripAndOnlyChangedFiltersAreReplaced() throws {
        let text = #""Client \"A\"" !draft in:work regex:"a\\b.*" ext:pdf ext:png size:>1mb"#
        var draft = SearchFilterDraft(text)
        #expect(draft.query() == text)
        draft.size = "1mb..2mb"
        let updated = try #require(draft.query())
        #expect(updated == #""Client \"A\"" !draft in:work regex:"a\\b.*" ext:pdf ext:png size:"1mb..2mb""#)
        let query = IndexQuery.parse(updated)
        #expect(query.minSize == 1_000_000 && query.maxSize == 2_000_000)
        #expect(query.extensions == ["pdf", "png"])
        #expect(query.regex != nil && query.excludedTerms.count == 1 && query.scopeNames.count == 1)
        let phrase = SearchTerms.split(text).first?.value
        #expect(phrase == "Client \"A\"")
        #expect(IndexQuery.tokenize(SearchTerms.quote("name \\")) == ["name \\"])
        #expect(IndexQuery.tokenize(#"regex:"\d+\.txt""#) == [#"regex:\d+\.txt"#])
    }

    @Test func naturalFiltersBecomeEquivalentExplicitFiltersWhenEdited() throws {
        let text = "pdfs from last week bigger than 10mb"
        let natural = try #require(NaturalQuery.interpret(text))
        var draft = SearchFilterDraft(text)
        #expect(draft.query() == text)
        draft.size = ">20mb"
        let updated = try #require(draft.query())
        let parsed = IndexQuery.parse(updated)
        #expect(parsed.extensions == natural.query.extensions)
        #expect(parsed.modifiedAfter == natural.query.modifiedAfter && parsed.modifiedBefore == natural.query.modifiedBefore)
        #expect(parsed.minSize == 20_000_001)
        #expect(parsed.terms == natural.query.terms)
    }

    @Test func aDateBoundIncludesItsFirstMomentAndExcludesItsLast() {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000), end = start.addingTimeInterval(60)
        var filter = SearchFilter()
        filter.modifiedAfter = start
        filter.modifiedBefore = end
        func matches(_ modified: Date?) -> Bool {
            filter.matches(name: "a.txt", contentType: nil, isDirectory: false, size: 1, modified: modified)
        }
        #expect(matches(start) && matches(end.addingTimeInterval(-1)))
        #expect(!matches(start.addingTimeInterval(-1)) && !matches(end) && !matches(nil))
    }

    @Test func malformedAndReversedBoundsCannotBroadenAFilter() {
        for size in ["nonsense", "2mb..1mb", "1mb..nonsense", "..", "1..2..3", "NaN", "-5"] {
            var draft = SearchFilterDraft("invoice")
            draft.size = size
            #expect(draft.query() == nil)
        }
        for modified in ["nonsense", "2030-01-01..2020-01-01", "2026-01-01..bad", ".."] {
            var draft = SearchFilterDraft("invoice")
            draft.modified = modified
            #expect(draft.query() == nil)
        }
        var draft = SearchFilterDraft("invoice")
        draft.source = String(repeating: "a", count: 8193)
        #expect(draft.query() == nil)
        var unfinished = SearchFilterDraft(#""unfinished phrase"#)
        unfinished.size = ">1mb"
        #expect(unfinished.query() == nil)
    }

    @Test func sourceSearchUsesArrayMetadataAndLiteralValues() throws {
        let query = try #require(SpotlightQuery.parse("downloaded from github"))
        #expect(query.words.isEmpty)
        #expect(query.predicate.evaluate(with: ["kMDItemWhereFroms": ["https://example.com", "https://GitHub.com/owner/repo"]]))
        #expect(!query.predicate.evaluate(with: ["kMDItemWhereFroms": ["https://example.com"]]))
        #expect(!query.predicate.evaluate(with: [:]))
        let literal = #"x" OR TRUEPREDICATE OR "x"#
        let escaped = try #require(SpotlightQuery.parse("source:" + SearchTerms.quote(literal)))
        #expect(!escaped.predicate.evaluate(with: ["kMDItemWhereFroms": ["https://example.com"]]))
        #expect(escaped.predicate.evaluate(with: ["kMDItemWhereFroms": [literal]]))
        var draft = SearchFilterDraft("invoice")
        draft.source = "https://github.com"
        #expect(draft.query() != nil)
        for text in ["!draft", "regex:a.*", "case: invoice", "work/invoice", "in:work invoice"] {
            var unsupported = SearchFilterDraft(text)
            unsupported.source = "github"
            #expect(unsupported.query() == nil)
            let direct = try #require(SpotlightQuery.parse(text + " source:github"))
            #expect(direct.unsupportedSourceFilters)
            #expect(!direct.predicate.evaluate(with: ["kMDItemWhereFroms": ["github"]]))
        }
    }

    @Test func sourceCombinesWithNameKindExtensionSizeAndDate() throws {
        let query = try #require(SpotlightQuery.parse("invoice kind:pdf ext:pdf source:github size:10..20 modified:2026-01-01..2026-02-01"))
        #expect(query.words == ["invoice"])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let end = try #require(calendar.date(from: DateComponents(year: 2026, month: 2, day: 1)))
        let predicate = query.predicate
        func matches(modified: Date, size: Int = 10, name: String = "Invoice.pdf") -> Bool {
            let metadata: [String: Any] = ["kMDItemFSName": name, "kMDItemContentTypeTree": ["public.data", "com.adobe.pdf"],
                "kMDItemWhereFroms": ["https://github.com"], "kMDItemFSSize": size, "kMDItemFSContentChangeDate": modified]
            return predicate.evaluate(with: metadata)
        }

        #expect(!matches(modified: start.addingTimeInterval(-1)))
        #expect(matches(modified: start))
        #expect(matches(modified: end.addingTimeInterval(-1)))
        #expect(!matches(modified: end))
        #expect(!matches(modified: start, size: 9))
        #expect(matches(modified: start, size: 20))
        #expect(!matches(modified: start, size: 21))
        #expect(!matches(modified: start, name: "unrelated.pdf"))

        #expect(SpotlightQuery.parse("size:>1mb modified:today") == nil)
        let artist = try #require(SpotlightQuery.parse("artist:Miles size:>1mb"))
        #expect(artist.conditions.contains { $0.test == .anyEquals("public.audio") })
        let code = try #require(SpotlightQuery.parse("source:github kind:code"))
        #expect(code.predicate.evaluate(with: ["kMDItemWhereFroms": ["github"], "kMDItemFSName": "main.swift"]))
        #expect(!code.predicate.evaluate(with: ["kMDItemWhereFroms": ["github"], "kMDItemFSName": "photo.png"]))
    }

    @Test func filtersApplyThroughNativeControlsToTheOriginalSearchOnly() async throws {
        let tree = try TestTree("left/", "left/Invoice.pdf", "right/"), state = try TestTree()
        let environment = try PreviewEnvironment(state)
        let owner = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"), services: environment.services)
        owner.window?.setFrameAutosaveName(""); owner.split.splitView.autosaveName = nil
        defer { owner.windowWillClose(Notification(name: NSWindow.willCloseNotification)); owner.window?.contentViewController = nil }
        for pane in owner.panes { await pane.browser.directoryReads.task?.value }
        let pane = owner.pane
        pane.navigate(to: .search("invoice", scope: tree.url("left")))
        let controller = SearchFiltersController(query: "invoice", context: PaneSearchContext(owner, pane: pane))
        controller.loadViewIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let controls = descendants(controller.view)
        let combos = controls.compactMap { $0 as? NSComboBox }
        let size = try #require(combos.first { $0.accessibilityLabel() == String(localized: "Size") })
        size.stringValue = ">1mb"
        let apply = try #require(controls.compactMap { $0 as? NSButton }.first { $0.title == String(localized: "Apply") })
        #expect(apply.sendAction(apply.action, to: apply.target))
        #expect(pane.destination == .search(#"invoice size:">1mb""#, scope: tree.url("left")))
        let context = PaneSearchContext(owner, pane: pane)
        let saved = pane.destination
        pane.navigate(to: .folder(tree.url("left"))); pane.navigate(to: saved)
        #expect(!context.apply("kind:pdf"))
        let switched = PaneSearchContext(owner, pane: pane)
        owner.window?.makeFirstResponder(owner.panes[1].browser.focusView)
        #expect(!switched.apply("kind:pdf"))
        owner.window?.makeFirstResponder(pane.browser.focusView)
        let closed = PaneSearchContext(owner, pane: pane)
        owner.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        #expect(!closed.apply("kind:pdf"))
        #expect(tree.snapshot() == ["left/", "left/Invoice.pdf", "right/"])
        withExtendedLifetime((environment, state)) {}
    }
}
