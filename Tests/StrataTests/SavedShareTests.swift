import Foundation
import Testing
@testable import StrataFiles
@testable import StrataModel

@MainActor struct SavedShareTests {
    private func address(_ string: String) throws -> ShareAddress {
        try #require(ShareAddress(ServerConnection.url(from: string).get()))
    }

    @Test(arguments: ["smb", "cifs", "afp", "http", "https"])
    func aShareKeepsTheAccountAndDropsItsPassword(_ scheme: String) throws {
        let saved = try address("\(scheme)://user%40example.com:fixture@nas/share")
        #expect(saved.key.user == "user@example.com" && saved.key.host == "nas")
        #expect(saved.string == "\(scheme)://user%40example.com@nas/share")
        #expect(try address("\(scheme)://user@example.com@nas/share").key == saved.key)
        #expect(try address("\(scheme)://user%2540example.com@nas/share").key != saved.key)
        #expect(try JSONDecoder().decode(ShareAddress.self, from: JSONEncoder().encode(saved)) == saved)
    }

    @Test func identityIncludesTheAccountPortProtocolAndExactExport() throws {
        let original = try address("smb://user@NAS:1445/Projects%20Team/")
        #expect(try address("cifs://user@nas:1445/Projects Team").key == original.key)
        #expect(try address("SMB://user:other@nas:1445/Projects%20Team").key == original.key)
        for other in ["smb://user@nas:1445/projects%20Team", "smb://user@nas:1446/Projects%20Team",
                      "smb://other@nas:1445/Projects%20Team", "smb://nas:1445/Projects%20Team",
                      "afp://user@nas:1445/Projects%20Team", "smb://user@nas:1445/Projects%20Team/archive"] {
            #expect(try address(other).key != original.key)
        }
        #expect(try address("https://nas/a%2Fb").key != address("https://nas/a/b").key)
        #expect(try address("nfs://nas/Photos").key != address("nfs://nas/photos").key)
        #expect(try address("nfs://nas/Caf%C3%A9").key != address("nfs://nas/Cafe%CC%81").key)
        #expect(try address("nfs://nas//mount").key != address("nfs://nas/mount").key)
        for invalid in ["smb://", "ftp://nas/path", "ssh://example.invalid", "smb://nas:65536/share", "smb://nas:0/share",
                        "smb://nas:99999999999999999999999/share", "smb://n%00as/share", "smb://user%ff@nas/share",
                        "nfs://nas/a%00b", "smb://h%2Fost/project"] {
            #expect(throws: ServerConnection.Problem.self) { try ServerConnection.url(from: invalid).get() }
        }
    }

    @Test func aServerNameIsCheckedDecodedOnEveryMacOS() throws {
        for invalid in ["smb://n%00as/share", "smb://n%0Aas/share", "smb://n%ffas/share"] {
            let saved = try JSONEncoder().encode([invalid])
            #expect(throws: DecodingError.self) { try JSONDecoder().decode([ShareAddress].self, from: saved) }
        }
        for (valid, host) in [("smb://B%C3%BCcher/share", "bücher"), ("smb://[fe80::1%25en0]/share", "[fe80::1%en0]")] {
            #expect(try address(valid).key.host == host)
        }
    }

