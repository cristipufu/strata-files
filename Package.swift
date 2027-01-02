// swift-tools-version: 6.2
import PackageDescription

// Swift 6.3's hop-to-executor optimization drops the hop back to the caller's actor at the end of some nonisolated async
// functions (with NonisolatedNonsendingByDefault they run on their caller's actor, and must return there): code on the
// main actor that awaited one then carries on off it, and crashes (Refresh in a container's folder, after
// `LazyCopies.invalidate`). The pass is off with those compilers; the hops it would save cost nothing measurable.
#if compiler(>=6.3)
let compilerWorkarounds: [SwiftSetting] = [.unsafeFlags(["-Xllvm", "-sil-disable-pass=optimize-hop-to-executor"])]
#else
let compilerWorkarounds: [SwiftSetting] = []
#endif

let strataSwiftSettings: [SwiftSetting] = [
    .defaultIsolation(MainActor.self),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
] + compilerWorkarounds

// The app and its tests use one SQLite implementation. Mixing libsqlite3 and SQLCipher in a
// binary can bind sqlite3_open and sqlite3_key to different libraries. The table worker is separate.
let sqlCipher = Target.Dependency.product(name: "SQLCipher", package: "SQLCipher.swift")

let appOnlySources = [
    "AppDelegate+Scripting.swift",
    "AppDelegate+Trash.swift",
    "AppDelegate.swift",
    "BrowserScript.swift",
    "MainMenu.swift",
    "MainThreadWatchdog.swift",
    "MigrationFolder.swift",
    "RecoveryMaintenance.swift",
    "ShortcutStore.swift",
    "StorageMigration.swift",
    "StorageStartup.swift",
    "StrataCommand.swift",
    "Updates.swift",
]

let themeSources = [
    "Appearance.swift",
    "ColorTheme.swift",
    "ThemeCatalog.swift",
    "UserThemes.swift",
    "HeaderMaterialTint.swift",
    "NativeHeaderFillTint.swift",
    "NavigationItemTheme.swift",
    "ThemeAccessoryView.swift",
    "ThemedFormBackground.swift",
    "ThemeSurfaces.swift",
    "ToolbarBackdropTint.swift",
    "ToolbarThemeController.swift",
]

let appModelSources = [
    "ApplicationsFolders.swift",
    "ArchiveCache.swift",
    "CloudActions.swift",
    "CreatedFolders.swift",
    "FileEntry.swift",
    "LocalChildCount.swift",
    "FileKindGroup.swift",
    "DirectoryEnumeration.swift",
    "FileLayerImports.swift",
    "FileOps.swift",
    "FolderCompare.swift",
    "Frecency.swift",
    "GroupedItems.swift",
    "OperationLog.swift",
    "HistoryEntry.swift",
    "PlaceChecks.swift",
    "Places.swift",
    "Prefs.swift",
    "Privacy.swift",
    "SavedSearches.swift",
    "SelectionFolder.swift",
    "ServerConnectionSettings.swift",
    "SiblingSelection.swift",
    "TagStore.swift",
    "TagCatalog.swift",
    "FinderTagCatalogReader.swift",
    "Trash.swift",
    "TrashBatch.swift",
]

let modelSources = [
    "BookFormat.swift",
    "ChosenFile.swift",
    "Clipboard.swift",
    "CloudFolders.swift",
    "CloudStatus.swift",
    "CloudStore.swift",
    "DSStore.swift",
    "FileFootprint.swift",
    "FileIdentity.swift",
    "FileReadSource.swift",
    "FileRemoval.swift",
    "FileSnapshot.swift",
    "FileInfoEditing.swift",
    "FolderNames.swift",
    "FormatMetadata.swift",
    "GridValue.swift",
    "FolderSizer.swift",
    "ImageFileMetadata.swift",
    "LandedFiles.swift",
    "MediaDetails.swift",
    "MediaNavigation.swift",
    "MediaInfo.swift",
    "NewWindowLocation.swift",
    "OpenDirectory.swift",
    "PipeRead.swift",
    "PreviewLayout.swift",
    "RemovalVolume.swift",
    "SavedNavigation.swift",
    "SavedWindowFrame.swift",
    "SecureStorage.swift",
    "ServerConnection.swift",
    "ServerMountSession.swift",
    "ShareAddress.swift",
    "ViewSettings.swift",
    "Workspace.swift",
]

