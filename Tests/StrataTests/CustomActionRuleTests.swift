import Foundation
import Testing
@testable import Strata
@testable import StrataActions
@testable import StrataFiles

@MainActor struct CustomActionRuleTests {
    @Test func approvalRequiresTheExactNameActionAndRevisionEvenForTheSameFile() async throws {
        let tree = try TestTree("chosen", "chosen.txt")
        try FileManager.default.linkItem(at: tree.url("chosen"), to: tree.url("other"))
        let before = tree.snapshot()
        let environment = try IndependentEnvironment(actionTargets: ActionFixtures.targets)
        let store = environment.services.customActions
        let first = ActionFixtures.action("First"), second = ActionFixtures.action("Second")
        await store.reload()
        try await store.save([first, second], replacing: .empty)
        func review(_ action: CustomAction, _ name: String) async throws -> ActionReview {
            let item = ActionFixtures.entry(tree.url(name))
            let inputs = try #require(ActionSelection(entries: [item], backgroundFolder: nil, copies: environment.services.copies))
            return try await ActionReview(actionID: action.id, revision: try #require(store.available?.revision),
                                          inputs: inputs, store: store, isCurrent: { true })
        }
        let approved = try await review(first, "chosen")
        let same = try await review(first, "chosen")
        #expect(try same.approved(by: approved).arguments == [tree.url("chosen").path])
        let otherName = try await review(first, "other")
        #expect(throws: ActionError.input(tree.url("other").path)) { try otherName.approved(by: approved) }
        let otherAction = try await review(second, "chosen")
        #expect(throws: ActionError.storage) { try otherAction.approved(by: approved) }
        try await store.save([first], replacing: try #require(store.available))
        let newer = try await review(first, "chosen")
        #expect(throws: ActionError.storage) { try newer.approved(by: approved) }
        #expect(tree.snapshot() == before)
    }

    @Test func allInputsMustMatchUsingOnlyTheLastRealSuffix() throws {
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies
        let photo = ActionFixtures.entry(URL(filePath: "/images/PHOTO.JPG"), label: "Photo")
        let folder = ActionFixtures.entry(URL(filePath: "/images/Album.pdf"), folder: true)
        let pdf = ActionFixtures.entry(URL(filePath: "/other/photo.pdf"), label: "Photo.jpg")
        let files = ActionFixtures.action(scope: .files, extensions: ["jpg"])
        let folders = ActionFixtures.action(scope: .folders)
        let both = ActionFixtures.action(extensions: ["jpg", "gz"])
        func matches(_ entries: [FileEntry], _ action: CustomAction) -> Bool {
            ActionSelection(entries: entries, backgroundFolder: nil, copies: copies)?.matches(action) == true
        }
        #expect(matches([photo], files))
        #expect(!matches([pdf], files))
        #expect(!matches([photo, folder], files))
        #expect(matches([folder], folders))
        #expect(!matches([photo], folders))
        #expect(matches([folder, photo], both))
        #expect(!matches([photo, pdf], both))
        #expect(!matches([pdf, folder], both))
        #expect(matches([ActionFixtures.entry(URL(filePath: "/backup.tar.gz"))], both))
        #expect(!matches([], both))
        #expect(!matches([photo], ActionFixtures.action(enabled: false)))
        for name in [".env", "README", "report.", ".jpg"] {
            let item = ActionFixtures.entry(URL(filePath: "/" + name))
            #expect(matches([item], ActionFixtures.action()))
            #expect(!matches([item], ActionFixtures.action(extensions: ["env", "readme", "jpg"])))
        }
    }

    @Test func extensionsAndDraftValidationNeverBroadenAnEmptyFilterOrApproveADifferentTool() throws {
        let original = ActionFixtures.action("Convert")
        var draft = ActionDraft(original, duplicate: true)
        #expect(draft.isNew && draft.id != original.id && !draft.enabled)
        draft.name = " convert "
        #expect(throws: ActionError.self) { try draft.definition(among: [original]) }
        draft.name = " New \n"
        draft.extensions = " .JPG, png, jpg, C++ "
        draft.filtered = true
        draft.onBackground = true
        let copy = try draft.definition(among: [original])
        #expect(copy.name == "New" && copy.extensions == ["jpg", "png", "c++"])
        #expect(copy.target == original.target && copy.onBackground)
        for invalid in ["", " ", ",", "x,", "x,,y", ".", "*", "*.jpg", "a/b", "a:b", "a\\b", "tar.gz", "..png"] {
            draft.extensions = invalid
            #expect(throws: ActionError.self) { try draft.definition(among: [original]) }
        }
        draft.scope = .folders
        #expect(try draft.definition(among: [original]).extensions.isEmpty)
        draft.scope = .files
        draft.filtered = false
        #expect(try !draft.definition(among: [original]).onBackground)
        for name in ["", " \n", "a\nb", "a\tb", "a\u{2028}b", "a\u{2029}b", "a\u{202e}b", String(repeating: "a", count: 65)] {
            draft.name = name
            #expect(!draft.validName(among: []))
        }
        draft.name = "👩‍💻 Inspect"
        #expect(draft.validName(among: []))
        #expect(throws: ActionError.self) { try ActionDraft().definition(among: []) }
    }

    @Test func anExtensionListAtTheByteLimitReopensWithoutRequiringAnEdit() throws {
        let fields = (0..<256).map { String(100 + $0) }
        let text = fields.joined(separator: ",") + "x"
        #expect(text.utf8.count == 1024)
        let original = ActionFixtures.action(extensions: try CustomAction.extensions(from: text))
        let draft = ActionDraft(original)
        #expect(try draft.definition(among: [original]) == original)
        #expect(throws: ActionError.extensions) { try CustomAction.extensions(from: text + "x") }
        #expect(try CustomAction.extensions(from: String(repeating: "x", count: 32)).count == 1)
        #expect(throws: ActionError.extensions) { try CustomAction.extensions(from: String(repeating: "x", count: 33)) }
    }

    @Test func aFileNameCannotDisguiseAnotherLineInTheReviewAndItsArgumentStaysExact() throws {
        let paths = ["/one/a\n2. /another", "/b\tfile", "/a\u{2028}b", "/a\u{2029}b", "/abc\u{202e}txt"]
        for path in paths {
            let shown = CustomAction.displayPath(path)
            #expect(shown.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil)
            #expect(shown != path)
        }
        #expect(CustomAction.displayPath("/one/a\\nb") != CustomAction.displayPath("/one/a\nb"))
        #expect(CustomAction.displayPath("/👩‍💻/test") == "/👩‍💻/test")
        let invocation = try ActionInvocation(target: .tool(ActionFixtures.tool), paths: paths)
        #expect(invocation.arguments.map { Data($0.utf8) } == paths.map { Data($0.utf8) })
    }

    @Test func ineligibleItemsAndManagedRootsRefuseTheWholeSelection() throws {
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies
        let url = environment.state.url("file")
        let valid = ActionFixtures.entry(url)
        let invalid = [
            ActionFixtures.entry(url, folder: true, package: true), ActionFixtures.entry(url, folder: true, volume: true),
            ActionFixtures.entry(url, alias: true), ActionFixtures.entry(url, link: true),
            ActionFixtures.entry(url, regular: false), ActionFixtures.entry(URL(filePath: "/")),
            ActionFixtures.entry(copies.previewRoot.appending(path: "a.txt")),
            ActionFixtures.entry(copies.clipboardRoot.appending(path: "a.txt")),
            ActionFixtures.entry(copies.promisedDrops.root.appending(path: "a.txt")),
            ActionFixtures.entry(copies.remoteCopies.root.appending(path: "a.txt")),
            ActionFixtures.entry(copies.containerCopies.root.appending(path: "a.txt")),
            ActionFixtures.entry(Places.home.appending(path: ".Trash/a/file")),
        ]
        for item in invalid {
            #expect(ActionSelection(entries: [valid, item], backgroundFolder: nil, copies: copies) == nil)
        }
        #expect(ActionSelection(entries: [valid], backgroundFolder: url, copies: copies) == nil)
        let background = try #require(ActionSelection(entries: [], backgroundFolder: environment.state.root, copies: copies))
        #expect(!background.matches(ActionFixtures.action()))
        #expect(background.matches(ActionFixtures.action(background: true)))
        #expect(!background.matches(ActionFixtures.action(scope: .files, background: true)))
        let many = (0..<CustomAction.maximumItems).map { ActionFixtures.entry(environment.state.url(String($0))) }
        #expect(ActionSelection(entries: many, backgroundFolder: nil, copies: copies)?.paths.count == many.count)
        #expect(ActionSelection(entries: many + [valid], backgroundFolder: nil, copies: copies) == nil)
    }

    @Test func onlyUnambiguousLocalURLsCanBecomeToolOrSelectionPaths() async throws {
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies
        let valid = ActionFixtures.entry(environment.state.root, folder: true)
        for address in ["file://other-mac/bin/echo", "file://alice@localhost/bin/echo", "file://localhost:42/bin/echo",
                        "file:///bin/echo?other", "file:///bin/echo#item", "file:///bin/a%2Fb", "file:///bin/a%00b",
                        "file:////bin/echo", "file:///bin/../bin/echo", "file:///bin//echo", "file:///bin/%ff"] {
            let url = try #require(URL(string: address))
            #expect(ActionSelection(entries: [valid, ActionFixtures.entry(url)], backgroundFolder: nil, copies: copies) == nil)
            #expect(ActionSelection(entries: [], backgroundFolder: url, copies: copies) == nil)
            await #expect(throws: ActionError.tool) { _ = try await ActionTargets.system.inspect(url) }
        }
        let local = try #require(URL(string: "file://localhost/bin/echo"))
        #expect(try await ActionTargets.system.inspect(local).path == "/bin/echo")
        let tree = try TestTree("a%2Fb", "a%00b", "a?b#c")
        let entries = ["a%2Fb", "a%00b", "a?b#c"].map { ActionFixtures.entry(tree.url($0)) }
        let selection = try #require(ActionSelection(entries: entries, backgroundFolder: nil, copies: copies))
        #expect(selection.paths == entries.map(\.url.path))
        #expect(try await selection.verify().count == entries.count)
        #expect(tree.snapshot() == ["a%00b", "a%2Fb", "a?b#c"])
    }

    @Test func localPreflightChecksActualKindsAndParentIdentityWithoutFollowingLinks() async throws {
        let tree = try TestTree("folder/a.txt", "folder/other.txt", "folder/sub/a.txt", "link -> folder", "item -> folder/a.txt")
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies
        func selection(_ items: [FileEntry]) throws -> ActionSelection {
            try #require(ActionSelection(entries: items, backgroundFolder: nil, copies: copies))
        }
        let folder = ActionFixtures.entry(tree.url("folder"), folder: true)
        let file = ActionFixtures.entry(tree.url("folder/a.txt"), listed: false)
        let both = try selection([folder, file])
        #expect(both.needsLookup)
        let receipts = try await both.verify()
        #expect(receipts.count == 2 && receipts[0].item == receipts[1].parent)
        for invalid in ["link/a.txt", "item", "missing", "folder"] {
            let list = try selection([file, ActionFixtures.entry(tree.url(invalid))])
            await #expect(throws: ActionError.self) { try await list.verify() }
        }
        let fm = FileManager.default
        try fm.moveItem(at: tree.url("folder"), to: tree.url("saved"))
        try tree.add(["folder/"])
        try fm.moveItem(at: tree.url("saved/a.txt"), to: tree.url("folder/a.txt"))
        let now = try await both.verify()
        #expect(now[1].item == receipts[1].item && now[1].parent != receipts[1].parent)
        #expect(tree.snapshot().contains("saved/other.txt"))
    }

    @Test func staleIndexEntriesCannotPassAPipePackageOrAliasAlongWithAValidFile() async throws {
        let tree = try TestTree("chosen", "chosen.txt", "Example.app/Contents/Info.plist")
        try #require(mkfifo(tree.url("pipe").path, 0o600) == 0)
        try URL.writeBookmarkData(try tree.url("chosen").bookmarkData(options: .suitableForBookmarkFile), to: tree.url("alias"))
        let before = tree.snapshot()
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies
        let file = ActionFixtures.entry(tree.url("chosen"))
        for suspect in [ActionFixtures.entry(tree.url("alias"), listed: false), ActionFixtures.entry(tree.url("pipe"), listed: false),
                        ActionFixtures.entry(tree.url("Example.app"), folder: true, listed: false)] {
            let selection = try #require(ActionSelection(entries: [file, suspect], backgroundFolder: nil, copies: copies))
            await #expect(throws: ActionError.input(suspect.url.path)) { try await selection.verify() }
        }
        await #expect(throws: ActionError.tool) { try await ActionTargets.system.inspect(tree.url("pipe")) }
        #expect(tree.snapshot() == before)
    }
}
