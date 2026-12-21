import Foundation
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct ItemInfoCacheTests {
    private func loader(_ tree: TestTree) -> ItemInfoLoader {
        let copies = CopyProviders([], remoteCopies: RemoteCopyStore(root: tree.url("servers"), server: { _ in nil }),
                                   containerCopies: ContainerCopyStore(root: tree.url("containers")), clipboardRoot: tree.url("clipboard"))
        return ItemInfoLoader(copies: copies, cloud: CloudStore(), containerStore: ContainerStore())
    }

    @Test func aListedDirectoryAndADirectReadShareCountsOnlyForTheSameVisibility() async throws {
        let tree = try TestTree("folder/visible.txt", "folder/.hidden.txt")
        let info = loader(tree)
        let direct = try #require(FileEntry(url: tree.url("folder")))
        let listing = try await DirectoryLoader.load(tree.root, showHidden: false, copies: info.copies)
        let listed = try #require(listing.entries.first)
        #expect(direct.fileViewKey == listed.fileViewKey)
        var replies: [String] = []
        let first = info.request(direct, showHidden: false) { replies.append($0) }
        let second = info.request(listed, showHidden: false) { replies.append($0) }
        #expect(first != nil && second != nil && info.tasks.count == 1)
        let read = try #require(info.tasks.values.first)
        await read.value
        let single = 1
        let text = String(localized: "\(single) items", comment: "plural")
        #expect(replies == [text, text])
        #expect(info.immediate(direct, showHidden: false) == text)
        #expect(info.immediate(listed, showHidden: false) == text)
        #expect(info.immediate(listed, showHidden: true) == nil)
        #expect(tree.snapshot() == ["folder/", "folder/.hidden.txt", "folder/visible.txt"])
    }

    @Test func invalidationDuringDeliveryRetiresTheOldRepliesAndKeepsTheReplacement() async throws {
        let tree = try TestTree("folder/visible.txt")
        let loader = loader(tree)
        let entry = try #require(FileEntry(url: tree.url("folder")))
        var old = 0, current = 0
        for _ in 0..<4 {
            _ = loader.request(entry, showHidden: false) { _ in
                old += 1
                guard old == 1 else { return }
                loader.invalidate(path: entry.locationKey)
                _ = loader.request(entry, showHidden: false) { _ in current += 1 }
            }
        }
        let first = try #require(loader.tasks.values.first)
        await first.value
        await loader.tasks.values.first?.value
        #expect(old == 1 && current == 1 && loader.tasks.isEmpty)
        #expect(loader.immediate(entry, showHidden: false) != nil)
    }

    @Test func cancellingTheOtherTicketsDuringDeliveryStopsTheirCallbacks() async throws {
        let tree = try TestTree("folder/a")
        let loader = loader(tree)
        let entry = try #require(FileEntry(url: tree.url("folder")))
        var tickets: [ItemInfoLoader.Ticket] = []
        var deliveries = 0
        for _ in 0..<4 {
            let ticket = loader.request(entry, showHidden: false) { _ in
                deliveries += 1
                tickets.forEach(loader.cancel)
            }
            tickets.append(try #require(ticket))
        }
        let first = try #require(loader.tasks.values.first)
        await first.value
        #expect(deliveries == 1 && loader.tasks.isEmpty)
        #expect(loader.immediate(entry, showHidden: false) != nil)
    }

    @Test func theSamePathDoesNotAuthorizeACachedCountForAnotherRevision() async throws {
        let tree = try TestTree("folder/visible.txt")
        let info = loader(tree)
        let entry = try #require(FileEntry(url: tree.url("folder")))
        let number = try #require(entry.fileNumber)
        let date = try #require(entry.modified)
        _ = info.request(entry, showHidden: true) { _ in }
        let read = try #require(info.tasks.values.first)
        await read.value
        #expect(info.immediate(entry, showHidden: true) != nil)
        func snapshot(_ inode: UInt64, _ time: Date) -> FileEntry {
            FileEntry(url: entry.url, name: entry.name, isDirectory: true, isPackage: false, isHidden: false, isSymlink: false,
                      isVolume: false, size: nil, modified: time, created: entry.created, added: entry.added, kind: entry.kind,
                      contentType: entry.contentType, fileNumber: inode)
        }
        #expect(info.immediate(snapshot(number, date), showHidden: true) != nil)
        #expect(info.immediate(snapshot(number ^ 1, date), showHidden: true) == nil)
        #expect(info.immediate(snapshot(number, date.addingTimeInterval(1)), showHidden: true) == nil)
    }
}
