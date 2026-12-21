import Foundation
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

struct FolderNoticeTests {
    @Test func theShortNoticeIdentifiesTheConnectionEvenWhenTwoPanesShowBuckets() throws {
        let tree = try TestTree("plain/")
        let containers = ContainerCopyStore(root: tree.url("containers"))
        let examples: [(RemoteServer.Kind, RemoteServer.FTPProtection?, String)] = [
            (.sftp, nil, "SFTP"), (.ftp, .explicit, "FTPS"), (.ftp, .implicit, "FTPS"), (.ftp, .plain, "FTP"),
            (.s3, nil, "S3"), (.azure, nil, "Azure Blob"), (.googleStorage, nil, "GCS"),
        ]
        for (kind, protection, label) in examples {
            let server = RemoteServer(id: UUID().uuidString, kind: kind, name: "Photos", host: "photos.invalid",
                                      bucket: kind.isObjectStorage ? "photos" : nil, ftpProtection: protection)
            let servers = RemoteCopyStore(root: tree.url("Servers"), server: { $0 == server.id ? server : nil })
            let notice = try #require(FolderNotice.over(servers.top(of: server.id), containers: containers, servers: servers))
            #expect(notice.shortText == label && notice.action == .disconnect(server))
        }
    }

    @Test func aCopysNoticeSaysWhatItIsAndItsButtonActsOnThatCopy() throws {
        let tree = try TestTree("plain/")
        let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Fixture", host: "fixture.invalid")
        let servers = RemoteCopyStore(root: tree.url("Servers"), server: { $0 == server.id ? server : nil })
        let containers = ContainerCopyStore(root: tree.url("containers"))
        let engine = ContainerEngine(socket: "/tmp/strata-test.sock", name: "Docker", apiVersion: "1.41")
        let engineFolder = try containers.prepare(engine)

        #expect(FolderNotice.over(tree.url("plain"), containers: containers, servers: servers) == nil)
        let onServer = try #require(FolderNotice.over(servers.top(of: server.id).appending(path: "srv"), containers: containers, servers: servers))
        #expect(onServer.action == .disconnect(server))
        #expect(onServer.text.contains("Fixture"))
        let failedListing = FolderNotice.problem("Offline", in: servers.top(of: server.id), servers: servers)
        #expect(failedListing.button == String(localized: "Reload") && failedListing.action == .tryAgain(servers.top(of: server.id)))
        #expect(FolderNotice.problem("Offline", in: engineFolder, servers: servers).button == String(localized: "Try Again"))
        // Another server's ID in the same root is no server of this window's.
        #expect(FolderNotice.over(servers.top(of: UUID().uuidString), containers: containers, servers: servers) == nil)
        let engineNotice = try #require(FolderNotice.over(engineFolder, containers: containers, servers: servers))
        #expect(engineNotice.action == .reload)
        #expect(engineNotice.text.contains("Docker"))
        withExtendedLifetime(tree) {}
    }

    @Test func overATrashOnlyOtherDisksTrashesThatHoldSomethingAreNamed() {
        let shown = URL(filePath: "/Users/fixture/.Trash", directoryHint: .isDirectory)
        let backup = URL(filePath: "/Volumes/Backup/.Trashes/501", directoryHint: .isDirectory)
        let photos = URL(filePath: "/Volumes/Photos/.Trashes/501", directoryHint: .isDirectory)
        let empty = URL(filePath: "/Volumes/Empty/.Trashes/501", directoryHint: .isDirectory)
        let home = Trash.Contents(folder: shown, disk: "Macintosh HD", count: 4)

        #expect(FolderNotice.otherTrashes([], besides: shown) == nil)
        #expect(FolderNotice.otherTrashes([home, Trash.Contents(folder: empty, disk: "Empty", count: 0)], besides: shown) == nil)
        let one = FolderNotice.otherTrashes([home, Trash.Contents(folder: backup, disk: "Backup", count: 3)], besides: shown)
        #expect(one?.action == .show(backup))
        #expect(one?.text.contains("Backup") == true && one?.text.contains("Macintosh HD") == false)
        let two = FolderNotice.otherTrashes([Trash.Contents(folder: photos, disk: "Photos", count: 2), home,
                                             Trash.Contents(folder: backup, disk: "Backup", count: 3)], besides: shown)
        #expect(two?.action == .show(photos))
        #expect(two?.text.contains("Photos") == true && two?.text.contains("Backup") == true)
    }
}