let indexSources = [
    "ContentIndexCatalog.swift",
    "ContentIndexDatabase.swift",
    "DuplicateFinder.swift",
    "FSEventsStream.swift",
    "IndexBlockReader.swift",
    "IndexByteColumn.swift",
    "IndexChanges.swift",
    "IndexColumn.swift",
    "IndexCompaction.swift",
    "IndexDeltaLog.swift",
    "IndexDatabase.swift",
    "IndexDatabaseFiles.swift",
    "IndexEventInbox.swift",
    "IndexFolderKind.swift",
    "IndexFolderListing.swift",
    "IndexFolderPrefetch.swift",
    "IndexFolderReads.swift",
    "IndexScopedSearch.swift",
    "IndexMountedVolumes.swift",
    "IndexNameCache.swift",
    "IndexHotFolders.swift",
    "IndexLossRecovery.swift",
    "IndexPersistence.swift",
    "IndexQuietWait.swift",
    "IndexRanks.swift",
    "IndexRecoveryPoints.swift",
    "IndexReconciler.swift",
    "IndexRepair.swift",
    "IndexRefresh.swift",
    "IndexScanner.swift",
    "IndexSearch.swift",
    "IndexSearchPlan.swift",
    "IndexSizes.swift",
    "IndexStore.swift",
    "IndexTopology.swift",
    "IndexWaitingTrees.swift",
    "IndexWorker.swift",
    "RankedCandidates.swift",
    "SpotlightSearch.swift",
    "LegacyIndexSnapshot.swift",
    "SearchTerms.swift",
]

