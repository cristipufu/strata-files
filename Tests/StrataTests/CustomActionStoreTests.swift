import CryptoKit
import Foundation
import Testing
@testable import Strata
@testable import StrataActions
@testable import StrataFiles

@MainActor struct CustomActionStoreTests {
    @Test func confirmedListChangesFinishWithTheirStoreAndCannotOverwriteANewerChoice() async throws {
        let environment = try IndependentEnvironment()
        let repository = ActionRepository(storage: environment.storage)
        let store = environment.services.customActions
        await store.reload()
        let action = ActionFixtures.action()
        store.apply([action], replacing: .empty)
        let initial = try #require(store.update)
        #expect(store.available == nil && store.busy)
        store.apply([], replacing: .empty)
        await initial.value
        let saved = try #require(store.available)
        #expect(saved.actions == [action] && store.update == nil)
        store.apply([], replacing: .empty)
        #expect(store.update == nil)
        #expect(try await repository.load() == saved)
        let peer = try await repository.save([], replacing: saved.revision)
        store.apply([action], replacing: saved)
        await store.update?.value
        #expect(store.available == nil && !store.busy && store.problem != nil)
        #expect(try await repository.load() == peer)
        await store.reload()
        #expect(store.available == peer && store.problem == nil)
    }

    @Test func aCancelledLoadOrSaveCannotReplaceTheVisibleRevision() async throws {
        let environment = try IndependentEnvironment()
        let repository = ActionRepository(storage: environment.storage)
        let store = environment.services.customActions
        await store.reload()
        let saved = try await repository.save([ActionFixtures.action()], replacing: nil)
        let read = Task { await store.reload() }
        read.cancel()
        await read.value
        #expect(store.available == .empty && !store.busy && store.problem == nil)
        await store.reload()
        let write = Task { try await store.save([], replacing: saved) }
        write.cancel()
        await #expect(throws: CancellationError.self) { try await write.value }
        #expect(store.available == saved && !store.busy && store.problem == nil)
        #expect(try await repository.load() == saved)
    }

    @Test func missingIsEmptyAndChangesAreAuthenticatedOrderedAndWindowScoped() async throws {
        let first = try IndependentEnvironment(), second = try IndependentEnvironment()
        let store = first.services.customActions, other = second.services.customActions
        let file = first.storage.url(ActionRepository.filename)
        await store.reload()
        await other.reload()
        #expect(store.available == .empty && other.available == .empty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let zip = ActionFixtures.action("My very private action")
        let shortcut = ActionFixtures.action("Images", scope: .files, enabled: false, extensions: ["png", "jpg"],
                                             target: .shortcut(.init(id: UUID(), name: "One")))
        try await store.save([zip, shortcut], replacing: .empty)
        let saved = try #require(store.available)
        #expect(saved.actions == [zip, shortcut] && saved.revision != nil)
        #expect(other.available == .empty)
        let bytes = try Data(contentsOf: file)
        #expect(bytes.range(of: Data(zip.name.utf8)) == nil)
        let reopened = ActionRepository(storage: first.storage)
        #expect(try await reopened.load() == saved)
        try await store.save([shortcut, zip], replacing: saved)
        let reordered = try await reopened.load()
        #expect(reordered.actions == [shortcut, zip] && reordered.revision != saved.revision)
        try await store.save([], replacing: reordered)
        let empty = try await reopened.load()
        #expect(empty.actions.isEmpty && empty.revision != nil && empty.revision != reordered.revision)
        await #expect(throws: ActionError.self) { try await store.save([zip], replacing: .empty) }
        #expect(try await reopened.load() == empty)
    }

    @Test func staleSavesAndLaunchesCannotReplaceANewerDefinition() async throws {
        let first = try IndependentEnvironment()
        let store = first.services.customActions
        let other = ActionRepository(storage: first.storage)
        await store.reload()
        let original = ActionFixtures.action()
        try await store.save([original], replacing: .empty)
        let before = try #require(store.available)
        let revision = try #require(before.revision)
        let updated = try await other.save([ActionFixtures.action("Late")], replacing: revision)
        await #expect(throws: ActionError.self) { try await store.save([], replacing: before) }
        #expect(store.available == nil && store.problem != nil)
        await store.reload()
        #expect(store.available == updated)
        let next = try #require(updated.revision)
        _ = try await other.save([], replacing: next)
        await #expect(throws: ActionError.self) { try await store.confirm(next) }
        #expect(store.available == nil)
        await store.reload()
        #expect(store.available?.actions == [])
    }

