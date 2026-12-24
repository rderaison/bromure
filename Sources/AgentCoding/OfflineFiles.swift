import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The file service's `list` and `read` (bromure-agentd's `_file_op`) for a
/// workspace that is off: its home from the ext4 image, its shared folders
/// from the host, as the guest would see them. Read-only.
///
/// Every link is followed here, one component at a time, and always to a
/// path of the GUEST's: what a workspace writes in its home or in a shared
/// folder never leads to a file of the host's outside those folders. Only
/// the home, and /mnt/bromure-share-N, exist; the system disk isn't read.
///
/// Blocking file IO: run it off the main thread. One use, one thread.
final class OfflineFiles {
    static let home = "/home/ubuntu"
    static let readMax = 8 << 20, listMax = 100_000

    /// A folder the workspace mounts: ~/<name> in the guest, a link to
    /// /mnt/bromure-share-N. `open` gives a descriptor of it, or -1.
    struct Share {
        let name: String
        let open: () -> Int32

        init(name: String, open: @escaping () -> Int32) { self.name = name; self.open = open }
        init(name: String, path: String) {
            self.init(name: name) { DiskIO.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        }
    }

    enum Failure: LocalizedError, Equatable {
        case notFound, notAFolder, notAFile, outside, tooManyLinks, unreadable
        var errorDescription: String? {
            switch self {
            case .notFound: "No such file or folder"
            case .notAFolder: "Not a folder"
            case .notAFile: "Not a regular file"
            case .outside: "The VM is off: only its home folder can be read"
            case .tooManyLinks: "Too many links"
            case .unreadable: "The VM is off, and its disk couldn't be read"
            }
        }
    }

    static func reply(_ op: [String: Any], image: String, shares: [Share]) throws -> [String: Any] {
        try OfflineFiles(image: image, shares: shares).reply(op)
    }

    private let disk: Ext4Volume
    private let shares: [Share]
    /// Folders of the image already read, by inode.
    private var folders: [UInt32: [String: Ext4DirEntry]] = [:]
    private var entriesLeft = 1_000_000

    init(image: String, shares: [Share]) throws {
        do { disk = try Ext4Volume(path: image) } catch { throw Failure.unreadable }
        self.shares = shares
    }

    func reply(_ op: [String: Any]) throws -> [String: Any] {
        guard GuestExecError.answeredOff(op), let path = op["path"] as? String, path.hasPrefix("/"), !path.contains("\0") else {
            throw Failure.notFound
        }
        var r: [String: Any]
        if op["op"] as? String == "list" {
            r = try list(path)
        } else {
            let offset = max(0, (op["offset"] as? NSNumber)?.int64Value ?? 0)
            let asked = (op["length"] as? NSNumber)?.intValue ?? 0
            r = try read(path, offset: offset, length: asked > 0 ? min(asked, Self.readMax) : Self.readMax)
        }
        r["exit_code"] = 0
        r["offline"] = true
        // Stopped without unmounting: what it wrote last may not be there.
        if disk.sb.needsRecovery { r["unsettled"] = true }
        return r
    }

    // MARK: Where a path leads

    private enum Node {
        /// "/", "/home" and "/mnt": there to be walked through.
        case above
        case disk(Ext4Inode)
        case host(Descriptor)
    }

    private final class Descriptor {
        let fd: Int32
        let info: stat
        init?(_ fd: Int32) {
            var st = stat()
            guard fd >= 0 else { return nil }
            guard fstat(fd, &st) == 0 else { DiskIO.close(fd); return nil }
            self.fd = fd
            info = st
        }
        deinit { DiskIO.close(fd) }
        var isFolder: Bool { info.st_mode & S_IFMT == S_IFDIR }
        var isFile: Bool { info.st_mode & S_IFMT == S_IFREG }
    }

