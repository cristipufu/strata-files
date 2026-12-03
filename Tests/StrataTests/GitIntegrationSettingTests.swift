import Foundation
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
}
