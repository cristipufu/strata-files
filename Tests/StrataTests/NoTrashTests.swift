import Foundation
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

struct NoTrashTests {
    private func trashFailure(underlying status: Int?, code: CocoaError.Code = .fileWriteUnknown) -> CocoaError {
        var info: [String: Any] = [:]
        if let status { info[NSUnderlyingErrorKey] = NSError(domain: NSOSStatusErrorDomain, code: status) }
        return CocoaError(code, userInfo: info)
    }

    @Test func aDiskWhoseTrashPathIsAFileHasNoTrash() {
        #expect(FileOps.NoTrash.explains(trashFailure(underlying: Int(errFSNotAFolder))))
        #expect(FileOps.NoTrash.explains(trashFailure(underlying: nil, code: .featureUnsupported)))
    }

    @Test func otherTrashFailuresAreNotAnExcuseToDelete() {
        #expect(!FileOps.NoTrash.explains(trashFailure(underlying: nil)))
        #expect(!FileOps.NoTrash.explains(trashFailure(underlying: Int(errFSNotAFolder) + 1)))
        #expect(!FileOps.NoTrash.explains(CocoaError(.fileWriteNoPermission)))
        let wrongDomain = CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(errFSNotAFolder))])
        #expect(!FileOps.NoTrash.explains(wrongDomain))
    }

    @Test func aFileWhereTheTrashFolderBelongsOffersDeleteImmediatelyAndChangesNothing() async throws {
        let volume = try await ScratchVolume.make()
        let environment = try IndependentEnvironment()
        let history = environment.services.files.history
        do {
            let marker = volume.url(".Trashes")
            try Data("1234".utf8).write(to: marker)
            let chosen = volume.url("chosen.txt"), sibling = volume.url("chosen.txt.bak")
            try Data("a".utf8).write(to: chosen)
            try Data("b".utf8).write(to: sibling)
            let undo = UndoManager()
            do {
                try await FileOps.trashInBackground([chosen], undo: undo, copies: environment.services.copies, history: history)
                Issue.record("A disk with no Trash folder must not report the move as done.")
            } catch let noTrash as FileOps.NoTrash {
                #expect(noTrash.urls == [chosen])
            }
            #expect(history.entries.isEmpty && !undo.canUndo)
            #expect(try Data(contentsOf: chosen) == Data("a".utf8))
            #expect(try Data(contentsOf: sibling) == Data("b".utf8))
            #expect(try Data(contentsOf: marker) == Data("1234".utf8))
        } catch {
            await volume.eject()
            withExtendedLifetime(environment) {}
            throw error
        }
        await volume.eject()
        withExtendedLifetime(environment) {}
    }
}