    @Test func damagedNewerAndLockedCatalogsStayByteIdenticalAndCanBeRetried() async throws {
        let environment = try IndependentEnvironment()
        let storage = environment.storage, store = environment.services.customActions
        let file = storage.url(ActionRepository.filename)
        let original = try ActionCatalog(actions: [ActionFixtures.action()])
        let encoded = try JSONEncoder().encode(original)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["version"] = 2
        let unknown = try JSONSerialization.data(withJSONObject: object)
        let repository = ActionRepository(storage: storage)
        let oversized = encoded + Data(repeating: 32, count: 1 << 20)
        for payload in [unknown, Data(), Data("{".utf8), oversized] {
            try storage.write(payload, to: file)
            let before = try Data(contentsOf: file)
            await store.reload()
            #expect(store.available == nil && store.problem != nil)
            await #expect(throws: ActionError.self) { _ = try await repository.save([], replacing: nil) }
            #expect(try Data(contentsOf: file) == before)
        }
        try storage.write(encoded, to: file)
        let bytes = try Data(contentsOf: file)
        let noKey = SecureStorage.Context(directory: storage.directory, caches: storage.caches, key: nil)
        let locked = ActionRepository(storage: noKey)
        await #expect(throws: ActionError.self) { _ = try await locked.load() }
        await #expect(throws: ActionError.self) { _ = try await locked.save([], replacing: original.revision) }
        #expect(try Data(contentsOf: file) == bytes)
        try Data(bytes.dropLast()).write(to: file)
        await store.reload()
        #expect(store.available == nil)
        try bytes.write(to: file)
        await store.reload()
        #expect(store.problem == nil && store.available == original)
    }

    @Test func duplicateIDsNamesAndNoncanonicalFieldsAreRejectedBeforeWriting() async throws {
        let environment = try IndependentEnvironment()
        let repository = ActionRepository(storage: environment.storage)
        let original = ActionFixtures.action()
        let invalid = [[original, ActionFixtures.action("Different", id: original.id)],
                       [original, ActionFixtures.action("EXPORT")],
                       [ActionFixtures.action(extensions: [" JPG"])],
                       [ActionFixtures.action(scope: .files, background: true)],
                       [ActionFixtures.action(scope: .folders, extensions: ["jpg"])],
                       [ActionFixtures.action(target: .tool(.init(path: "relative", resolvedPath: "/bin/tool", digest: Data())))],
                       [ActionFixtures.action(target: .shortcut(.init(id: UUID(), name: "")))]]
        for actions in invalid {
            await #expect(throws: ActionError.self) { _ = try await repository.save(actions, replacing: nil) }
        }
        let full = (0..<CustomAction.maximumActions).map { ActionFixtures.action("Action \($0)") }
        await #expect(throws: ActionError.self) { _ = try await repository.save(full + [original], replacing: nil) }
        #expect(try await repository.load() == .empty)
        #expect(try await repository.save(full, replacing: nil).actions.count == full.count)
    }