    private func resolve(_ path: String) throws -> Node {
        var todo = Array(path.split(separator: "/").map(String.init).reversed())
        var trail: [(name: String, node: Node)] = []
        var links = 0
        func follow(_ target: String) throws {
            links += 1
            guard links <= 40, todo.count < 4096 else { throw Failure.tooManyLinks }
            guard !target.isEmpty, !target.contains("\0") else { throw Failure.notFound }
            if target.hasPrefix("/") { trail = [] }
            todo += target.split(separator: "/").map(String.init).reversed()
        }
        while let name = todo.popLast() {
            if name == "." { continue }
            if name == ".." { _ = trail.popLast(); continue }
            switch trail.last?.node ?? .above {
            case .above:
                let at = "/" + (trail.map(\.name) + [name]).joined(separator: "/")
                if at == Self.home {
                    trail.append((name, .disk(try inode(Ext4Volume.rootInode))))
                } else if at == "/home" || at == "/mnt" {
                    trail.append((name, .above))
                } else if at.hasPrefix("/mnt/"), let i = shares.indices.first(where: { at == "/mnt/bromure-share-\($0 + 1)" }) {
                    guard let d = Descriptor(shares[i].open()), d.isFolder else { throw Failure.notFound }
                    trail.append((name, .host(d)))
                } else {
                    throw Failure.outside
                }
            case .disk(let folder):
                guard folder.isDir else { throw Failure.notAFolder }
                if let e = try entries(folder)[name] {
                    let node = try inode(e.ino)
                    guard node.isSymlink else { trail.append((name, .disk(node))); continue }
                    var to = try target(node)
                    // Made at its last start: the shares may have changed
                    // places since. Its name says which one it is.
                    if folder.ino == Ext4Volume.rootInode, to.hasPrefix("/mnt/bromure-share-") {
                        guard let i = shares.firstIndex(where: { $0.name == name }) else { throw Failure.notFound }
                        to = "/mnt/bromure-share-\(i + 1)"
                    }
                    try follow(to)
                } else if folder.ino == Ext4Volume.rootInode, let i = shares.firstIndex(where: { $0.name == name }) {
                    // Shared since its last start: its link isn't made yet.
                    try follow("/mnt/bromure-share-\(i + 1)")
                } else {
                    throw Failure.notFound
                }
            case .host(let folder):
                guard folder.isFolder else { throw Failure.notAFolder }
                var st = stat()
                guard fstatat(folder.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.notFound }
                switch st.st_mode & S_IFMT {
                case S_IFLNK:
                    try follow(try Self.target(name, in: folder.fd))
                case S_IFDIR, S_IFREG:
                    // Neither a link nor a pipe put there since is followed
                    // or waited on: it isn't what was looked at.
                    guard let d = Descriptor(openat(folder.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)),
                          d.isFolder || d.isFile else { throw Failure.unreadable }
                    trail.append((name, .host(d)))
                default:
                    throw Failure.notAFile
                }
            }
        }
        return trail.last?.node ?? .above
    }

    private func inode(_ n: UInt32) throws -> Ext4Inode {
        do { return try disk.inode(n) } catch { throw Failure.unreadable }
    }

    private func target(_ link: Ext4Inode) throws -> String {
        do { return try disk.symlinkTarget(link) } catch { throw Failure.unreadable }
    }