let package = Package(
    name: "Strata",
    platforms: [.macOS(.v26)],
    dependencies: [
        // Both binary packages pin their framework archives by checksum.
        .package(url: "https://github.com/sqlcipher/SQLCipher.swift", exact: "4.21.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0"),
    ],
    targets: [
        .target(name: "CPreviewText", cSettings: [.unsafeFlags(["-fobjc-arc", "-fobjc-arc-exceptions"])],
                linkerSettings: [.linkedFramework("AppKit")]),
        .target(name: "CPreviewWeb", cSettings: [.unsafeFlags(["-fobjc-arc", "-fobjc-arc-exceptions"])],
                linkerSettings: [.linkedFramework("WebKit")]),
        .target(name: "CNativeReaders", cSettings: [.unsafeFlags(["-fobjc-arc", "-fobjc-arc-exceptions"])],
                linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("PDFKit"), .linkedFramework("ImageIO")]),
        .target(name: "CNativeDrawing", cSettings: [.unsafeFlags(["-fobjc-arc", "-fobjc-arc-exceptions"])],
                linkerSettings: [.linkedFramework("AppKit")]),
        .target(name: "CArchiveSandbox", linkerSettings: [.linkedFramework("CoreFoundation"), .linkedFramework("Security")]),
        .target(name: "CArchivePreview", dependencies: ["CArchiveSandbox"], linkerSettings: [.linkedLibrary("archive.2")]),
        .systemLibrary(name: "CZIPWriter"),
        // The archive service, an XPC service in the app sandboxed by its entitlement, and the worker it starts for each
        // read, which inherits that sandbox (scripts/archive-service.sh assembles and signs both). The service links only
        // CArchiveSandbox, never the parser.
        .executableTarget(
            name: "StrataArchiveService",
            dependencies: ["CArchiveSandbox"],
            exclude: ["Info.plist", "ArchiveService.entitlements"]
        ),
        .executableTarget(name: "StrataArchiveWorker", dependencies: ["CArchivePreview"], exclude: ["ArchiveWorker.entitlements"]),
        .target(name: "CFTPRead", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "CTablePreview", dependencies: ["CArchiveSandbox"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "StrataTableWorker", dependencies: ["CTablePreview"]),
        .target(name: "StrataMediaProtocol"),
        .target(name: "StrataMediaSource", dependencies: ["StrataSupport"], swiftSettings: compilerWorkarounds),
        .executableTarget(name: "StrataMediaWorker", dependencies: ["CArchiveSandbox", "StrataMediaProtocol", "StrataMediaSource"],
                          swiftSettings: compilerWorkarounds),
        .target(name: "StrataDocumentText", swiftSettings: compilerWorkarounds),
        .executableTarget(name: "StrataPDFWorker", dependencies: ["CArchiveSandbox", "CNativeReaders", "StrataSupport", "StrataDocumentText"],
                          swiftSettings: compilerWorkarounds),
        .target(name: "StrataArchiveClient", path: "Sources/StrataArchiveClient", swiftSettings: strataSwiftSettings),
        // Test and development builds reach the service through this host, inside an app built around it.
        .executableTarget(
            name: "StrataArchiveHarness",
            dependencies: ["StrataArchiveClient"],
            path: "Sources/StrataArchiveHarness",
            swiftSettings: strataSwiftSettings
        ),
        .target(
            name: "StrataSupport",
            path: "Sources/Strata/Support",
            swiftSettings: strataSwiftSettings
        ),
        .target(
            name: "StrataTheme",
            dependencies: ["StrataSupport"],
            path: "Sources/Strata/App",
            exclude: appOnlySources,
            sources: themeSources,
            resources: [.copy("Themes")],
            swiftSettings: strataSwiftSettings
        ),
        .target(
            name: "StrataModel",
            dependencies: ["StrataSupport", "StrataMediaSource", "CNativeReaders"],
            path: "Sources/Strata/Model",
            exclude: appModelSources,
            sources: modelSources,
            swiftSettings: strataSwiftSettings
        ),
        .target(
            name: "StrataArchives",
            dependencies: ["StrataSupport", "StrataModel", "StrataArchiveClient", "CNativeReaders"],
            path: "Sources/Strata/Archives",
            swiftSettings: strataSwiftSettings
        ),
        .target(
            name: "StrataPreviews",
            dependencies: ["StrataSupport", "StrataTheme", "StrataModel", "StrataArchives", "StrataMediaProtocol", "CPreviewText", "CPreviewWeb", "CNativeReaders"],
            path: "Sources/Strata/Previews",
            resources: [.copy("Mermaid"), .copy("Models"), .copy("Math")],
            swiftSettings: strataSwiftSettings
        ),
        .target(
            name: "StrataIndex",
            dependencies: ["StrataSupport", "StrataModel", sqlCipher],
            path: "Sources/Strata/Index",
            exclude: ["FileIndex.swift", "FolderSearch.swift", "NaturalQuery.swift", "LayerImports.swift"],
            sources: indexSources,
            swiftSettings: strataSwiftSettings + [.unsafeFlags(["-Xcc", "-DSQLITE_HAS_CODEC"])]
        ),
        // Selection rules, approvals, persistence and execution have no access to the interface or queue.
        .target(
            name: "StrataActions",
            dependencies: ["StrataFiles", "StrataArchives"],
            path: "Sources/Strata/Actions",
            swiftSettings: strataSwiftSettings
        ),
        // The queue owns running jobs. An external action has no transfer destination or History receipt.
        .target(
            name: "StrataQueue",
            dependencies: ["StrataFiles", "StrataArchives", "StrataActions"],
            path: "Sources/Strata/Queue",
            swiftSettings: strataSwiftSettings
        ),
        // Ask Strata (plans, the content index, summaries), project detection and cleanup, and the app's file index and
        // searches: above the file layer, below the interface.
        .target(
            name: "StrataAI",
            dependencies: ["StrataQueue", "StrataIndex", "CNativeReaders", "StrataArchiveClient", "StrataDocumentText"],
            path: "Sources/Strata/AI",
            swiftSettings: strataSwiftSettings
        ),
        .target(
            name: "StrataDev",
            dependencies: ["StrataQueue", "StrataArchives", "CNativeDrawing"],
            path: "Sources/Strata/Dev",
            swiftSettings: strataSwiftSettings
        ),
        .target(
            name: "StrataSearch",
            dependencies: ["StrataFiles", "StrataAI"],
            path: "Sources/Strata/Index",
            exclude: indexSources,
            swiftSettings: strataSwiftSettings
        ),
        // Talking to servers and container engines: their definitions and credentials, SFTP, Docker's API over its
        // socket, tar streams, and the downloads and listings their copies share.
        .target(
            name: "StrataConnections",
            dependencies: ["StrataSupport", "StrataModel"],
            path: "Sources/Strata/Connections",
            swiftSettings: strataSwiftSettings
        ),
        // The file layer: files, History, transfers, servers and containers. It names nothing of the interface.
        .target(
            name: "StrataFiles",
            dependencies: ["StrataSupport", "StrataModel", "StrataArchives", "StrataIndex",
                           "StrataArchiveClient", "StrataConnections", "CFTPRead", "CNativeReaders", "CZIPWriter", sqlCipher],
            path: "Sources/Strata",
            exclude: ["Actions", "Archives", "AI", "App", "AppUpdates", "Browser", "Connections", "Dev", "Dock", "Index", "Inspector", "main.swift",
                      "Palette", "Queue",
                      "Previewing", "Previews", "Settings", "Sidebar", "Support", "Toolbar", "Views", "Window"]
                + modelSources.map { "Model/\($0)" },
            sources: ["Transfers", "Remote", "Containers"] + appModelSources.map { "Model/\($0)" },
            swiftSettings: strataSwiftSettings
        ),
        .executableTarget(
            name: "Strata",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle"),
                "StrataSupport",
                "StrataTheme",
                "StrataModel",
                "StrataPreviews",
                "StrataArchives",
                "StrataIndex",
                "StrataFiles",
                "StrataActions",
                "StrataQueue",
                "StrataAI",
                "StrataDev",
                "StrataSearch",
            ],
            path: "Sources/Strata",
            exclude: ["Actions", "Archives", "Support", "Previews", "App/Themes", "Transfers", "Remote", "Containers", "Connections", "Queue", "AI",
                      "Dev", "Index"]
                + themeSources.map { "App/\($0)" }
                + modelSources.map { "Model/\($0)" }
                + appModelSources.map { "Model/\($0)" }
                + indexSources.map { "Index/\($0)" },
            swiftSettings: strataSwiftSettings,
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
                .linkedFramework("AppKit"),
                .linkedFramework("NetFS"),
                .linkedFramework("Quartz"),
                .linkedFramework("QuickLookThumbnailing"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        .executableTarget(
            name: "StrataCLI",
            dependencies: ["StrataSupport"],
            path: "Sources/StrataCLI",
            linkerSettings: [.linkedFramework("AppKit")]
        ),
        // The disk-write test launches this as a child process. Linking its async main into the test bundle
        // can replace the optimized Swift Testing runner's entry point.
        .executableTarget(name: "StrataIndexReplayCheck", dependencies: ["StrataIndex", "StrataModel", "StrataSupport", "IndexBenchMetrics"],
                          path: "Tests/Benchmarks/IndexReplay", swiftSettings: strataSwiftSettings),
        .target(name: "CIndexWriteTrace", dependencies: [sqlCipher], path: "benchmarks/index-writes/Trace"),
        .target(name: "IndexBenchMetrics", dependencies: ["CIndexWriteTrace"], path: "benchmarks/index-writes/Metrics", swiftSettings: strataSwiftSettings),
        .executableTarget(name: "StrataIndexWriteBench", dependencies: ["StrataIndex", "StrataModel", "StrataSupport", "IndexBenchMetrics", sqlCipher],
                          path: "benchmarks/index-writes/Sources", swiftSettings: strataSwiftSettings + [.unsafeFlags(["-Xcc", "-DSQLITE_HAS_CODEC"])]),
        .executableTarget(name: "StrataSemanticBench", dependencies: ["StrataAI", "StrataIndex", "StrataModel", "IndexBenchMetrics"],
                          path: "benchmarks/semantic-index/Sources", swiftSettings: strataSwiftSettings),
        .executableTarget(name: "StrataIndexMemoryBench", dependencies: ["StrataIndex", "StrataModel", "StrataSupport", "IndexBenchMetrics"],
                          path: "benchmarks/index-memory/Sources", swiftSettings: strataSwiftSettings),
        .executableTarget(name: "StrataResourceCheck", dependencies: ["StrataPreviews", "StrataTheme", "StrataSupport"],
                          swiftSettings: strataSwiftSettings),
        .target(name: "CPreviewTextTestSupport", dependencies: ["CPreviewText"], path: "Tests/CPreviewTextTestSupport",
                cSettings: [.unsafeFlags(["-fobjc-arc", "-fobjc-arc-exceptions"])]),
        .target(name: "CPreviewWebTestSupport", dependencies: ["CPreviewWeb"], path: "Tests/CPreviewWebTestSupport",
                cSettings: [.unsafeFlags(["-fobjc-arc", "-fobjc-arc-exceptions"])]),
        .target(name: "CNativeReaderTestSupport", dependencies: ["CNativeReaders"], path: "Tests/CNativeReaderTestSupport",
                cSettings: [.unsafeFlags(["-fobjc-arc", "-fobjc-arc-exceptions"])]),
        .target(name: "CNativeDrawingTestSupport", dependencies: ["CNativeDrawing"], path: "Tests/CNativeDrawingTestSupport",
                cSettings: [.unsafeFlags(["-fobjc-arc", "-fobjc-arc-exceptions"])]),
        .testTarget(
            name: "StrataTests",
            dependencies: [
                "Strata",
                "StrataSupport",
                "StrataTheme",
                "StrataModel",
                "StrataPreviews",
                "StrataMediaProtocol",
                "StrataMediaSource",
                "StrataDocumentText",
                "CPreviewText",
                "CPreviewTextTestSupport",
                "CPreviewWeb",
                "CPreviewWebTestSupport",
                "CNativeReaders",
                "CNativeReaderTestSupport",
                "CNativeDrawing",
                "CNativeDrawingTestSupport",
                "StrataArchives",
                "StrataIndex",
                "StrataConnections",
                "StrataFiles",
                "StrataActions",
                "StrataQueue",
                "StrataAI",
                "StrataDev",
                "StrataSearch",
                "StrataArchiveClient",
                sqlCipher,
                "StrataResourceCheck",
            ],
            path: "Tests/StrataTests",
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
    ]
)
