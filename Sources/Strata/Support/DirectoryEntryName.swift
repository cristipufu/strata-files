import Foundation

/// libc packs dirents to d_reclen bytes. Copying the imported fixed-size d_name tuple can read past that record
/// and the end of its buffer; inspect the header and copy only the actual name instead.
nonisolated package enum DirectoryEntryName {
    private static let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name)
    private static let nameCapacity = MemoryLayout.size(ofValue: dirent().d_name)

    package static func isChild(_ name: String) -> Bool {
        name != "." && name != ".." && isComponent(name.utf8)
    }

    private static func isComponent(_ bytes: some Collection<UInt8>) -> Bool {
        !bytes.isEmpty && !bytes.contains(0) && !bytes.contains(UInt8(ascii: "/"))
    }

    package static func read(_ entry: UnsafePointer<dirent>) -> String? {
        let length = Int(entry.pointee.d_namlen), recordLength = Int(entry.pointee.d_reclen)
        guard let nameOffset, length > 0, length < nameCapacity, recordLength > nameOffset,
              length < recordLength - nameOffset else { return nil }
        let start = UnsafeRawPointer(entry).advanced(by: nameOffset)
        guard start.load(fromByteOffset: length, as: UInt8.self) == 0 else { return nil }
        let bytes = UnsafeRawBufferPointer(start: start, count: length)
        guard isComponent(bytes) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// `name`, the item at `path` (relative to `folder`), as its folder spells it: a file URL decomposes accents, and
    /// the disk finds the item either way but keeps the spelling it was made with. `name` itself when nothing is there
    /// or it's another name (the disk may ignore case too).
    package static func stored(_ name: String, at path: String, in folder: Int32 = AT_FDCWD) -> String {
        guard name.utf8.contains(where: { $0 >= 0x80 }) else { return name }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_NAME)
        var reply = [UInt8](repeating: 0, count: 1024)
        let found = reply.withUnsafeMutableBytes { bytes -> String? in
            guard getattrlistat(folder, path, &request, bytes.baseAddress!, bytes.count, UInt(FSOPT_NOFOLLOW)) == 0 else { return nil }
            // The reply's length, then where the name starts, counted from that reference.
            let reference = MemoryLayout<UInt32>.size
            let start = reference + Int(bytes.loadUnaligned(fromByteOffset: reference, as: attrreference_t.self).attr_dataoffset)
            guard bytes.indices.contains(start) else { return nil }
            return String(bytes: bytes[start...].prefix { $0 != 0 }, encoding: .utf8)
        }
        guard let found, found == name else { return name }
        return found
    }

    /// The names in the folder open at `fd` (without `.` and `..`), read from a copy of it, from the start whoever
    /// read it before. A name that isn't text is left out, and a folder that can't be read lists nothing: for
    /// cleanups that leave alone what they can't name.
    package static func names(inFolder fd: Int32) -> [String] {
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0, let dir = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            return []
        }
        defer { closedir(dir) }
        rewinddir(dir)
        var names: [String] = []
        while let entry = readdir(dir) {
            guard let name = read(entry) else { continue }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }
}
