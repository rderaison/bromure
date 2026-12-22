import CACLinuxShims
import Foundation
import Testing
@testable import ACLinux

/// A share spelled through a link, across a suspend: the written path must
/// match as before, and where it led must still be where it leads.
@Suite("Snapshots of a share through a link (ShareRules)")
struct ShareRulesSnapshotLinuxTests {
    /// A config's host-folder slots as machineConfig makes them for a boot.
    private func launched(_ shares: [(written: String, judged: String, ro: Bool)]) -> MachineConfig {
        var c = MachineConfig(name: "t", kernel: "/k", initrd: nil, cmdline: "", baseImage: "/b", overlay: "/o", vsockCID: 3, runDirectory: "/r")
        c.shares = [.init(tag: "bromure-meta", hostPath: "/meta", readOnly: true)]
        for (i, s) in shares.enumerated() {
            var share = MachineConfig.Share(tag: "share-\(i + 1)", hostPath: s.judged, readOnly: s.ro)
            share.written = s.written
            c.shares.append(share)
        }
        return c
    }

    /// Suspended (recorded beside the snapshot), then read back.
    private func suspended(_ c: MachineConfig) throws -> Daemon.SavedShares? {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try Daemon.writeSnapshotShares(Daemon.launchedShares(c), dir: dir)
        return Daemon.readSnapshotShares(dir: dir)
    }

    @Test("through a link: resumes while it leads where it did, refused once it's pointed elsewhere")
    func throughALink() async throws {
        try await withShareTree { base, home, ex in
            let lp = home + "/lp"
            try FileManager.default.createSymbolicLink(atPath: lp, withDestinationPath: home + "/proj")
            let judged = try ShareRules.judge(lp, home: home, excluded: ex, alreadyShared: [lp]).get()
            #expect(judged == home + "/proj")
            let saved = try #require(try suspended(launched([(lp, judged, false)])))
            #expect(saved.shares == [Daemon.ShareSlot(path: lp, readOnly: false, judged: home + "/proj")])
            let now = Daemon.shareSlots([lp], readOnly: [])
            let today = { try? ShareRules.check([lp], home: home, excluded: ex, alreadyShared: [lp]) }
            #expect(Daemon.snapshotSharesDrift(saved: saved, now: now, judgedNow: today) == nil, "the regression: it resumes")
            // The link pointed elsewhere since the suspend.
            try FileManager.default.removeItem(atPath: lp)
            try FileManager.default.createSymbolicLink(atPath: lp, withDestinationPath: home + "/proj/app")
            let moved = try #require(Daemon.snapshotSharesDrift(saved: saved, now: now, judgedNow: today))
            #expect(!moved.keep && moved.reason.contains("leads to '\(home)/proj/app' now"), "\(moved.reason)")
            // Pointed at what can't be shared at all: kept, the start says why.
            try FileManager.default.removeItem(atPath: lp)
            try FileManager.default.createSymbolicLink(atPath: lp, withDestinationPath: home + "/own")
            let refused = try #require(Daemon.snapshotSharesDrift(saved: saved, now: now, judgedNow: today))
            #expect(refused.keep, "\(refused.reason)")
            _ = base
        }
    }

    @Test("a folder with no link resumes; its written path changed is still a change")
    func noLinkAndWrittenChange() throws {
        let saved = try #require(try suspended(launched([("/w/a", "/w/a", false)])))
        #expect(Daemon.snapshotSharesDrift(saved: saved, now: Daemon.shareSlots(["/w/a"], readOnly: []), judgedNow: { ["/w/a"] }) == nil)
        let changed = try #require(Daemon.snapshotSharesDrift(saved: saved, now: Daemon.shareSlots(["/w/b"], readOnly: []), judgedNow: { ["/w/b"] }))
        #expect(!changed.keep && changed.reason.contains("changed since it was suspended"))
    }

