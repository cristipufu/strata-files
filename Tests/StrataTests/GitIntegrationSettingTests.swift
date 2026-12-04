import Foundation
import StrataArchives
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

/// Git integration can be turned off: no repository is looked for, no status runs, nothing is watched, and what was
/// known is forgotten until it's turned on again.
@MainActor struct GitIntegrationSettingTests {
    @Test func theSettingIsOnUnlessTurnedOffAndSaysWhenItChanges() throws {
        let preferences = try Prefs.isolated()
        var notices = 0
        let observer = preferences.notifications.addObserver(forName: .gitIntegrationChanged, object: preferences, queue: nil) { _ in
            MainActor.assumeIsolated { notices += 1 }
        }
        defer { preferences.notifications.removeObserver(observer) }
        #expect(preferences.gitIntegration)
        preferences.gitIntegration = true
        #expect(notices == 0)
        preferences.gitIntegration = false
        #expect(!preferences.gitIntegration && notices == 1)
        let reopened = Prefs(defaults: try #require(UserDefaults(suiteName: preferences.domainName)), domainName: preferences.domainName)
        #expect(!reopened.gitIntegration)
        preferences.gitIntegration = true
        #expect(preferences.gitIntegration && notices == 2)
    }

    @Test func aWindowsStoreFollowsItsOwnSetting() throws {
        let first = try IndependentEnvironment(), second = try IndependentEnvironment()
        first.services.git.isEnabled = true
        second.services.git.isEnabled = true
        first.preferences.gitIntegration = false
        #expect(!first.services.git.isEnabled && second.services.git.isEnabled == true)
        first.preferences.gitIntegration = true
        #expect(first.services.git.isEnabled == GitRunner.isAvailable)
    }

    @Test func releasingTheEnvironmentStopsItsPreferenceObservation() throws {
        let preferences = try Prefs.isolated()
        let store = GitStatusStore(isEnabled: true)
        var environment: IndependentEnvironment? = try IndependentEnvironment(preferences: preferences, git: store)
        try #require(environment?.services.git === store)
        environment = nil
        store.isEnabled = true
        preferences.gitIntegration = false
        #expect(store.isEnabled)
    }

    @Test func aStoreMadeBeforeThePreferencesWereReadStartsAsTheySayNotOnlyOnceTheyChange() throws {
        guard GitRunner.isAvailable else { return }
        // As the application's: the store exists and is on before anyone asks the preferences.
        let off = try Prefs.isolated()
        off.gitIntegration = false
        let store = GitStatusStore(isEnabled: true)
        let disabled = try IndependentEnvironment(preferences: off, git: store)
        defer { withExtendedLifetime(disabled) {} }
        #expect(!store.isEnabled)
        off.gitIntegration = true
        #expect(store.isEnabled)

        let on = try IndependentEnvironment(preferences: Prefs.isolated(), git: GitStatusStore(isEnabled: false))
        defer { withExtendedLifetime(on) {} }
        #expect(on.services.git.isEnabled)
    }

    @Test func aStoreTurnedOffFindsNothingAndForgetsWhatItKnew() async throws {
        let tree = try TestTree("repo/.git/HEAD", "repo/src/")
        let store = GitStatusStore(isEnabled: true)
        let src = tree.url("repo/src")
        #expect(await store.repositoryFound(containing: src) != nil)
        var notices = 0
        let observer = NotificationCenter.default.addObserver(forName: .gitIntegrationDidChange, object: store, queue: nil) { _ in
            MainActor.assumeIsolated { notices += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        store.isEnabled = false
        #expect(notices == 1)
        #expect(store.repository(containing: src) == nil)
        #expect(await store.repositoryFound(containing: src) == nil)
        #expect(await store.observe(src) == nil)
        store.isEnabled = false
        #expect(notices == 1)

        store.isEnabled = true
        #expect(notices == 2)
        #expect(await store.repositoryFound(containing: src) != nil)
        #expect(tree.snapshot() == ["repo/", "repo/.git/", "repo/.git/HEAD", "repo/src/"])
    }

    @Test func projectCleanupOffersNothingWhileGitCannotSayWhatItTracks() async throws {
        guard GitRunner.isAvailable else { return }
        let tree = try TestTree("package.json", "node_modules/", "node_modules/x/")
        let on = await ProjectInfo.load(for: tree.root, store: GitStatusStore(isEnabled: true), measuresArtifacts: false)
        #expect(on?.artifacts.map(\.name).isEmpty == false)
        let off = await ProjectInfo.load(for: tree.root, store: GitStatusStore(isEnabled: false), measuresArtifacts: false)
        #expect(off?.artifacts.isEmpty == true && off?.git == nil)
        #expect(tree.snapshot() == ["node_modules/", "node_modules/x/", "package.json"])
    }
    @Test(arguments: [false, true])
    func aLateWatcherCannotSurviveCancellationOrAnIntegrationChange(toggle: Bool) async throws {
        let tree = try TestTree("repo/.git/HEAD")
        let gate = PreviewReadGate<Void>()
        let store = GitStatusStore(isEnabled: true, readFilter: { repository in
            _ = try? await gate.read()
            return await GitEventFilter.read(repository)
        })
        let task = Task { await store.observe(tree.url("repo")) }
        await gate.waitUntilStarted()
        if toggle {
            store.isEnabled = false
            store.isEnabled = true
        } else {
            task.cancel()
        }
        gate.finish(.success(()))
        #expect(await task.value == nil)
        #expect(!store.isWatching(root: tree.url("repo")))
        #expect(store.completedRuns == 0)
    }

    @Test func releasingAnOldObservationKeepsTheReplacementWatched() async throws {
        let tree = try TestTree("repo/.git/HEAD")
        let root = tree.url("repo")
        let store = GitStatusStore(isEnabled: true)
        var old = await store.observe(root)
        try #require(old?.isWatching == true)
        store.isEnabled = false
        store.isEnabled = true
        var current = await store.observe(root)
        try #require(current?.isWatching == true)
        #expect(old?.isWatching == false)
        old = nil
        #expect(current?.isWatching == true)
        current = nil
        #expect(!store.isWatching(root: root))
    }

    @Test func aStatusFromBeforeTheSwitchCannotReachItsWaiterOrCache() async throws {
        let tree = try TestTree("repo/.git/HEAD")
        let root = tree.url("repo")
        let gate = PreviewReadGate<Void>()
        let store = GitStatusStore(isEnabled: true, loadStatus: { repo, mode, timeout in
            let snapshot = await GitStatusLoader.load(repo, mode: mode, timeout: timeout)
            _ = try? await gate.read()
            return snapshot
        })
        let repository = try #require(await store.repositoryFound(containing: root))
        let request = Task { await store.status(of: repository) }
        await gate.waitUntilStarted()
        store.isEnabled = false
        store.isEnabled = true
        gate.finish(.success(()))
        #expect(await request.value == nil)
        #expect(store.snapshot(for: root) == nil)
        #expect(store.completedRuns == 0)
    }

    @Test func aCleanupConfirmationRechecksGitAndEachSelectedFolder() async throws {
        let executable = try #require(GitRunner.executable)
        let tree = try TestTree("package.json", "node_modules/keep", ".next/cache", "other/keep")
        let store = GitStatusStore(isEnabled: true)
        let project = try #require(await ProjectInfo.load(for: tree.root, store: store, measuresArtifacts: false))
        let chosen = project.artifacts
        let paths = Set(chosen.flatMap(\.urls))
        try #require(paths.count == 2)
        #expect(Set(await project.confirmedCleanupURLs(chosen, store: store)) == paths)

        // The formerly ordinary project became a repository while the sheet was open.
        let root = tree.root
        for arguments in [["init", "-q"], ["add", "-f", "--", "node_modules/keep"]] {
            let result = try await ProcessRunner.run(executable, ["-C", root.path] + arguments, timeout: 10)
            try #require(result.status == 0)
        }
        #expect(await project.confirmedCleanupURLs(chosen, store: store).isEmpty)
        let next = chosen.filter { $0.name == ".next" }
        #expect(await project.confirmedCleanupURLs(next, store: store).count == 1)
        store.isEnabled = false
        #expect(await project.confirmedCleanupURLs(next, store: store).isEmpty)
        store.isEnabled = true
        #expect(await project.confirmedCleanupURLs(next, store: store).isEmpty)
        #expect(tree.text("node_modules/keep") == "node_modules/keep")
        #expect(tree.text("other/keep") == "other/keep")
    }

    @Test func aCleanupConfirmationRefusesUnreadableRepositoryMetadata() async throws {
        guard GitRunner.isAvailable else { return }
        let tree = try TestTree("package.json", "node_modules/selected")
        let store = GitStatusStore(isEnabled: true)
        let project = try #require(await ProjectInfo.load(for: tree.root, store: store, measuresArtifacts: false))
        try #require(project.artifacts.count == 1)
        try tree.add([".git -> absent"])
        #expect(await project.confirmedCleanupURLs(project.artifacts, store: store).isEmpty)
        #expect(tree.text("node_modules/selected") == "node_modules/selected")
    }

    @Test func aCleanupConfirmationRefusesAReplacementAtTheSamePath() async throws {
        let tree = try TestTree("package.json", "node_modules/selected", ".next/selected")
        let store = GitStatusStore(isEnabled: true)
        let project = try #require(await ProjectInfo.load(for: tree.root, store: store, measuresArtifacts: false))
        try #require(project.artifacts.count == 2)
        try FileManager.default.moveItem(at: tree.url("node_modules"), to: tree.url("original"))
        try tree.add(["node_modules/replacement"])
        #expect(await project.confirmedCleanupURLs(project.artifacts, store: store).isEmpty)
        #expect(tree.text("node_modules/replacement") == "node_modules/replacement")
        #expect(tree.text("original/selected") == "node_modules/selected")
        #expect(tree.text(".next/selected") == ".next/selected")
    }

    @Test func cancellingGitStopsAnAlreadyRunningCommand() async throws {
        let tree = try TestTree()
        let fifo = tree.url("input")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        let task = Task { await GitRunner.run(["hash-object", "--no-filters", "--", fifo.path], in: tree.root, timeout: 15) }
        defer { task.cancel() }
        // Opening the writer succeeds only once git has opened the reader. Keeping it open holds git inside read().
        let deadline = ContinuousClock.now + .seconds(10)
        var writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
        while writer < 0 {
            try #require(errno == ENXIO && ContinuousClock.now < deadline, "Git never opened the fixture FIFO")
            try await Task.sleep(for: .milliseconds(10))
            writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
        }
        defer { close(writer) }
        task.cancel()
        let result = await task.value
        #expect(!result.succeeded && !result.timedOut)
        try #require(fcntl(writer, F_SETNOSIGPIPE, 1) == 0)
        var byte: UInt8 = 0
        let wrote = write(writer, &byte, 1)
        let failure = errno
        #expect(wrote == -1 && failure == EPIPE)
    }

}