    @Test func authenticatedButInvalidCatalogsNeverReachSwiftUIOrReplaceAnExistingFile() async throws {
        let environment = try IndependentEnvironment()
        let storage = environment.storage
        let file = storage.url(ActionRepository.filename)
        let repository = ActionRepository(storage: storage)
        let first = ActionFixtures.action()
        let catalog = try ActionCatalog(actions: [first])
        let encoded = try JSONEncoder().encode(catalog)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let invalid = [[first, first], [first, ActionFixtures.action("EXPORT")],
                       [ActionFixtures.action("a\u{2028}b")], [ActionFixtures.action(extensions: [""])],
                       (0...CustomAction.maximumActions).map { ActionFixtures.action("Item \($0)") }]
        for actions in invalid {
            object["actions"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(actions))
            try storage.write(JSONSerialization.data(withJSONObject: object), to: file)
            let before = try Data(contentsOf: file)
            await environment.services.customActions.reload()
            #expect(environment.services.customActions.catalog == nil && environment.services.customActions.problem != nil)
            await #expect(throws: ActionError.storage) { _ = try await repository.save([], replacing: catalog.revision) }
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test func malformedIdentifiersCannotInheritAnActionShortcutOrRevision() async throws {
        let environment = try IndependentEnvironment()
        let file = environment.storage.url(ActionRepository.filename)
        let repository = ActionRepository(storage: environment.storage)
        let shortcut = CustomAction.Shortcut(id: UUID(), name: "Build")
        let action = ActionFixtures.action(target: .shortcut(shortcut))
        let saved = try await repository.save([action], replacing: nil)
        let revision = try #require(saved.revision)
        let encoded = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        for id in [action.id, shortcut.id, revision] {
            let damaged = encoded.replacingOccurrences(of: id.uuidString, with: id.uuidString + #"\u0000extra"#)
            try #require(damaged != encoded)
            try environment.storage.write(Data(damaged.utf8), to: file)
            let before = try Data(contentsOf: file)
            await #expect(throws: ActionError.storage) { _ = try await repository.load() }
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test func aConcurrentWriterLeavesTheExistingActionsUnavailableUntilReload() async throws {
        let environment = try IndependentEnvironment()
        let storage = environment.storage
        let store = environment.services.customActions
        let repository = ActionRepository(storage: storage)
        let saved = try await repository.save([ActionFixtures.action()], replacing: nil)
        let file = storage.url(ActionRepository.filename)
        let before = try Data(contentsOf: file)
        do {
            let directory = try ChosenFile.openDirectory(storage.directory.path)
            defer { close(directory) }
            try #require(flock(directory, LOCK_EX | LOCK_NB) == 0)
            await store.reload()
            #expect(store.available == nil && store.problem != nil)
            await #expect(throws: ActionError.storage) { _ = try await repository.save([], replacing: saved.revision) }
        }
        await store.reload()
        #expect(store.available == saved && store.problem == nil)
        #expect(try Data(contentsOf: file) == before)
    }

    @Test func retryingAnOpenDraftAfterAWriteFailureOnlyUsesItsOriginalRevision() async throws {
        let environment = try IndependentEnvironment()
        let storage = environment.storage
        let store = environment.services.customActions
        let repository = ActionRepository(storage: storage)
        let first = try await repository.save([ActionFixtures.action("First")], replacing: nil)
        await store.reload()
        let draft = [ActionFixtures.action("Draft")]
        do {
            let directory = try ChosenFile.openDirectory(storage.directory.path)
            defer { close(directory) }
            try #require(flock(directory, LOCK_EX | LOCK_NB) == 0)
            await #expect(throws: ActionError.storage) { try await store.save(draft, replacing: first) }
            #expect(store.available == nil && store.problem != nil)
        }
        try await store.save(draft, replacing: first)
        let saved = try #require(store.available)
        #expect(saved.actions == draft && store.problem == nil)
        let peer = try await repository.save([ActionFixtures.action("Other")], replacing: saved.revision)
        for _ in 0..<2 {
            await #expect(throws: ActionError.storage) { try await store.save([], replacing: saved) }
        }
        #expect(store.available == peer)
        #expect(try await repository.load() == peer)
    }

    @Test func aCatalogSymlinkNeverRedirectsASaveOrLoadsTheTarget() async throws {
        let environment = try IndependentEnvironment()
        let storage = environment.storage, file = storage.url(ActionRepository.filename)
        let other = environment.state.url("other.sealed")
        let bytes = Data("mine".utf8)
        try bytes.write(to: other)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        let repository = ActionRepository(storage: storage)
        await #expect(throws: ActionError.self) { _ = try await repository.load() }
        await #expect(throws: ActionError.self) { _ = try await repository.save([], replacing: nil) }
        #expect(try Data(contentsOf: other) == bytes)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == other.path)
    }
}
