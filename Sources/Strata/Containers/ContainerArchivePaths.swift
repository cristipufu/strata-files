/// The first tar entry names the folder. Both a listing and a full copy must agree on which
/// entries belong to it before retiring anything from the previous copy.
nonisolated struct ContainerArchivePaths {
    private var root: String?

    static func name(_ path: String) -> String {
        String(path.unicodeScalars.drop { $0 == "/" })
    }

    static func relative(_ name: String, to folder: String) -> Substring? {
        if folder.isEmpty { return Substring(name) }
        return FilePathKey(name).relative(to: FilePathKey(folder))
    }

    mutating func path(of entry: TarEntry) throws -> (full: String, relative: Substring)? {
        let name = Self.name(entry.path)
        guard let root else {
            guard entry.kind == .directory else { throw ContainerAPIError.notFound }
            root = name
            return nil
        }
        guard let child = Self.relative(name, to: root), !child.isEmpty else { return nil }
        return (name, child)
    }

    func finishedRoot(in reader: TarReader) throws -> String {
        guard let root else { throw ContainerAPIError.notFound }
        guard reader.isFinished else { throw ContainerAPIError.transport(.closed) }
        return root
    }
}
