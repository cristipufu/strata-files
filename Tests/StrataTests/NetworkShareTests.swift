import AppKit
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

/// The native controls, notifications, stores and window routing are real. No test mounts a server.
@MainActor struct NetworkShareTests {
    private func views<T: NSView>(_ view: NSView, of type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views($0, of: type) }
    }

    private func address(_ string: String = "nfs://nas.example.invalid/export") throws -> ShareAddress {
        try #require(ShareAddress(ServerConnection.url(from: string).get()))
    }

    private func manager(_ services: BrowserServices, open: @escaping (SavedConnection) -> Void = { _ in }) -> ConnectionsController {
        let manager = ConnectionsController(remote: services.remote, editor: { _ in nil }, open: open)
        _ = manager.view
        return manager
    }

    private func submit(_ sheet: ConnectToServerController, address: String, name: String) throws {
        let field = try #require(views(sheet.view, of: NSComboBox.self).first)
        let fields = views(sheet.view, of: NSTextField.self).filter { $0 !== field && $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
        let profileName = try #require(fields.first)
        #expect(fields.count == 1)
        let button = try #require(views(sheet.view, of: NSButton.self).first { $0.action == NSSelectorFromString("connect:") })
        field.stringValue = address
        profileName.stringValue = name
        try #require(button.sendAction(button.action, to: button.target))
    }

    @Test func shareSheetsFitTheNameAndWrappedHintOnFirstLayout() throws {
        _ = NSApplication.shared
        let environment = try IndependentEnvironment(readPlaces: { _ in .init() })
        defer { withExtendedLifetime(environment) {} }
        let services = environment.services, remote = services.remote
        let profile = try remote.shares.prepare(address(), name: "Projects", editing: nil).finish()
        services.connectionSettings.remember(profile.address.url)
        for editing: SavedConnection? in [nil, .share(profile)] {
            let sheet = ConnectToServerController(editing: editing, settings: services.connectionSettings, shares: remote.shares,
                                                  mounts: ServerMountSession(mounter: remote.mounter), connections: remote.connections, sshHosts: { [] })
            let view = sheet.view
            let firstSize = view.fittingSize
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: firstSize), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.contentView = view
            defer { window.contentView = nil }
            view.layoutSubtreeIfNeeded()
            let fields = views(view, of: NSTextField.self).filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
            #expect(fields.count == 2)
            for field in fields {
                #expect(field.bounds.height >= field.intrinsicContentSize.height)
                #expect(view.bounds.contains(field.convert(field.bounds, to: view)))
            }
            #expect(firstSize.height >= view.fittingSize.height)
        }
    }

    @Test(arguments: ["https", "http"]) func aNewWebDAVAddressMovesToItsOwnFormInsteadOfMounting(scheme: String) throws {
        _ = NSApplication.shared
        let environment = try IndependentEnvironment(readPlaces: { _ in .init() })
        defer { withExtendedLifetime(environment) {} }
        let services = environment.services, remote = services.remote
        let session = ServerMountSession(mounter: remote.mounter)
        let sheet = ConnectToServerController(settings: services.connectionSettings, shares: remote.shares, mounts: session,
                                              connections: remote.connections, sshHosts: { [] })
        let source = "\(scheme)://nas.example.invalid/dav"
        try submit(sheet, address: source, name: "Team")
        #expect(session.task == nil && remote.shares.all.isEmpty && remote.servers.all.isEmpty)
        #expect(services.connectionSettings.kind == .webdav && services.connectionSettings.recents.isEmpty)
        #expect(views(sheet.view, of: NSComboBox.self).first?.stringValue == source)
        #expect(views(sheet.view, of: NSTextField.self).contains { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == "Team" })
        #expect(views(sheet.view, of: NSSecureTextField.self).contains { !$0.isHiddenOrHasHiddenAncestor })
    }

    @Test(arguments: ["nfs", "smb", "afp", "cifs"])
    func successfulMountSavesTheShareAndOpensItsFolder(scheme: String) async throws {
        _ = NSApplication.shared
        let directories = try TestTree("Exports/")
        let destination = directories.url("Exports")
        let fixture = try IndependentEnvironment(readPlaces: { _ in .init() }, mounter: ServerMounter { _, _ in .success(destination) })
        defer { withExtendedLifetime((directories, fixture)) {} }
        let services = fixture.services, remote = services.remote
        let connections = manager(services)
        let table = try #require(views(connections.view, of: NSTableView.self).first)
        let session = ServerMountSession(mounter: remote.mounter)
        let sheet = ConnectToServerController(settings: services.connectionSettings, shares: remote.shares, mounts: session,
                                              connections: remote.connections, sshHosts: { [] })
        let source = "\(scheme)://nas.example.invalid/Exports"
        var opened: [URL] = []
        sheet.onServer = { _ in Issue.record("A mount started a provider session") }
        sheet.onConnected = { mounted in
            #expect(remote.shares.all.map(\.address.string) == [source])
            #expect(table.numberOfRows == 1)
            opened.append(mounted)
        }
        try submit(sheet, address: source, name: "Team")
        let work = try #require(session.task)
        await work.value
        #expect(opened == [destination])
        #expect(services.connectionSettings.recents == [source])
        #expect(remote.servers.all.isEmpty && remote.status.connected.isEmpty)
        let saved = try #require(remote.shares.all.first)
        #expect(saved.name == "Team")
        #expect(connections.tableView(table, objectValueFor: table.tableColumns.first, row: 0) as? String == "Team")
        #expect(connections.tableView(table, objectValueFor: table.tableColumns.last, row: 0) as? String == source)
        services.connectionSettings.clearRecents()
        let reopened = try IndependentEnvironment(preferences: fixture.preferences, readPlaces: { _ in .init() })
        defer { withExtendedLifetime(reopened) {} }
        #expect(reopened.services.connectionSettings.recents.isEmpty)
        #expect(reopened.services.remote.shares.all == [saved])
        let sidebar = SidebarViewController(services: reopened.services)
        _ = sidebar.view
        let row = try #require(sidebar.sections.first { $0.id == "servers" }?.items.first)
        #expect(row.target == .share(saved) && row.title == "Team" && row.help == source && row.url == nil)
        #expect(directories.snapshot() == ["Exports/"])
    }

    @Test func aFailedOrSupersededEditKeepsTheOriginalAndAnOfflineRenameNeedsNoLogin() async throws {
        let driver = ControlledServerMounts()
        let environment = try IndependentEnvironment(readPlaces: { _ in .init() }, mounter: driver.mounter)
        defer { withExtendedLifetime(environment) {} }
        let services = environment.services, remote = services.remote
        let first = try remote.shares.prepare(address(), name: "Public", editing: nil).finish()
        let owner = ServerMountSession(mounter: remote.mounter)
        let editing = ConnectToServerController(editing: .share(first), settings: services.connectionSettings, shares: remote.shares,
                                                mounts: owner, connections: remote.connections, sshHosts: { [] })
        var opened: [URL] = []
        editing.onConnected = { opened.append($0) }
        #expect(views(editing.view, of: NSComboBox.self).first?.stringValue == first.address.string)
        #expect(views(editing.view, of: NSSegmentedControl.self).first?.isHidden == true)
        let other = "nfs://nas.example.invalid/replacement"
        try submit(editing, address: other, name: "Changed")
        let failed = try #require(owner.task)
        await driver.waitForStarts(1)
        await driver.finish(0, .failure(.init(message: "Test failure")))
        await failed.value
        #expect(remote.shares.all == [first] && services.connectionSettings.recents.isEmpty && opened.isEmpty)
        try submit(editing, address: other, name: "Changed")
        let late = try #require(owner.task)
        await driver.waitForStarts(2)
        let rename = ConnectToServerController(editing: .share(first), settings: services.connectionSettings, shares: remote.shares,
                                               mounts: ServerMountSession(mounter: .unavailable), connections: remote.connections, sshHosts: { [] })
        try submit(rename, address: first.address.string, name: "Renamed")
        let renamed = try #require(remote.shares.all.first)
        #expect(renamed.id == first.id && renamed.name == "Renamed")
        await driver.finish(1, .success(environment.state.root))
        await late.value
        #expect(remote.shares.all == [renamed] && opened.isEmpty && services.connectionSettings.recents.isEmpty)
        try submit(editing, address: other, name: "Old")
        #expect(owner.task == nil)
        #expect(await driver.addresses.count == 2)
    }

    @Test func aProfileRemovedDuringPublicationCannotOpenOrReachRecents() async throws {
        let destination = URL(filePath: "/Volumes/Removed", directoryHint: .isDirectory)
        let environment = try IndependentEnvironment(readPlaces: { _ in .init() }, mounter: ServerMounter { _, _ in .success(destination) })
        defer { withExtendedLifetime(environment) {} }
        let services = environment.services, remote = services.remote
        let session = ServerMountSession(mounter: remote.mounter)
        let sheet = ConnectToServerController(settings: services.connectionSettings, shares: remote.shares, mounts: session,
                                              connections: remote.connections, sshHosts: { [] })
        sheet.onConnected = { _ in Issue.record("Opened a forgotten share") }
        let button = try #require(views(sheet.view, of: NSButton.self).first { $0.action == NSSelectorFromString("connect:") })
        let token = remote.notifications.addObserver(forName: .networkSharesChanged, object: remote.shares, queue: nil) { _ in
            MainActor.assumeIsolated {
                guard let share = remote.shares.all.first else { return }
                #expect(!button.isEnabled)
                #expect(remote.shares.forget(share))
            }
        }
        defer { remote.notifications.removeObserver(token) }
        try submit(sheet, address: address().string, name: "Transient")
        await (try #require(session.task)).value
        #expect(remote.shares.all.isEmpty && services.connectionSettings.recents.isEmpty)
        #expect(button.isEnabled && !session.isConnecting)
        withExtendedLifetime(sheet) {}
    }

    @Test func managerKeepsProfileTypesAndEnvironmentSeparateEvenWithTheSameID() throws {
        let env = try IndependentEnvironment(readPlaces: { _ in .init() })
        let peer = try IndependentEnvironment(readPlaces: { _ in .init() })
        defer { withExtendedLifetime((env, peer)) {} }
        let store = env.services.remote.shares
        let share = try store.prepare(address(), name: "Files", editing: nil).finish()
        let server = RemoteServer(id: share.id.uuidString, kind: .sftp, name: "Shell", host: "fixture.invalid")
        var requests: [SavedConnection] = []
        let controller = manager(env.services) { requests.append($0) }
        let other = manager(peer.services)
        let table = try #require(views(controller.view, of: NSTableView.self).first)
        let connect = try #require(views(controller.view, of: NSButton.self).first { $0.action == NSSelectorFromString("connectSelected") })
        table.selectRowIndexes([0], byExtendingSelection: false)
        try env.services.remote.servers.save(server)
        #expect(table.numberOfRows == 2 && table.selectedRow == 1)
        #expect(other.numberOfRows(in: table) == 0)
        #expect(connect.sendAction(connect.action, to: connect.target))
        #expect(requests == [.share(share)])
        #expect(store.forget(share))
        #expect(table.numberOfRows == 1 && table.selectedRow == -1)
        #expect(env.services.remote.servers.all == [server])
        #expect(peer.services.remote.shares.all.isEmpty)
    }

    @Test func aHostOnlyMountRemembersTheSelectedShareWithoutChangingTheEndpoint() async throws {
        let target = URL(filePath: "/Volumes/Chosen", directoryHint: .isDirectory)
        let requested = try address("smb://user@files:1445")
        let resolved = try address("smb://files/Project%20A")
        let mounter = ServerMounter(remountAddress: { _ in resolved.url }, mount: { _, _ in .success(target) })
        let result = try #require(await mounter.open(requested.url))
        let actual = try result.get()
        #expect(actual.folder == target && actual.address.string == "smb://user@files:1445/Project%20A")
        for value in ["smb://other/Project", "smb://user@files:1446/Project", "smb://admin@files/Project", "afp://files/Project"] {
            let mismatch = try address(value)
            let mounter = ServerMounter(remountAddress: { _ in mismatch.url }, mount: { _, _ in .success(target) })
            let response = try #require(await mounter.open(requested.url))
            #expect(try response.get().address == requested)
        }
    }

    @Test func reconnectRechecksTheExistingVolumeAndAcceptsANewMountPoint() async throws {
        let tree = try TestTree("original/", "replacement/")
        let old = tree.url("original"), new = tree.url("replacement")
        let endpoint = try address(), other = try address("nfs://nas.example.invalid/EXPORT")
        for current in [endpoint.url, other.url, nil] {
            let mounter = ServerMounter(remountAddress: { _ in current }, mount: { address, _ in
                #expect(address == endpoint.url && current != endpoint.url)
                return .success(new)
            })
            let environment = try IndependentEnvironment(readPlaces: { _ in .init() }, mounter: mounter)
            defer { withExtendedLifetime(environment) {} }
            let remote = environment.services.remote
            let profile = try remote.shares.prepare(endpoint, name: "", editing: nil).finish()
            let opened = try await remote.open(profile, mountedAt: old)
            #expect(opened == (current == endpoint.url ? old : new))
        }
        #expect(tree.snapshot() == ["original/", "replacement/"])
    }

    @Test func workspaceRestoreUsesItsOwnMounterAndRefreshesOnlyNewMounts() async throws {
        _ = NSApplication.shared
        let tree = try TestTree("already/", "new/")
        let previous = tree.url("already"), fresh = tree.url("new")
        let existing = try address(), missing = try address("smb://nas.example.invalid/missing")
        let denied = try address("https://nas.example.invalid/denied")
        let mounter = ServerMounter(findMounted: { $0 == existing.url ? previous : nil }, mount: { url, _ in
            if url == denied.url { return .failure(.init(message: "Rejected")) }
            #expect(url == missing.url)
            return .success(fresh)
        })
        let environment = try IndependentEnvironment(readPlaces: { _ in .init() }, mounter: mounter)
        let sheet = WorkspaceConnectController()
        let result = await environment.services.workspaces.mountShares(
            ["/a": existing.string, "/b": missing.string, "/c": denied.string], showing: sheet)
        #expect(result.mounted == ["/a": previous.path, "/b": fresh.path])
        #expect(result.mountedNow == ["/b"])
        #expect(result.problems.count == 1 && result.problems.first?.contains("Rejected") == true)
        #expect(!sheet.isCancelled && sheet.onCancel == nil)
        #expect(environment.services.remote.shares.all.isEmpty && environment.services.connectionSettings.recents.isEmpty)
    }

    @Test func cancellingWorkspaceLookupNeverStartsLoginOrOpensALateMount() async throws {
        _ = NSApplication.shared
        let first = try address(), next = try address("smb://nas.example.invalid/next")
        let mounted = URL(filePath: "/Volumes/Existing", directoryHint: .isDirectory)
        for reply: ServerMounter.Result in [nil, .success(mounted)] {
            let lookup = ControlledServerMounts()
            let mounter = ServerMounter(findMounted: { url in
                guard url == first.url else {
                    Issue.record("Started a second lookup after cancellation")
                    return nil
                }
                return try? await lookup.response(for: url)?.get()
            }, mount: { _, _ in
                Issue.record("Started a login after cancellation")
                return nil
            })
            let environment = try IndependentEnvironment(readPlaces: { _ in .init() }, mounter: mounter)
            let sheet = WorkspaceConnectController()
            let cancel = try #require(views(sheet.view, of: NSButton.self).first)
            let work = Task {
                await environment.services.workspaces.mountShares(["/a": first.string, "/b": next.string], showing: sheet)
            }
            await lookup.waitForStarts(1)
            #expect(cancel.sendAction(cancel.action, to: cancel.target))
            await lookup.finish(0, reply)
            let result = await work.value
            #expect(sheet.isCancelled && sheet.onCancel == nil)
            #expect(await lookup.cancelled == [0: true])
            #expect(result.mounted.isEmpty && result.mountedNow.isEmpty && result.problems.isEmpty)
        }
    }

    @Test func closingWorkspaceProgressCancelsOnlyItsOwnMount() async throws {
        _ = NSApplication.shared
        let driver = ControlledServerMounts(), endpoint = try address()
        let mounted = URL(filePath: "/Volumes/Shared", directoryHint: .isDirectory)
        let sheet = WorkspaceConnectController()
        sheet.show(endpoint.string)
        let workspace = Task { await sheet.mount(endpoint.url, using: driver.mounter) }
        await driver.waitForStarts(1)
        let independent = Task { await driver.mounter.open(endpoint.url) }
        await driver.waitForStarts(2)
        sheet.viewWillDisappear()
        await driver.finish(0, .success(mounted))
        await driver.finish(1, .success(mounted))
        #expect(await workspace.value == nil)
        #expect(try await independent.value?.get().folder == mounted)
        #expect(await driver.cancelled == [0: true, 1: false])
        #expect(sheet.isCancelled && sheet.onCancel == nil)
    }
}
