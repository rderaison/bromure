import CACLinuxShims
import Foundation
import Testing
@testable import ACLinux

/// The file service of a workspace that is off (OfflineFiles) on Linux,
/// over a real image made with mkfs.ext4 -d, and its shared folders opened
/// as the daemon opens them: acl_open_dir_nofollow, an O_PATH descriptor.
@Suite("Files of a workspace that is off, on a real ext4 image", .serialized,
       .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/sbin/mkfs.ext4")))
struct OfflineFilesLinuxTests {
    static let bigSize = 9 << 20 + 777
    static func bigByte(_ i: Int) -> UInt8 { UInt8(truncatingIfNeeded: i &* 31 &+ i >> 13) }
    static let deep = "d/" + String(repeating: "a", count: 40) + "/" + String(repeating: "b", count: 30)

    /// home.img made from a folder: a file over 8 MiB, a sparse one, a folder
    /// of 700 entries, a fast and a slow link, and one out of the guest's home.
    static func image(at img: String, extra: (String) throws -> Void = { _ in }) throws {
        let fm = FileManager.default, src = img + ".src"
        defer { try? fm.removeItem(atPath: src) }
        try fm.createDirectory(atPath: src + "/many", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: src + "/" + deep, withIntermediateDirectories: true)
        try Data("hello\n".utf8).write(to: URL(fileURLWithPath: src + "/notes.txt"))
        try Data("deep\n".utf8).write(to: URL(fileURLWithPath: src + "/" + deep + "/t.txt"))
        try Data((0..<bigSize).map(bigByte)).write(to: URL(fileURLWithPath: src + "/big.bin"))
        _ = fm.createFile(atPath: src + "/holed.bin", contents: nil)
        let h = FileHandle(forWritingAtPath: src + "/holed.bin")!
        try h.seek(toOffset: 5 << 20); h.write(Data("zz".utf8)); try h.close()
        for i in 0..<700 { try Data("\(i)".utf8).write(to: URL(fileURLWithPath: src + String(format: "/many/f%03d", i))) }
        try fm.createSymbolicLink(atPath: src + "/fast", withDestinationPath: "notes.txt")
        try fm.createSymbolicLink(atPath: src + "/slow", withDestinationPath: deep + "/t.txt")
        try fm.createSymbolicLink(atPath: src + "/out", withDestinationPath: "/etc/passwd")
        try extra(src)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/mkfs.ext4")
        p.arguments = ["-q", "-F", "-d", src, img, "64M"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 0, "mkfs.ext4 -d")
        // mkfs -d leaves big folders unindexed; e2fsck -D gives them the
        // hash tree a guest's kernel would (`many`: 700 entries).
        let fsck = Process()
        fsck.executableURL = URL(fileURLWithPath: "/usr/sbin/e2fsck")
        fsck.arguments = ["-fyD", img]
        fsck.standardOutput = FileHandle.nullDevice; fsck.standardError = FileHandle.nullDevice
        try fsck.run(); fsck.waitUntilExit()
        #expect(fsck.terminationStatus <= 1, "e2fsck -fyD")
    }

    static func ask(_ img: String, _ op: String, _ path: String, _ shares: [OfflineFiles.Share] = [],
                    _ more: [String: Any] = [:]) throws -> [String: Any] {
        try OfflineFiles.reply(["op": op, "path": path].merging(more) { $1 }, image: img, shares: shares)
    }
    static func data(_ r: [String: Any]) -> [UInt8] { [UInt8](Data(base64Encoded: r["data"] as! String)!) }
    static func names(_ r: [String: Any]) -> [String: Bool] {
        Dictionary(uniqueKeysWithValues: (r["entries"] as! [[String: Any]]).map { ($0["name"] as! String, $0["dir"] as! Bool) })
    }

    @Test("a real image: a big file in slices, a big folder, holes, fast and slow links, nothing outside the home")
    func home() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let img = dir + "/home.img"
        try Self.image(at: img)
        let top = Self.names(try Self.ask(img, "list", "/home/ubuntu"))
        #expect(top["many"] == true && top["d"] == true && top["notes.txt"] == false && top["big.bin"] == false)
        #expect(top["fast"] == false && top["slow"] == false && top["out"] == false)
        let many = try Self.ask(img, "list", "/home/ubuntu/many")
        #expect(Self.names(many).count == 700 && many["truncated"] == nil)
        #expect((many["entries"] as! [[String: Any]]).first { $0["name"] as? String == "f699" }?["size"] as? Int == 3)

        // Over 8 MiB: one read gives 8 MiB, not the end; slices give it all.
        let f = "/home/ubuntu/big.bin"
        let first = try Self.ask(img, "read", f)
        #expect(Self.data(first).count == OfflineFiles.readMax && first["eof"] as? Bool == false && first["size"] as? Int == Self.bigSize)
        var all = [UInt8](), off = 0
        while true {
            let r = try Self.ask(img, "read", f, [], ["offset": off, "length": 3_000_001])
            let d = Self.data(r); all += d; off += d.count
            if r["eof"] as? Bool == true { break }
            #expect(!d.isEmpty); if d.isEmpty { break }
        }
        #expect(all.count == Self.bigSize && all == (0..<Self.bigSize).map(Self.bigByte))
        let edge = Self.data(try Self.ask(img, "read", f, [], ["offset": (8 << 20) - 5, "length": 10]))
        #expect(edge == ((8 << 20) - 5 ..< (8 << 20) + 5).map(Self.bigByte))
        #expect(Self.data(try Self.ask(img, "read", f, [], ["offset": Self.bigSize - 3, "length": 100])).count == 3)
        #expect(Self.data(try Self.ask(img, "read", f, [], ["offset": Self.bigSize + 10])).isEmpty)
        // A hole reads as zeros.
        #expect(Self.data(try Self.ask(img, "read", "/home/ubuntu/holed.bin", [], ["offset": (5 << 20) - 2, "length": 4])) == [0, 0, 122, 122])

        // A fast link (in the inode) and a slow one (in a block).
        #expect(Self.data(try Self.ask(img, "read", "/home/ubuntu/fast")) == Array("hello\n".utf8))
        #expect(Self.deep.utf8.count + 6 > 60)
        #expect(Self.data(try Self.ask(img, "read", "/home/ubuntu/slow")) == Array("deep\n".utf8))
        #expect(throws: OfflineFiles.Failure.notAFolder) { try Self.ask(img, "list", "/home/ubuntu/fast") }
        #expect(throws: OfflineFiles.Failure.outside) { try Self.ask(img, "read", "/home/ubuntu/out") }
        #expect(throws: OfflineFiles.Failure.outside) { try Self.ask(img, "read", "/home/ubuntu/../../etc/passwd") }
    }

    @Test("a shared folder opened as the daemon opens it (O_PATH): read, listed, a link out of it and a pipe refused")
    func shares() throws {
        let fm = FileManager.default, dir = try shortTempDir()
        defer { try? fm.removeItem(atPath: dir) }
        let base = String(cString: realpath(dir, nil)), img = base + "/home.img"
        try Self.image(at: img)
        let work = base + "/work", secret = base + "/secret"
        for d in [work + "/sub", secret] { try fm.createDirectory(atPath: d, withIntermediateDirectories: true) }
        try Data("work".utf8).write(to: URL(fileURLWithPath: work + "/w.txt"))
        try Data("sub".utf8).write(to: URL(fileURLWithPath: work + "/sub/s.txt"))
        try Data("SECRET".utf8).write(to: URL(fileURLWithPath: secret + "/key"))
        for (name, to) in [("abs", secret), ("rel", "../secret"), ("key", secret + "/key"), ("in", "sub/s.txt"),
                           ("dot", "../../../../../../../.." + secret), ("home", "/home/ubuntu/notes.txt")] {
            try fm.createSymbolicLink(atPath: work + "/" + name, withDestinationPath: to)
        }
        #expect(mkfifo(work + "/pipe", 0o600) == 0)
        var opened: [Int32] = []
        let share = OfflineFiles.Share(name: "work") {
            let fd = acl_open_dir_nofollow(work)
            if fd >= 0 { opened.append(fcntl(fd, F_GETFL)) }
            return fd
        }
        let top = Self.names(try Self.ask(img, "list", "/home/ubuntu", [share]))
        #expect(top["work"] == true)
        #expect(Self.data(try Self.ask(img, "read", "/home/ubuntu/work/w.txt", [share])) == Array("work".utf8))
        #expect(Self.data(try Self.ask(img, "read", "/home/ubuntu/work/sub/s.txt", [share], ["offset": 1])) == Array("ub".utf8))
        #expect(Self.data(try Self.ask(img, "read", "/home/ubuntu/work/in", [share])) == Array("sub".utf8))
        #expect(Self.data(try Self.ask(img, "read", "/home/ubuntu/work/home", [share])) == Array("hello\n".utf8))
        let inside = Self.names(try Self.ask(img, "list", "/home/ubuntu/work", [share]))
        #expect(inside == ["w.txt": false, "sub": true, "abs": false, "rel": false, "key": false, "in": false,
                           "dot": false, "home": false, "pipe": false])
        for path in ["abs/key", "rel/key", "key", "dot/key", "pipe", "abs", "../../../" + secret + "/key"] {
            #expect(throws: OfflineFiles.Failure.self, "\(path)") { try Self.ask(img, "read", "/home/ubuntu/work/" + path, [share]) }
            #expect(throws: OfflineFiles.Failure.self, "\(path)") { try Self.ask(img, "list", "/home/ubuntu/work/" + path, [share]) }
        }
        // What was opened was the O_PATH descriptor the daemon gets.
        #expect(!opened.isEmpty && opened.allSatisfy { $0 & 0o10000000 != 0 }, "O_PATH (Glibc doesn't export it without _GNU_SOURCE)")
        // A share that can't be opened: not found, the home still read.
        let gone = OfflineFiles.Share(name: "work") { -1 }
        #expect(throws: OfflineFiles.Failure.notFound) { try Self.ask(img, "list", "/home/ubuntu/work", [gone]) }
        #expect(Self.data(try Self.ask(img, "read", "/home/ubuntu/notes.txt", [gone])) == Array("hello\n".utf8))
    }
}