    @Test("a record from before (written paths only) still resumes, and still catches a change")
    func oldRecord() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try #"{"v":3,"shares":[{"path":"/home/u/lp","readOnly":false},{"path":"/srv/x","readOnly":true}]}"#
            .write(toFile: dir + "/shares.json", atomically: true, encoding: .utf8)
        let saved = try #require(Daemon.readSnapshotShares(dir: dir))
        #expect(saved.shares.allSatisfy { $0.judged == nil } && !saved.unreadable)
        var asked = false
        let now = Daemon.shareSlots(["/home/u/lp", "/srv/x"], readOnly: ["/srv/x"])
        #expect(Daemon.snapshotSharesDrift(saved: saved, now: now, judgedNow: { asked = true; return nil }) == nil)
        #expect(!asked, "nothing judged was recorded: nothing to compare")
        #expect(Daemon.snapshotSharesDrift(saved: saved, now: Daemon.shareSlots(["/home/u/lp", "/srv/x"], readOnly: []))?.keep == false,
                "read-only switched")
        // A "judged" that isn't a string: unreadable, not "no record".
        try #"{"v":3,"shares":[{"path":"/a","readOnly":false,"judged":7}]}"#.write(toFile: dir + "/shares.json", atomically: true, encoding: .utf8)
        #expect(Daemon.readSnapshotShares(dir: dir)?.unreadable == true)
    }

    @Test("read-only through a link: the flag and where it led are both kept and compared")
    func readOnly() async throws {
        try await withShareTree { _, home, ex in
            let lp = home + "/lp-ro"
            try FileManager.default.createSymbolicLink(atPath: lp, withDestinationPath: home + "/proj")
            let saved = try #require(try suspended(launched([(lp, home + "/proj", true)])))
            #expect(saved.shares == [Daemon.ShareSlot(path: lp, readOnly: true, judged: home + "/proj")])
            let today = { try? ShareRules.check([lp], home: home, excluded: ex, alreadyShared: [lp]) }
            #expect(Daemon.snapshotSharesDrift(saved: saved, now: Daemon.shareSlots([lp], readOnly: [lp]), judgedNow: today) == nil)
            #expect(Daemon.snapshotSharesDrift(saved: saved, now: Daemon.shareSlots([lp], readOnly: []), judgedNow: today)?.keep == false,
                    "made writable since: a change")
        }
    }

    @Test("a VM taken back running records no judged path (none judged by this process)")
    func adopted() {
        let c = launched([])
        var unjudged = c
        unjudged.shares.append(.init(tag: "share-1", hostPath: "/home/u/lp"))
        #expect(Daemon.launchedShares(unjudged) == [Daemon.ShareSlot(path: "/home/u/lp", readOnly: false, judged: nil)])
    }
}

/// The folder virtiofsd serves is the one judged: opened with no link
/// followed, and checked by what it is.
@Suite("The folder handed to virtiofsd (ShareRules pin)")
struct ShareRulesPinLinuxTests {
    private func open(_ p: String) -> Int32 { acl_open_dir_nofollow(p) }

    @Test("a folder swapped for a link to Bromure's data after it was judged isn't opened")
    func swappedForALink() async throws {
        try await withShareTree { _, home, ex in
            let sub = home + "/proj/app"
            let judged = try ShareRules.judge(sub, home: home, excluded: ex, alreadyShared: []).get()
            // The running workspace that writes ~/proj swaps it.
            try FileManager.default.removeItem(atPath: sub)
            try FileManager.default.createSymbolicLink(atPath: sub, withDestinationPath: home + "/own")
            #expect(open(judged) == -ELOOP)
            // A parent swapped instead.
            try FileManager.default.moveItem(atPath: home + "/proj", toPath: home + "/proj-was")
            try FileManager.default.createSymbolicLink(atPath: home + "/proj", withDestinationPath: home + "/own")
            try FileManager.default.createDirectory(atPath: home + "/own/app", withIntermediateDirectories: true)
            #expect(open(judged) == -ELOOP)
        }
    }

