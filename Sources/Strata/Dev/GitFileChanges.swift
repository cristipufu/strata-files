import Foundation
import StrataSupport

package nonisolated enum GitDiffVersion: Int, CaseIterable, Sendable {
    case all, staged, unstaged

    /// A badge and membership come from the same side of Git's XY status.
    package func state(of entry: GitPathStatus) -> GitFileState? {
        switch (self, entry.kind) {
        case (_, .ignored): nil
        case (.all, _): entry.state
        case (.staged, .tracked): entry.index.fileState
        case (.unstaged, .tracked): entry.worktree.fileState
        case (.unstaged, .untracked): .untracked
        case (.unstaged, .conflicted): .conflicted
        case (.staged, .untracked), (.staged, .conflicted): nil
        }
    }
}

private extension GitChange {
    nonisolated var fileState: GitFileState? {
        switch self {
        case .unmodified: nil
        case .modified, .typeChanged: .modified
        case .added: .added
        case .deleted: .deleted
        case .renamed: .renamed
        case .copied: .copied
        case .unmerged: .conflicted
        }
    }
}

package nonisolated enum GitChangesFilter: Sendable, Hashable {
    case all, state(GitFileState), staged

    /// The Inspector's staged count opens the Staged segment in the same folder.
    package var initialVersion: GitDiffVersion { self == .staged ? .staged : .all }

    @concurrent package func entries(in snapshot: GitStatusSnapshot, below folder: String, version: GitDiffVersion,
                                     including selected: GitPathStatus? = nil) async -> [GitPathStatus] {
        let prefix = folder.isEmpty ? "" : folder + "/"
        func matches(_ item: GitPathStatus) -> Bool {
            guard !Task.isCancelled, prefix.isEmpty || item.path.hasPrefix(prefix), let state = version.state(of: item) else { return false }
            guard case .state(let requested) = self else { return true }
            return requested == state || (requested == .renamed && state == .copied)
        }
        var entries = snapshot.entries.values.filter(matches)
        // Porcelain can summarize a whole untracked directory. A file chosen inside it follows the same filter.
        if let selected, selected.kind == .untracked, snapshot.entries[selected.path] == nil, matches(selected),
           snapshot.state(forRelativePath: selected.path, isDirectory: false) == .untracked { entries.append(selected) }
        return entries.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

package nonisolated enum GitFileChanges {
    private static let timeout: TimeInterval = 10

    private static func validPath(_ path: String) -> Bool {
        !path.utf8.contains(0) && path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != ".." && $0 != "." && $0.lowercased() != ".git" }
    }

    package enum FolderContents: Sendable { case files([GitPathStatus]), tooLarge, unavailable }

    /// Porcelain summarizes an untracked directory as one entry. Enumerate its nonignored files only when opened.
    @concurrent package static func untrackedFiles(in entry: GitPathStatus, snapshot: GitStatusSnapshot) async -> FolderContents {
        guard entry.isDirectory, entry.kind == .untracked, validPath(entry.path) else { return .unavailable }
        let prefix = entry.path + "/"
        let run = await GitRunner.run(["--literal-pathspecs", "ls-files", "--others", "--exclude-standard", "-z", "--", prefix],
                                      in: snapshot.root, timeout: timeout, outputLimit: GitPatch.byteLimit)
        if run.exceededOutputLimit { return .tooLarge }
        guard run.succeeded, !Task.isCancelled else { return .unavailable }
        let maxFiles = 10_000
        let paths = run.output.split(separator: 0, maxSplits: maxFiles + 1)
        guard paths.count <= maxFiles else { return .tooLarge }
        var entries: [GitPathStatus] = []
        for bytes in paths {
            guard let path = String(bytes: bytes, encoding: .utf8), path.hasPrefix(prefix), validPath(path) else { return .unavailable }
            entries.append(.untrackedFile(path))
        }
        return .files(entries.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending })
    }

    @concurrent package static func read(_ entry: GitPathStatus, in snapshot: GitStatusSnapshot,
                                         version: GitDiffVersion) async -> GitPatch.Result {
        guard !Task.isCancelled, validPath(entry.path), entry.originalPath.map(validPath) ?? true else { return .unavailable }
        guard !entry.isDirectory else { return .directory }
        if entry.kind == .ignored { return .unavailable }
        if entry.kind == .conflicted && version != .all { return .conflict }
        if entry.kind == .untracked {
            if version == .staged { return .empty }
            do {
                let (data, truncated) = try TextFile.readPrefix(snapshot.root.appending(path: entry.path),
                                                               limit: GitPatch.byteLimit, followingSymlinks: false)
                return truncated ? .tooLarge : GitPatch.addedFile(data)
            } catch { return .unavailable }
        }
        var arguments = ["--literal-pathspecs", "-c", "diff.suppressBlankEmpty=false", "diff", "--patch", "--no-ext-diff", "--no-textconv", "--no-color",
                         "--no-relative", "--inter-hunk-context=0", "--src-prefix=a/", "--dst-prefix=b/", "--unified=3",
                         "--output-indicator-new=+", "--output-indicator-old=-", "--output-indicator-context= ",
                         "--submodule=short", "--ignore-submodules=dirty", "--find-renames"]
        if version != .unstaged {
            guard let base = await baseRevision(of: snapshot) else { return .unavailable }
            if version == .staged { arguments.append("--cached") }
            arguments.append(base)
        }
        arguments.append("--")
        let comparesRename = version != .unstaged && entry.index == .renamed && entry.originalPath != nil
        if comparesRename, let source = entry.originalPath { arguments.append(source) }
        arguments.append(entry.path)
        let diff = await GitRunner.run(arguments, in: snapshot.root, timeout: timeout, outputLimit: GitPatch.byteLimit)
        if diff.exceededOutputLimit { return .tooLarge }
        guard diff.succeeded, !Task.isCancelled else { return .unavailable }
        return GitPatch.parse(diff.output, allowsRenamePair: comparesRename)
    }

    private static func baseRevision(of snapshot: GitStatusSnapshot) async -> String? {
        let oid: String
        if let commit = snapshot.branch.oid {
            oid = commit
        } else {
            // The empty tree works before the first commit in both SHA-1 and SHA-256 repositories.
            let hash = await GitRunner.run(["hash-object", "-t", "tree", "--stdin"], in: snapshot.root, timeout: timeout)
            guard hash.succeeded else { return nil }
            oid = String(decoding: hash.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard [40, 64].contains(oid.utf8.count),
              oid.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return oid
    }

}

extension GitStatusSnapshot {
    package nonisolated func change(forFile url: URL) -> GitPathStatus? {
        guard let path = relativePath(url), !path.isEmpty else { return nil }
        if let status = entries[path] { return status }
        guard state(forRelativePath: path, isDirectory: false) == .untracked else { return nil }
        return .untrackedFile(path)
    }
}

private extension GitPathStatus {
    nonisolated static func untrackedFile(_ path: String) -> Self {
        GitPathStatus(path: path, kind: .untracked, index: .unmodified, worktree: .unmodified, originalPath: nil,
                             isSubmodule: false, isDirectory: false)
    }
}