    @Test func onlyTheShareDestinationSurvivesReopeningOrClearingHistory() throws {
        let prefs = try Prefs.isolated(), center = NotificationCenter()
        let settings = ServerConnectionSettings(preferences: prefs)
        let store = NetworkShareStore(preferences: prefs, notifications: center)
        let original = try ServerConnection.url(from: "https://user:fixture-password@example.invalid/Photo%20Library?key=fixture-query#fixture-fragment").get()
        settings.remember(original)
        #expect(store.all.isEmpty)
        let share = try store.prepare(#require(ShareAddress(original)), name: "  Photos  ", editing: nil).finish()
        #expect(share.name == "Photos")
        #expect(share.address.string == "https://user@example.invalid/Photo%20Library")
        #expect(settings.recents == [share.address.string])
        let data = try #require(prefs.defaults.data(forKey: "networkShares"))
        #expect(!String(decoding: data, as: UTF8.self).contains("fixture-"))
        for index in 0..<12 {
            let item = try address("nfs://nas/Exports/\(index)")
            try store.prepare(item, name: "", editing: nil).finish()
            settings.remember(item.url)
        }
        #expect(settings.recents.count == 10 && !settings.recents.contains(share.address.string))
        settings.clearRecents()
        let reopened = NetworkShareStore(preferences: prefs, notifications: center)
        #expect(settings.recents.isEmpty && reopened.all.count == 13 && reopened.all.first == share)
        #expect(reopened.all.last?.name == "nas/Exports/11")
        let same = try reopened.prepare(share.address, name: "", editing: nil).finish()
        #expect(same == share && reopened.all.count == 13)
        #expect(reopened.forget(share))
        #expect(reopened.all.count == 12 && !reopened.all.contains(share))
        #expect(prefs.defaults.object(forKey: "remoteServers") == nil)
    }

    @Test func aStaleMountCannotUndoAnEditOrReviveARemovedShare() throws {
        let store = try NetworkShareStore.isolated()
        let first = try address("nfs://host/a"), other = try address("nfs://host/ab")
        let a = try store.prepare(first, name: "A", editing: nil).finish()
        let b = try store.prepare(other, name: "B", editing: nil).finish()
        let old = try store.prepare(first, name: "Stale", editing: a)
        let renamed = try store.prepare(first, name: "Renamed", editing: a).finish()
        #expect(renamed.id == a.id && renamed.name == "Renamed")
        #expect(throws: RemoteError.unknownServer) { try old.finish() }
        #expect(throws: RemoteError.unknownServer) { try store.prepare(first, name: "Old", editing: a) }
        #expect(throws: RemoteError.exists(b.name)) { try store.prepare(other, name: "Conflict", editing: renamed) }
        #expect(!store.forget(a))
        #expect(store.all == [renamed, b])
        let reconnect = try store.prepare(first, name: "", editing: nil)
        let edit = try store.prepare(first, name: "Late", editing: renamed)
        #expect(store.forget(renamed))
        #expect(throws: RemoteError.unknownServer) { try reconnect.finish() }
        #expect(throws: RemoteError.unknownServer) { try edit.finish() }
        #expect(store.all == [b])
    }

    @Test func aNativeChoiceCanRefineThePathButNeverChangeAnotherProfile() throws {
        let store = try NetworkShareStore.isolated()
        let host = try address("smb://nas"), files = try address("smb://nas/Files")
        let other = try address("smb://other/Files")
        let profile = try store.prepare(other, name: "Other", editing: nil).finish()
        let editing = try store.prepare(host, name: "Renamed", editing: profile)
        let chosen = try store.prepare(host, name: "Original", editing: nil).finish(files)
        #expect(chosen.address == files)
        #expect(throws: RemoteError.exists("Original")) { try editing.finish(files) }
        #expect(throws: CocoaError.self) { try store.prepare(files, name: "Wrong", editing: nil).finish(other) }
        #expect(store.all == [profile, chosen])
    }

    @Test func parallelAddsCoalesceAndUnrelatedChangesAreKept() throws {
        let store = try NetworkShareStore.isolated()
        let target = try address("smb://nas/path")
        let pending = try store.prepare(target, name: "", editing: nil)
        let winner = try store.prepare(target, name: "Original", editing: nil).finish()
        #expect(try pending.finish() == winner)
        let editing = try store.prepare(address("smb://nas/replacement"), name: "New", editing: winner)
        let second = try store.prepare(address("smb://nas/other"), name: "Other", editing: nil).finish()
        let updated = try editing.finish()
        #expect(updated.id == winner.id && store.all == [updated, second])
    }

    @Test func invalidStorageNeverTurnsAReadIntoAnOverwrite() throws {
        let prefs = try Prefs.isolated()
        let store = NetworkShareStore(preferences: prefs, notifications: NotificationCenter())
        let valid = try store.prepare(address("nfs://host/share"), name: "", editing: nil).finish()
        let pending = try store.prepare(valid.address, name: "Pending", editing: valid)
        let invalid = Data(#"[{"id":"00000000-0000-0000-0000-000000000001","address":"smb://a:secret@nas/share"}]"#.utf8)
        for bytes in [invalid, Data("invalid".utf8), try JSONEncoder().encode([valid, valid])] {
            prefs.defaults.set(bytes, forKey: "networkShares")
            #expect(store.all.isEmpty)
            #expect(!store.forget(valid))
            #expect(throws: CocoaError.self) { try store.prepare(valid.address, name: "", editing: nil) }
            #expect(throws: CocoaError.self) { try pending.finish() }
            #expect(prefs.defaults.data(forKey: "networkShares") == bytes)
        }
    }
}