    /// Where openat2 answers ENOSYS (systemd's RestrictSUIDSGID= filter, as
    /// bromure-ac@.service runs it; a kernel before 5.6), the walk.
    @Test("without openat2, the walk refuses a link anywhere on the way just the same")
    func walkWithoutOpenat2() async throws {
        try await withShareTree { _, home, ex in
            let walk = { (p: String) -> Int32 in acl_open_dir_nofollow_walk(p) }
            let sub = home + "/proj/app"
            let judged = try ShareRules.judge(sub, home: home, excluded: ex, alreadyShared: []).get()
            let fd = walk(judged)
            try #require(fd >= 0)
            #expect(ShareRules.opened(fd)?.path == judged)
            close(fd)
            // ".", "//" and ".." as openat2 takes them (".." the real parent).
            let odd = walk(home + "/./proj//app/../app")
            try #require(odd >= 0)
            #expect(ShareRules.opened(odd)?.path == judged)
            close(odd)
            #expect(walk("proj/app") == -EINVAL)
            #expect(walk(home + "/nothing") == -ENOENT)
            FileManager.default.createFile(atPath: home + "/proj/file", contents: Data())
            #expect(walk(home + "/proj/file") == -ENOTDIR)
            try FileManager.default.removeItem(atPath: sub)
            try FileManager.default.createSymbolicLink(atPath: sub, withDestinationPath: home + "/own")
            #expect(walk(judged) == -ELOOP)
            try FileManager.default.moveItem(atPath: home + "/proj", toPath: home + "/proj-was")
            try FileManager.default.createSymbolicLink(atPath: home + "/proj", withDestinationPath: home + "/own")
            try FileManager.default.createDirectory(atPath: home + "/own/app", withIntermediateDirectories: true)
            #expect(walk(judged) == -ELOOP)
            // A magic link (/proc/self/cwd) is a link too.
            #expect(walk("/proc/self/cwd") == -ELOOP)
        }
    }

    @Test("what's opened passes; moved since, or one of Bromure's own, is refused")
    func checkOpened() async throws {
        try await withShareTree { base, home, ex in
            let fm = FileManager.default
            let app = home + "/proj/app"
            let fd = open(app)
            try #require(fd >= 0)
            defer { close(fd) }
            try ShareRules.checkOpened(fd, judged: app, managedIn: nil, home: home, excluded: ex)
            // Renamed after it was opened, another directory put there.
            try fm.moveItem(atPath: app, toPath: home + "/proj/moved")
            try fm.createDirectory(atPath: app, withIntermediateDirectories: false)
            #expect(throws: ShareRules.Refusal.self) { try ShareRules.checkOpened(fd, judged: app, managedIn: nil, home: home, excluded: ex) }
            // One of Bromure's own folders opened directly.
            let own = open(home + "/own/sub")
            try #require(own >= 0)
            defer { close(own) }
            do {
                try ShareRules.checkOpened(own, judged: home + "/own/sub", managedIn: nil, home: home, excluded: ex)
                Issue.record("Bromure's own folder passed")
            } catch let r as ShareRules.Refusal { #expect(r.reason.contains("inside Bromure's own data"), "\(r.reason)") }
            // The same folder under another mount, by its identity: the
            // directory opened is Bromure's own whatever its path says.
            let srv = open(base + "/srv/data")
            try #require(srv >= 0)
            defer { close(srv) }
            #expect(throws: ShareRules.Refusal.self) {
                try ShareRules.checkOpened(srv, judged: base + "/srv/data", managedIn: nil, home: home,
                                           excluded: [base + "/srv"], mounts: [ShareRules.Mount(device: "0:1", root: "/", point: "/")])
            }
            // A managed machine's: only inside the state dir.
            let p = open(home + "/proj")
            try #require(p >= 0)
            defer { close(p) }
            try ShareRules.checkOpened(p, judged: home + "/proj", managedIn: home, home: nil, excluded: [])
            #expect(throws: ShareRules.Refusal.self) { try ShareRules.checkOpened(p, judged: home + "/proj", managedIn: base + "/srv", home: nil, excluded: []) }
        }
    }

    @Test("virtiofsd is pointed at the inherited descriptor when one is given")
    func arguments() {
        var c = MachineConfig(name: "t", kernel: "/k", initrd: nil, cmdline: "", baseImage: "/b", overlay: "/o", vsockCID: 3, runDirectory: "/r")
        c.shares = [.init(tag: "share-1", hostPath: "/home/u/proj")]
        let a = c.virtiofsdArguments(0, sharedDir: "/proc/self/fd/3")
        #expect(a.starts(with: ["--shared-dir", "/proc/self/fd/3"]) && !a.contains("/home/u/proj"))
        #expect(c.virtiofsdArguments(0).starts(with: ["--shared-dir", "/home/u/proj"]))
    }
}
