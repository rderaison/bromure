import Foundation
import Testing
@testable import ACLinux

/// A new home's size on the Linux server, as main sizes it on a Mac
/// (SessionDisk.resolvedHomeImageGB / newHomeDefaultGB): the daemon's
/// setting when set, else scaled to the free space where the VMs live; an
/// existing home grows only to a size of its own; a fat client is told
/// this host's default.
@Suite("Home sizing by free space")
struct HomeSizingTests {
    static let gib: UInt64 = 1 << 30

    @Test func theDefaultFollowsFreeSpaceUnlessSet() {
        #expect(Daemon.resolvedHomeImageGB(override: nil, freeBytes: 10 * Self.gib) == 8)
        #expect(Daemon.resolvedHomeImageGB(override: nil, freeBytes: 100 * Self.gib) == 12)
        #expect(Daemon.resolvedHomeImageGB(override: nil, freeBytes: 500 * Self.gib) == 16)
        #expect(Daemon.resolvedHomeImageGB(override: nil, freeBytes: nil) == 16, "unknown: the full default")
        #expect(Daemon.resolvedHomeImageGB(override: 48, freeBytes: 10 * Self.gib) == 48, "the setting wins")
        #expect(Daemon.resolvedHomeImageGB(override: 2, freeBytes: nil) == 8)
        #expect(Daemon.resolvedHomeImageGB(override: 4096, freeBytes: nil) == 1024)
    }

    @Test func freeSpaceIsMeasuredAtTheNearestExistingFolder() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let here = try #require(Daemon.freeBytes(near: dir))
        // A folder not made yet is measured at its nearest parent (the same
        // volume; other tests write meanwhile, so within a margin).
        let nested = try #require(Daemon.freeBytes(near: dir + "/vms/not-made-yet"))
        #expect((here > nested ? here - nested : nested - here) < 1 << 30, "\(here) vs \(nested)")
    }

    /// A home size raised while the VM was suspended: the restore keeps the
    /// home at the size the guest was saved with (macOS's wording); the next
    /// cold boot grows it.
    @Test func aRestoreKeepsTheHomeSizeUntilAColdBoot() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/home.img"
        try Daemon.ensureHomeImage(atPath: path, bytes: 8 << 30, floor: 0)
        let kept = try Daemon.homeImageNoteForLaunch(atPath: path, target: 16 << 30, setting: 16, restoring: true, floor: 0)
        #expect(kept == "saved state present — home image kept at its size until a cold boot")
        var st = stat()
        _ = stat(path, &st)
        #expect(st.st_size == 8 << 30)
        let grown = try Daemon.homeImageNoteForLaunch(atPath: path, target: 16 << 30, setting: 16, restoring: false, floor: 0)
        #expect(grown == "home image grown 8 GiB → 16 GiB (target 16 GiB)")
        _ = stat(path, &st)
        #expect(st.st_size == 16 << 30)
    }

    /// The smaller home's checkpoints go once it has grown, as macOS's do:
    /// not before (a restore defers the grow), and never the system disk's.
    @Test func aGrowDropsTheSmallerHomesCheckpoints() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/home.img"
        try Daemon.ensureHomeImage(atPath: path, bytes: 8 << 30, floor: 0)
        let home = VMCheckpoints.directory(dir, .home), disk = VMCheckpoints.directory(dir, .disk)
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        for f in [home + "/100.img", home + "/200.img", home + "/notes.txt", disk + "/100.img"] {
            try Data("x".utf8).write(to: URL(fileURLWithPath: f))
        }
        _ = try Daemon.homeImageNoteForLaunch(atPath: path, target: 16 << 30, setting: 16, restoring: true, floor: 0)
        _ = try Daemon.growHomeImageIfNeeded(atPath: path, target: 16 << 30, setting: nil, floor: 0)
        #expect(throws: (any Error).self) {
            _ = try Daemon.growHomeImageIfNeeded(atPath: path, target: 16 << 30, setting: 16, floor: .max)
        }
        #expect(VMCheckpoints.list(home).count == 2, "not grown: kept")
        _ = try Daemon.growHomeImageIfNeeded(atPath: path, target: 16 << 30, setting: 16, floor: 0)
        #expect(VMCheckpoints.list(home).isEmpty)
        #expect(FileManager.default.fileExists(atPath: home + "/notes.txt"), "checkpoints only")
        #expect(VMCheckpoints.list(disk).count == 1, "the system disk's stay")
    }

    @Test func aDefaultSizedHomeIsntGrownLater() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/home.img"
        try Daemon.ensureHomeImage(atPath: path, bytes: 8 << 30)
        // More room now: the default would be bigger, but it only sizes a new home.
        let kept = try Daemon.growHomeImageIfNeeded(atPath: path, target: 16 << 30, setting: nil)
        #expect(kept == "home image 8 GiB (default size, kept: the default only sizes a new home) — nothing to grow")
        var st = stat()
        _ = stat(path, &st)
        #expect(st.st_size == 8 << 30)
        // A size of its own grows it.
        #expect(try Daemon.growHomeImageIfNeeded(atPath: path, target: 16 << 30, setting: 16, floor: 0).contains("grown"))
    }
}

extension DaemonGlobalSuites {
    /// GET /storage/defaults and a workspace's storage reply say this
    /// host's new-home size (main 285c37f7: a remote editor shows the
    /// server's, not the client's).
    @Suite("Storage defaults", .serialized)
    struct StorageDefaultsTests {
        @Test func theServerSaysItsDefault() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let want = await d.newHomeDefaultGB()
            #expect([8, 12, 16].contains(want), "\(want)")
            let r = await d.storageDefaults()
            #expect(r.status == 200 && r.body["homeImageGB"] == .number(Double(want)))
            let prior = ProfileStore.defaultRootDir
            defer { ProfileStore.defaultRootDir = prior }
            ProfileStore.defaultRootDir = URL(fileURLWithPath: dir + "/state/profiles", isDirectory: true)
            let p = try ProfileStore().save(Profile(name: "sized", tool: .claude, authMode: .token))
            #expect(await d.storage(p)["defaultHomeGB"] == .number(Double(want)))
            await d.shutdown()
        }

        /// The editor's Storage pane says "Cloned from base v…" and when the
        /// image was built: both come from the server, in macOS's keys.
        @Test func theServerNamesItsBaseImage() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let p = Profile(name: "based", tool: .claude, authMode: .token)
            let stamp = await d.config.imageDir + "/base.version"
            try FileManager.default.createDirectory(atPath: (stamp as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            try? FileManager.default.removeItem(atPath: stamp)
            let none = await d.storage(p)
            #expect(none["baseVersion"] == nil && none["baseBuildDate"] == nil)
            try "201.3\n".write(toFile: stamp, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_798_000_000)],
                                                  ofItemAtPath: stamp)
            let s = await d.storage(p)
            #expect(s["baseVersion"] == .string("201.3"))
            #expect(s["baseBuildDate"] == .string("2026-12-23T04:26:40Z"))
            await d.shutdown()
        }
    }
}
