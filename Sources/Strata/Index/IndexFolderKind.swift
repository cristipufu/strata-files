/// A folder's own role, independent of inherited visibility and explicit exclusions.
/// This role controls default visibility and batching of changes. Folder totals use
/// inherited visibility as well, including configured paths and opaque packages.
nonisolated package enum IndexFolderKind: Sendable {
    case ordinary
    case metadata
    case generated

    package var isNoise: Bool { self != .ordinary }

    private static let metadataNames = [".git", ".hg", ".svn", ".Trash"].map { Array($0.utf8) }
    package static let generatedFolderNames = [
        "node_modules", "DerivedData", "__pycache__", ".venv", "venv", ".gradle", ".next",
        ".nuxt", ".turbo", ".cache", "Caches", ".npm", ".yarn", ".pnpm-store", ".build", ".swiftpm",
        ".godot", ".mypy_cache", ".pytest_cache", ".ruff_cache", "Pods",
    ]
    private static let generatedNames = generatedFolderNames.map { Array($0.utf8) }

    fileprivate typealias BuildRule = (marker: [UInt8], suffix: Bool, folders: [[UInt8]])

    /// A name such as "target" identifies build output only beside the corresponding project
    /// file. A suffix rule matches project files such as "App.csproj".
    fileprivate static let buildOutputRules: [BuildRule] = [
        ("Cargo.toml", false, ["target"]), (".csproj", true, ["bin", "obj"]), (".fsproj", true, ["bin", "obj"]),
        ("build.gradle", false, ["build"]), ("build.gradle.kts", false, ["build"]),
        ("package.json", false, ["dist", "out", "coverage"]), ("pom.xml", false, ["target"]),
    ].map { (Array($0.0.utf8), $0.1, $0.2.map { Array($0.utf8) }) }

    static let noiseScopeWords = Set((metadataNames + generatedNames).map { String(decoding: $0, as: UTF8.self).lowercased() })
    static let buildScopeWords = Set(buildOutputRules.flatMap { $0.folders.map { String(decoding: $0, as: UTF8.self) } })

    /// The role a name establishes on its own, without project markers or an ancestor.
    static func named(_ name: UnsafeRawBufferPointer) -> Self {
        if generatedNames.contains(where: { name.elementsEqual($0) }) { return .generated }
        if metadataNames.contains(where: { name.elementsEqual($0) }) { return .metadata }
        return .ordinary
    }

    static func isBuildMarker(_ name: String) -> Bool {
        matches(name, anyOf: buildOutputRules)
    }

    /// A folder search only needs to read siblings for a possible build output.
    package static func markerForBuildOutput(named folder: String) -> (@Sendable (String) -> Bool)? {
        guard buildScopeWords.contains(folder) else { return nil }
        let bytes = Array(folder.utf8)
        let rules = buildOutputRules.filter { $0.folders.contains(bytes) }
        return { matches($0, anyOf: rules) }
    }

    private static func matches(_ name: String, anyOf rules: [BuildRule]) -> Bool {
        Array(name.utf8).withUnsafeBytes { bytes in rules.contains { matches(bytes, rule: $0) } }
    }

    fileprivate static func matches(_ name: UnsafeRawBufferPointer, rule: BuildRule) -> Bool {
        if rule.suffix {
            return name.count > rule.marker.count && name.suffix(rule.marker.count).elementsEqual(rule.marker)
        }
        return name.elementsEqual(rule.marker)
    }

    /// Classify a whole listing once before taking the write lock. Repeated project markers
    /// produce a bounded set of candidate names, even in a very large source folder.
    package static func classify(_ items: [ScannedItem], nameBuffer: UnsafeRawBufferPointer,
                                 among siblings: [ScannedItem]? = nil) -> [Self] {
        func bytes(_ item: ScannedItem) -> UnsafeRawBufferPointer {
            guard item.hasName(in: nameBuffer.count) else { return UnsafeRawBufferPointer(start: nil, count: 0) }
            return UnsafeRawBufferPointer(rebasing: nameBuffer[item.nameRange])
        }
        var kinds = Array(repeating: Self.ordinary, count: items.count)
        var candidates: [Int] = []
        for (index, item) in items.enumerated() where item.isDirectory {
            let name = bytes(item)
            kinds[index] = named(name)
            if buildOutputRules.contains(where: { $0.folders.contains(where: { name.elementsEqual($0) }) }) {
                candidates.append(index)
            }
        }
        guard !candidates.isEmpty else { return kinds }
        var outputs: Set<[UInt8]> = []
        for item in siblings ?? items where !item.isDirectory {
            let name = bytes(item)
            for rule in buildOutputRules where matches(name, rule: rule) { outputs.formUnion(rule.folders) }
        }
        for index in candidates {
            let name = bytes(items[index])
            if outputs.contains(where: { name.elementsEqual($0) }) { kinds[index] = .generated }
        }
        return kinds
    }
}

nonisolated extension IndexStore.Storage {
    mutating func markNoiseFolder(_ id: Int32) {
        flags[Int(id)] |= IndexStore.Flag.noise
        if fileDetail == .searchableFiles { flags[Int(id)] |= IndexStore.Flag.summarized }
    }
}

nonisolated extension IndexTopology {
    /// A project under ~/Library already inherits the noise flag. On import, check the
    /// original marker before deciding whether a "target" folder waits for builds to settle.
    func isGeneratedFolder(at index: Int, checkCancellation: () throws -> Void) rethrows -> Bool {
        guard isNoise(Int32(index)), parent[index] >= 0 else { return false }
        let folder = UnsafeRawBufferPointer(name(index))
        if IndexFolderKind.named(folder) == .generated { return true }
        return try IndexFolderKind.buildOutputRules.contains { rule in
            guard rule.folders.contains(where: { folder.elementsEqual($0) }) else { return false }
            var sibling = firstChild[Int(parent[index])]
            var inspected = 0
            while sibling >= 0 {
                inspected += 1
                if inspected.isMultiple(of: IndexCompaction.cancellationInterval) { try checkCancellation() }
                if !isDirectory(sibling), IndexFolderKind.matches(UnsafeRawBufferPointer(name(Int(sibling))), rule: rule) {
                    return true
                }
                sibling = nextSibling[Int(sibling)]
            }
            return false
        }
    }
}