    private func entries(_ folder: Ext4Inode) throws -> [String: Ext4DirEntry] {
        if let known = folders[folder.ino] { return known }
        do {
            // What a guest's folders may make the host hold, all together.
            let all = try disk.listDir(folder.ino, maxBytes: 256 << 20, maxEntries: entriesLeft)
            entriesLeft -= all.count
            let named = Dictionary(all.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            folders[folder.ino] = named
            return named
        } catch { throw Failure.unreadable }
    }

    private static func target(_ name: String, in fd: Int32) throws -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let n = readlinkat(fd, name, &buf, Int(PATH_MAX))
        guard n > 0 else { throw Failure.notFound }
        return String(decoding: buf.prefix(n).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func isFolder(_ path: String) -> Bool {
        switch try? resolve(path) {
        case .above?: true
        case .disk(let i)?: i.isDir
        case .host(let d)?: d.isFolder
        case nil: false
        }
    }

    // MARK: The two ops

    private func list(_ path: String) throws -> [String: Any] {
        var out: [[String: Any]] = [], truncated = false
        func add(_ name: String, folder: Bool, link: Bool, size: UInt64, mtime: Int) {
            guard out.count < Self.listMax else { truncated = true; return }
            out.append(["name": name, "dir": link ? isFolder(path + "/" + name) : folder, "link": link,
                        "size": Int(clamping: size), "mtime": mtime])
        }
        switch try resolve(path) {
        case .above: throw Failure.outside
        case .disk(let folder):
            guard folder.isDir else { throw Failure.notAFolder }
            let here = try entries(folder)
            for (name, e) in here where !truncated {
                guard let i = try? disk.inode(e.ino) else { continue }
                add(name, folder: i.isDir, link: i.isSymlink, size: i.size, mtime: Int(le32(i.raw, 16)))
            }
            if folder.ino == Ext4Volume.rootInode {
                for s in shares where here[s.name] == nil { add(s.name, folder: true, link: true, size: 0, mtime: 0) }
            }
        case .host(let folder):
            guard folder.isFolder else { throw Failure.notAFolder }
            // Its own descriptor: readdir moves it, and closedir closes it.
            let fd = openat(folder.fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.unreadable }
            guard let dir = fdopendir(fd) else { DiskIO.close(fd); throw Failure.unreadable }
            defer { closedir(dir) }
            while !truncated, let e = readdir(dir) {
                let name = withUnsafePointer(to: &e.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
                }
                var st = stat()
                guard name != ".", name != "..", fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                let kind = st.st_mode & S_IFMT
                add(name, folder: kind == S_IFDIR, link: kind == S_IFLNK, size: UInt64(max(0, st.st_size)),
                    mtime: DiskIO.mtime(st))
            }
        }
        var r: [String: Any] = ["entries": out]
        if truncated { r["truncated"] = true }
        return r
    }

    private func read(_ path: String, offset: Int64, length: Int) throws -> [String: Any] {
        let data: Data, size: UInt64
        switch try resolve(path) {
        case .above: throw Failure.notAFile
        case .disk(let file):
            guard file.isRegular else { throw Failure.notAFile }
            size = file.size
            do { data = Data(try disk.readData(file, from: UInt64(offset), count: length)) } catch { throw Failure.unreadable }
        case .host(let file):
            guard file.isFile else { throw Failure.notAFile }
            size = UInt64(max(0, file.info.st_size))
            var buf = [UInt8](repeating: 0, count: Int(min(UInt64(length), size > UInt64(offset) ? size - UInt64(offset) : 0)))
            var got = 0
            while got < buf.count {
                let n = buf.withUnsafeMutableBytes { pread(file.fd, $0.baseAddress! + got, $0.count - got, off_t(offset) + off_t(got)) }
                if n < 0 { if errno == EINTR { continue }; throw Failure.unreadable }
                if n == 0 { break }
                got += n
            }
            data = Data(buf.prefix(got))
        }
        return ["data": data.base64EncodedString(), "size": Int(clamping: size),
                "eof": UInt64(offset) + UInt64(data.count) >= size]
    }
}

/// The calls whose names or fields differ, or that a member would hide.
private enum DiskIO {
    static func open(_ path: String, _ flags: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.open(path, flags)
        #else
        Glibc.open(path, flags)
        #endif
    }
    static func close(_ fd: Int32) {
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #else
        _ = Glibc.close(fd)
        #endif
    }
    static func mtime(_ st: stat) -> Int {
        #if canImport(Darwin)
        Int(st.st_mtimespec.tv_sec)
        #else
        Int(st.st_mtim.tv_sec)
        #endif
    }
}
