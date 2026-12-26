import Foundation
import Testing
@testable import bromure_ac

/// The file service of a workspace that's off, over a small hand-made ext4
/// image (1K blocks, one group, block maps) and real folders as its shares.
@Suite("Files of a workspace that is off")
struct OfflineFilesTests {
    enum Item { case file([UInt8]), folder([String: UInt32]), link(String), holed(size: Int, blocks: [Int: [UInt8]]) }

    /// `items` by inode number; 2 is the home.
    static func image(_ items: [UInt32: Item], dirty: Bool = false) -> [UInt8] {
        let bs = 1024, table = 5, inodes = 32
        var img = [UInt8](repeating: 0, count: 256 * bs), next = 20
        func at(_ v: UInt32, _ o: Int) { putLE32(&img, o, v) }
        at(UInt32(inodes), bs); at(256, bs + 4); at(1, bs + 20); at(8192, bs + 32); at(UInt32(inodes), bs + 40)
        putLE16(&img, bs + 56, 0xEF53); putLE16(&img, bs + 58, 1); at(11, bs + 84); putLE16(&img, bs + 88, 128)
        at(Ext4Superblock.INCOMPAT_FILETYPE | (dirty ? Ext4Superblock.INCOMPAT_RECOVER : 0), bs + 96)
        at(UInt32(table), 2 * bs + 8)
        for (ino, item) in items {
            let o = table * bs + Int(ino - 1) * 128
            func put(_ mode: UInt16, _ size: Int, _ blocks: [Int: [UInt8]]) {
                putLE16(&img, o, mode); at(UInt32(size), o + 4); at(1_700_000_000, o + 16); putLE16(&img, o + 26, 1)
                for (i, b) in blocks {
                    img.replaceSubrange(next * bs ..< next * bs + b.count, with: b)
                    at(UInt32(next), o + 40 + i * 4); next += 1
                }
            }
            switch item {
            case .file(let b):
                put(0x81A4, b.count, Dictionary(uniqueKeysWithValues: stride(from: 0, to: b.count, by: bs).map {
                    ($0 / bs, Array(b[$0..<min(b.count, $0 + bs)])) }))
            case .holed(let size, let blocks): put(0x81A4, size, blocks)
            case .link(let to):
                put(0xA1FF, to.utf8.count, [:]); img.replaceSubrange(o + 40 ..< o + 40 + to.utf8.count, with: Array(to.utf8))
            case .folder(let names):
                var d = [UInt8](repeating: 0, count: bs), p = 0
                let all = [(".", ino), ("..", UInt32(2))] + names.map { ($0.key, $0.value) }
                for (i, (name, n)) in all.enumerated() {
                    let len = i == all.count - 1 ? bs - p : (8 + name.utf8.count + 3) & ~3
                    putLE32(&d, p, n); putLE16(&d, p + 4, UInt16(len)); d[p + 6] = UInt8(name.utf8.count)
                    d.replaceSubrange(p + 8 ..< p + 8 + name.utf8.count, with: Array(name.utf8)); p += len
                }
                put(0x41ED, bs, [0: d])
            }
        }
        return img
    }

