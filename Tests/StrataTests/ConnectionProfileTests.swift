import AppKit
import Testing
@testable import Strata
@testable import StrataConnections

struct ConnectionProfileTests {
    @Test func aLiteralPercentEscapeInTheLoginDoesNotSelectAnotherAccount() throws {
        let address = "user%2540example.com@fixture.invalid"
        let ftp = try RemoteServer.ftpProfile(address: address, protection: .explicit, name: "", start: "", editing: nil)
        let sftp = try RemoteServer.sftpProfile(address: address, name: "", startFolder: "", editing: nil, saved: [])
        #expect(ftp.user == "user%40example.com" && ftp.address == "ftpes://" + address)
        #expect(sftp.user == "user%40example.com" && sftp.address == "sftp://" + address)
        let other = "user%40example.com@fixture.invalid"
        let otherFTP = try RemoteServer.ftpProfile(address: other, protection: .explicit, name: "", start: "", editing: nil, saved: [ftp])
        let otherSFTP = try RemoteServer.sftpProfile(address: other, name: "", startFolder: "", editing: nil, saved: [sftp])
        #expect(otherFTP.id != ftp.id && otherSFTP.id != sftp.id)
    }

    @Test func anInvalidLoginNeverUsesAnonymousFTPOrTheDefaultSSHAccount() throws {
        for login in ["", "bad%ff", "bad%00", "bad%0d", "bad%0a", "bad%20name", "bad%3Aname", "-option",
                      "bad%2Fname", "bad%5Cname", "bad%24name", String(repeating: "a", count: 129)] {
            let address = login + "@fixture.invalid"
            #expect(RemoteServer.sftp(from: address) == .failure(.user))
            #expect(throws: RemoteServer.Problem.user) {
                try RemoteServer.ftpProfile(address: address, protection: .explicit, name: "", start: "", editing: nil)
            }
        }
        #expect(try RemoteServer.sftp(from: "fixture.invalid").get().user == nil)
        #expect(try RemoteServer.ftpProfile(address: "fixture.invalid", protection: .explicit, name: "", start: "", editing: nil).user == nil)
    }

    @Test func aStartFolderKeepsItsServerSpellingFromTheAddressAndTheFolderField() throws {
        let host = "fixture.invalid", path = "/\u{301}folder"
        let fromAddress = try RemoteServer.sftpProfile(address: host + path, name: "", startFolder: "", editing: nil, saved: [])
        let fromField = try RemoteServer.sftpProfile(address: host, name: "", startFolder: path, editing: nil, saved: [])
        let ftp = try RemoteServer.ftpProfile(address: host, protection: .explicit, name: "", start: path, editing: nil)
        #expect(fromAddress.host == host && fromAddress.path == path)
        #expect(fromField.address == "sftp://" + host + path)
        #expect(ftp.address == "ftpes://" + host + path)
        for invalid in ["/.." + path, "/a/." + path] {
            #expect(throws: RemoteServer.Problem.path) {
                try RemoteServer.sftpProfile(address: host, name: "", startFolder: invalid, editing: nil, saved: [])
            }
            #expect(throws: RemoteServer.Problem.path) {
                try RemoteServer.ftpProfile(address: host, protection: .explicit, name: "", start: invalid, editing: nil)
            }
        }
    }

    @Test func anotherSpellingOfTheStartFolderDoesNotReuseASavedProfile() throws {
        let saved = try RemoteServer.sftpProfile(address: "fixture.invalid", name: "", startFolder: "/Café", editing: nil, saved: [])
        let typed = try RemoteServer.sftpProfile(address: "fixture.invalid", name: "", startFolder: "/Cafe\u{301}", editing: nil, saved: [saved])
        #expect(typed.id != saved.id)
    }

    @Test func namedProfilesPreserveAliasesPortsAndExplicitStartFolders() throws {
        func profile(_ address: String, _ name: String, _ folder: String, editing: RemoteServer? = nil,
                     saved: [RemoteServer] = []) throws -> RemoteServer {
            try RemoteServer.sftpProfile(address: address, name: name, startFolder: folder, editing: editing, saved: saved)
        }
        let a = try profile("release-alias", "Production", "/srv/site")
        let b = try profile("release-alias", "Staging", "/srv/site", saved: [a])
        #expect(a.id != b.id && a.host == "release-alias" && a.name == "Production")
        #expect(a.sshArguments.suffix(4) == ["-s", "--", "release-alias", "sftp"])
        #expect(try profile("release-alias", "Production", "/srv/site", saved: [b, a]).id == a.id)
        #expect(try profile("release-alias", "", "/srv/site", saved: [a, b]).id != a.id)
        let edited = try profile("sftp://dev@release-alias:2222", "New name", "/", editing: a)
        #expect(edited.id == a.id && edited.port == 2222 && edited.user == "dev" && edited.path == "/")
        #expect(try profile("sftp://dev@release-alias:2222/from-url", "", "").path == "/from-url")
        #expect(throws: RemoteServer.Problem.path) { try profile("release-alias", "", "../sibling") }
        #expect(throws: RemoteServer.Problem.path) { try profile("release-alias", "", "/a/../sibling") }
        #expect(throws: RemoteServer.Problem.path) { try profile("sftp://dev@release-alias/a/../sibling", "", "") }
        let restored = try JSONDecoder().decode(RemoteServer.self, from: JSONEncoder().encode(edited))
        #expect(restored == edited)
    }

    @Test func nativeManagerUsesItsWindowServerStoreAndDropsAReplacedSelection() throws {
        let tree = try TestTree()
        let first = try PreviewEnvironment(tree, windows: .headless)
        let other = try PreviewEnvironment(tree, windows: .headless)
        let manager = ConnectionsController(remote: first.services.remote, editor: { _ in nil }, open: { _ in })
        _ = manager.view
        let table = NSTableView()
        let server = try RemoteServer.sftp(from: "test-alias").get()
        try other.services.remote.servers.save(server)
        #expect(manager.numberOfRows(in: table) == 0)
        try first.services.remote.servers.save(server)
        #expect(manager.numberOfRows(in: table) == 1)
        let name = NSTableColumn(identifier: .init("name"))
        #expect(manager.tableView(table, objectValueFor: name, row: 0) as? String == "test-alias")
        var updated = server
        updated.name = "Renamed"
        try first.services.remote.servers.save(updated)
        #expect(manager.tableView(table, objectValueFor: name, row: 0) as? String == "Renamed")
        #expect(!first.services.remote.servers.forget(server))
        #expect(manager.tableView(table, objectValueFor: name, row: 10) == nil)
    }
}