extension DaemonGlobalSuites.ShareRulesDaemonLinuxTests {
    static func fileOp(_ w: World, _ rec: VMRecord, _ op: String, _ path: String, offline: Bool? = nil) async -> ControlResponse {
        var o: [String: JSONValue] = ["op": .string(op), "path": .string(path)]
        if let offline { o["offline"] = .bool(offline) }
        return await w.d.handle(ControlRequest(method: "POST", path: "/vms/\(rec.id)/file", body: ["op": .object(o)]))
    }
    static func text(_ r: ControlResponse) -> String? {
        r.body["data"]?.stringValue.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) }
    }

    @Test("a stopped workspace's files over POST /vms/<id>/file: the home and its folders; a refused folder isn't read, the home still is")
    func offlineFiles() async throws {
        try await Self.withWorld { w in
            try Data("in proj".utf8).write(to: URL(fileURLWithPath: w.home + "/proj/readme"))
            try FileManager.default.createSymbolicLink(atPath: w.home + "/lp", withDestinationPath: w.home + "/proj")
            func stopped(_ p: Profile, cid: UInt32, suspended: Bool = false) async throws -> VMRecord {
                var rec = RepairMarksTests.stopped(p.id.uuidString.lowercased())
                rec.name = p.name; rec.cid = cid
                if suspended { rec.state = .suspended }
                try await w.d.registerForTesting(rec)
                let vm = await w.d.vmDir(rec.id)
                try FileManager.default.createDirectory(atPath: vm, withIntermediateDirectories: true)
                try OfflineFilesLinuxTests.image(at: vm + "/home.img")
                return rec
            }
            let ok = try await stopped(try Self.existing(w, "off-ok", [w.home + "/proj", w.home + "/lp"]), cid: 5)
            let list = await Self.fileOp(w, ok, "list", "/home/ubuntu")
            #expect(list.status == 200 && list.body["offline"] == .bool(true), "\(list.body)")
            #expect(Self.text(await Self.fileOp(w, ok, "read", "/home/ubuntu/notes.txt")) == "hello\n")
            #expect(Self.text(await Self.fileOp(w, ok, "read", "/home/ubuntu/proj/readme")) == "in proj")
            #expect(Self.text(await Self.fileOp(w, ok, "read", "/home/ubuntu/lp/readme")) == "in proj", "a link to a share, judged to its target")
            #expect(Self.text(await Self.fileOp(w, ok, "read", "/mnt/bromure-share-2/readme")) == "in proj")
            // Another op still needs the VM.
            let write = await w.d.handle(ControlRequest(method: "POST", path: "/vms/\(ok.id)/file",
                                                        body: ["op": ["op": "write", "path": "/home/ubuntu/x", "data": ""]]))
            #expect(write.status == 409 && (write.body["error"]?.stringValue ?? "").contains("not running"), "\(write.body)")

            // The link swapped to Bromure's own folder since: none of its shares is read, the home is.
            try FileManager.default.removeItem(atPath: w.home + "/lp")
            try FileManager.default.createSymbolicLink(atPath: w.home + "/lp", withDestinationPath: w.d.config.stateDir)
            for path in ["/home/ubuntu/lp", "/mnt/bromure-share-2", "/home/ubuntu/proj"] {
                let r = await Self.fileOp(w, ok, "list", path)
                #expect(r.status == 409 && r.body["entries"] == nil, "\(path): \(r.body)")
            }
            #expect(Self.text(await Self.fileOp(w, ok, "read", "/home/ubuntu/notes.txt")) == "hello\n")

            // Suspended: only for who asks for the disk ("offline": true).
            let sus = try await stopped(try Self.existing(w, "off-sus", [w.home + "/proj"]), cid: 7, suspended: true)
            for offline in [nil, false] as [Bool?] {
                let r = await Self.fileOp(w, sus, "read", "/home/ubuntu/notes.txt", offline: offline)
                #expect(r.status == 409 && r.body["data"] == nil, "\(String(describing: offline)): \(r.body)")
            }
            #expect(Self.text(await Self.fileOp(w, sus, "read", "/home/ubuntu/notes.txt", offline: true)) == "hello\n")
            #expect(Self.text(await Self.fileOp(w, sus, "read", "/home/ubuntu/proj/readme", offline: true)) == "in proj")
            #expect(await Self.fileOp(w, sus, "list", "/home/ubuntu", offline: true).body["offline"] == .bool(true))
            #expect(await w.d.registry.find(sus.id)?.state == .suspended, "not resumed")

            // Saved with Bromure's own folder before the rules.
            let bad = try await stopped(try Self.existing(w, "off-bad", [w.d.config.stateDir]), cid: 6)
            let refused = await Self.fileOp(w, bad, "list", "/home/ubuntu/" + (w.d.config.stateDir as NSString).lastPathComponent)
            #expect(refused.status == 409 && refused.body["entries"] == nil, "\(refused.body)")
            #expect(await Self.fileOp(w, bad, "list", "/mnt/bromure-share-1").status == 409)
            #expect(Self.text(await Self.fileOp(w, bad, "read", "/home/ubuntu/notes.txt")) == "hello\n")
        }
    }
}