    final class Place {
        let dir = testTemp.appendingPathComponent("offline-\(UUID().uuidString)", isDirectory: true)
        var img: String { dir.appendingPathComponent("home.img").path }
        init(_ image: [UInt8]) throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(image).write(to: URL(fileURLWithPath: img))
        }
        deinit { try? FileManager.default.removeItem(at: dir) }
        func folder(_ name: String, _ files: [String: String] = [:]) throws -> URL {
            let u = dir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            for (n, t) in files { try Data(t.utf8).write(to: u.appendingPathComponent(n)) }
            return u
        }
        func ask(_ op: String, _ path: String, _ shares: [OfflineFiles.Share] = [], _ more: [String: Any] = [:]) throws -> [String: Any] {
            try OfflineFiles.reply(["op": op, "path": path].merging(more) { $1 }, image: img, shares: shares)
        }
        /// name → is a folder
        func names(_ path: String, _ shares: [OfflineFiles.Share] = []) throws -> [String: Bool] {
            let e = try #require(try ask("list", path, shares)["entries"] as? [[String: Any]])
            return Dictionary(uniqueKeysWithValues: e.map { ($0["name"] as! String, $0["dir"] as! Bool) })
        }
        func text(_ path: String, _ shares: [OfflineFiles.Share] = [], _ more: [String: Any] = [:]) throws -> String {
            String(decoding: Data(base64Encoded: try ask("read", path, shares, more)["data"] as! String)!, as: UTF8.self)
        }
    }

    static let big = (0..<2500).map { UInt8(97 + $0 % 26) }
    static let items: [UInt32: Item] = [
        2: .folder(["proj": 12, "notes.txt": 13, "up": 14, "out": 15, "loop": 16, "work": 17, "code": 21]),
        12: .folder(["big": 18, "holes": 19, "back": 20]),
        13: .file(Array("hello\n".utf8)),
        14: .link("/home/ubuntu/proj"),
        15: .link("/etc/passwd"),
        16: .link("loop"),
        17: .link("/mnt/bromure-share-1"),
        18: .file(big),
        19: .holed(size: 3000, blocks: [2: [UInt8](repeating: 0x7A, count: 952)]),
        20: .link("../notes.txt"),
        21: .link("/mnt/bromure-share-1"),
    ]

    @Test("the home is listed and read; links lead where they would in the guest")
    func home() throws {
        let p = try Place(Self.image(Self.items))
        #expect(try p.names("/home/ubuntu") == ["proj": true, "notes.txt": false, "up": true, "out": false,
                                               "loop": false, "work": false, "code": false])
        #expect(try p.names("/home/ubuntu/up/") == ["big": false, "holes": false, "back": false])
        #expect(try p.text("/home/ubuntu/notes.txt") == "hello\n")
        #expect(try p.text("/home/ubuntu/up/back") == "hello\n")
        #expect(try p.text("/home/ubuntu/proj/../notes.txt") == "hello\n")
        let r = try p.ask("read", "/home/ubuntu/notes.txt")
        #expect(r["size"] as? Int == 6 && r["eof"] as? Bool == true && r["offline"] as? Bool == true && r["unsettled"] == nil)
        #expect(try Place(Self.image(Self.items, dirty: true)).ask("list", "/home/ubuntu")["unsettled"] as? Bool == true)
    }

    @Test("a slice of a file, across blocks, holes and its end")
    func slices() throws {
        let p = try Place(Self.image(Self.items)), f = "/home/ubuntu/proj/big"
        for (o, n) in [(0, 2500), (0, 10), (1000, 100), (1024, 1024), (2047, 2), (2400, 500)] {
            #expect(try p.text(f, [], ["offset": o, "length": n]) == String(decoding: Self.big[o..<min(2500, o + n)], as: UTF8.self))
        }
        #expect(try p.ask("read", f, [], ["offset": 0, "length": 2499])["eof"] as? Bool == false)
        #expect(try p.text(f, [], ["offset": 9999]) == "")
        #expect(try p.text("/home/ubuntu/proj/holes", [], ["offset": 2046, "length": 4]) == "\0\0zz")
    }

    @Test("nothing but the home and the shares, and no other op")
    func bounds() throws {
        let p = try Place(Self.image(Self.items))
        for path in ["/", "/etc/passwd", "/home", "/home/other", "/mnt/bromure-share-1", "/home/ubuntu/out",
                     "/home/ubuntu/loop", "/home/ubuntu/none", "/home/ubuntu/../../etc/passwd", "relative", "/home/ubuntu/proj"] {
            #expect(throws: OfflineFiles.Failure.self) { try p.ask("read", path) }
        }
        #expect(throws: OfflineFiles.Failure.notAFolder) { try p.ask("list", "/home/ubuntu/notes.txt/x") }
        for op in ["write", "remove", "mkdir", "rename", "untar", ""] { #expect(!GuestExecError.answeredOff(["op": op, "path": "/home/ubuntu/x"])) }
        #expect(throws: OfflineFiles.Failure.unreadable) {
            try OfflineFiles.reply(["op": "list", "path": "/home/ubuntu"], image: "/nonexistent.img", shares: [])
        }
    }

    @Test("shared folders are read from the host, found by name, and lead nowhere else on it")
    func shares() throws {
        let p = try Place(Self.image(Self.items))
        let secret = try p.folder("private", ["key": "SECRET"])
        let docs = try p.folder("docs", ["a.txt": "docs"]), work = try p.folder("work", ["w.txt": "work"])
        _ = try p.folder("work/sub", ["s.txt": "sub"])
        let fm = FileManager.default
        for (name, to) in [("abs", secret.path), ("rel", "../private"), ("key", secret.path + "/key"),
                           ("dot", "../../../../../../../../.." + secret.path), ("in", "sub/s.txt"), ("home", "/home/ubuntu/notes.txt")] {
            try fm.createSymbolicLink(atPath: work.appendingPathComponent(name).path, withDestinationPath: to)
        }
        #expect(mkfifo(work.appendingPathComponent("pipe").path, 0o600) == 0)
        // `work` was share 1 when its link was made; now it's share 2, and
        // `docs` has no link yet.
        let s = [OfflineFiles.Share(name: "docs", path: docs.path), OfflineFiles.Share(name: "work", path: work.path)]
        let home = try p.names("/home/ubuntu", s)
        #expect(home["docs"] == true && home["work"] == true && home["code"] == false)
        #expect(try p.text("/home/ubuntu/work/w.txt", s) == "work")
        #expect(try p.text("/home/ubuntu/docs/a.txt", s) == "docs")
        #expect(try p.text("/mnt/bromure-share-2/sub/s.txt", s, ["offset": 1]) == "ub")
        #expect(try p.text("/home/ubuntu/work/in", s) == "sub")
        #expect(try p.text("/home/ubuntu/work/home", s) == "hello\n")
        let inside = try p.names("/home/ubuntu/work", s)
        #expect(inside["abs"] == false && inside["rel"] == false && inside["sub"] == true && inside["pipe"] == false)
        for path in ["abs/key", "rel/key", "key", "dot/key", "pipe", "../private/key", "abs"] {
            #expect(throws: OfflineFiles.Failure.self, "\(path)") { try p.ask("read", "/home/ubuntu/work/" + path, s) }
            #expect(throws: OfflineFiles.Failure.self, "\(path)") { try p.ask("list", "/home/ubuntu/work/" + path, s) }
        }
        // A share removed since: its old link leads nowhere.
        #expect(throws: OfflineFiles.Failure.notFound) { try p.ask("list", "/home/ubuntu/code", s) }
    }

    /// A real home image, when one is given (Ext4VolumeTests' convention):
    /// every folder two levels down lists, and its files read back whole.
    @Test("a real home image") func real() throws {
        guard let img = ProcessInfo.processInfo.environment["BROMURE_EXT4_TEST_IMAGE"] else { return }
        func ask(_ op: String, _ path: String) throws -> [String: Any] { try OfflineFiles.reply(["op": op, "path": path], image: img, shares: []) }
        let t = Date()
        var folders = ["/home/ubuntu"], listed = 0, files = 0, failed = 0
        for depth in 0..<3 {
            var next: [String] = []
            for f in folders.prefix(60) {
                guard let e = try? ask("list", f)["entries"] as? [[String: Any]] else { failed += 1; continue }
                listed += 1
                for x in e {
                    let path = f + "/" + (x["name"] as! String)
                    if x["dir"] as! Bool { if depth < 2 { next.append(path) } }
                    else if x["link"] as! Bool == false, files < 200, let size = x["size"] as? Int, size < 4 << 20, let r = try? ask("read", path) {
                        #expect(Data(base64Encoded: r["data"] as! String)?.count == size); files += 1
                    }
                }
            }
            folders = next
        }
        #expect(listed > 0 && failed == 0)
        print("offline: \(listed) folders, \(files) files, \(failed) failed, \(Int(Date().timeIntervalSince(t) * 1000)) ms")
    }

    @MainActor
    @Test("the files pane reads a VM that's off from its disk, then goes back to the guest")
    func pane() async throws {
        let p = try Place(Self.image(Self.items))
        final class VM { var off = true; var lists = 0; var suspended = false }
        let vm = VM(), m = FileExplorerModel(), profile = UUID()
        m.execProvider = { _, cmd, _ in
            if vm.suspended { throw GuestExecError.vmSuspended }
            if vm.off { throw GuestExecError.vmOff }
            guard cmd.contains("find -L") else { return "" }
            return Data("\u{3}\u{2}/home/ubuntu\u{1}flive.txt\0\u{3}".utf8).base64EncodedString()
        }
        m.fileOpProvider = { _, op in
            vm.lists += op["op"] as? String == "list" ? 1 : 0
            guard GuestExecError.answeredOff(op, suspended: vm.suspended) else { throw GuestExecError.vmSuspended }
            return try OfflineFiles.reply(op, image: p.img, shares: [])
        }
        m.setLocation(profileID: profile, cwd: "/home/ubuntu", repoRoot: nil)
        // The pane lists the folder by itself.
        for _ in 0..<200 where m.offline == nil || m.refreshInFlight { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(m.offline == .disk && m.loadError == nil && !m.canReceive && m.canTransfer)
        #expect(m.rootNodes.map(\.name).contains("notes.txt") && m.rootNodes.first?.isDirectory == true)
        m.select("notes.txt")
        for _ in 0..<200 where m.detailKind != "code" { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(m.detailKind == "code")
        // The poll doesn't read the disk again and again.
        let before = vm.lists
        await m.pollRefresh(); await m.pollRefresh()
        #expect(vm.lists == before)
        // Suspended, the disk is asked for by name, and the pane says which.
        vm.suspended = true
        await m.pollRefresh()
        #expect(m.offline == .suspended && vm.lists == before + 1 && m.rootNodes.count > 1)
        #expect(!GuestExecError.answeredOff(["op": "read", "path": "/x"], suspended: true)
                && !GuestExecError.answeredOff(["op": "write", "path": "/x", "offline": true], suspended: true))
        let saved = try await m.download("notes.txt")
        #expect(try String(contentsOf: saved, encoding: .utf8) == "hello\n")
        // Begun here, a download ends well after the pane has moved on.
        let later = try #require(m.downloader(for: "notes.txt"))
        m.setLocation(profileID: nil, cwd: nil, repoRoot: nil)
        #expect(m.offline == nil)
        let moved = try await later()
        #expect(try String(contentsOf: moved, encoding: .utf8) == "hello\n")
        m.setLocation(profileID: profile, cwd: "/home/ubuntu", repoRoot: nil)
        for _ in 0..<200 where m.offline == nil || m.refreshInFlight { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(m.offline == .suspended)
        vm.suspended = false
        vm.off = false
        await m.pollRefresh()
        #expect(m.offline == nil && m.rootNodes.map(\.name) == ["live.txt"])
    }
}
