import Foundation
import Testing
@testable import bromure_ac
import SandboxEngine

/// A new workspace has 2 GB of RAM on every host; its home follows the free space it will draw on, down to 8 GB.
/// Once a home exists, no default grows it (`vm.homeImageGB` included):
/// only a size of its own, or a migration, does.
@Suite("New workspaces: RAM and home")
struct VMSizingDefaultsTests {
    private static let gib: UInt64 = 1 << 30

    @Test("RAM: 2 GB, also from preferences saved with the size the host once gave; a chosen one stays")
    func memory() throws {
        #expect(Profile(name: "n", tool: .claude, authMode: .token).memoryGB == 2)
        let root = testTemp.appendingPathComponent("vmram-\(UUID().uuidString)/profiles")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let store = ProfileStore(rootDir: root)
        #expect(store.newProfileFromTemplate(name: "a").memoryGB == 2)
        /// The template as an older version left it.
        func old(_ gb: Int) throws {
            var t = store.loadTemplate(); t.memoryGB = gb
            try store.saveTemplate(t)
            var doc = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.templateURL)) as? [String: Any])
            #expect(doc.removeValue(forKey: "memoryChosen") as? Bool == true)
            try JSONSerialization.data(withJSONObject: doc).write(to: store.templateURL)
        }
        let former = Profile.formerDefaultMemoryGB()
        try old(former)
        #expect(store.newProfileFromTemplate(name: "b").memoryGB == 2)
        try old(former + 2)
        #expect(store.newProfileFromTemplate(name: "c").memoryGB == former + 2)
        // Chosen from now on, that very size included.
        var t = store.loadTemplate(); t.memoryGB = former
        try store.saveTemplate(t)
        #expect(store.newProfileFromTemplate(name: "d").memoryGB == former)
    }

    @Test("home: 8 GB under 64 GB free, 12 GB under 128 GB, 16 GB above; unknown free space → 16")
    func homeTiers() {
        let tiers: [(UInt64, Int)] = [(0, 8), (5, 8), (63, 8), (64, 12), (100, 12), (127, 12),
                                      (128, 16), (500, 16), (4000, 16)]
        for (free, gb) in tiers {
            #expect(SessionDisk.scaledHomeImageGB(freeBytes: free * Self.gib) == gb, "\(free) GB free")
        }
        #expect(SessionDisk.scaledHomeImageGB(freeBytes: nil) == 16)
        // Never below what the editor allows.
        #expect(SessionDisk.scaledHomeImageGB(freeBytes: 0) >= ProfileEditorView.minHomeGB)
    }

    @Test("vm.homeImageGB wins over the free-space scale, within 8 GB…1 TB")
    func overrideWins() {
        let key = "vm.homeImageGB"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { saved.map { UserDefaults.standard.set($0, forKey: key) } ?? UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        #expect(SessionDisk.resolvedHomeImageGB(freeBytes: 10 * Self.gib) == 8)
        UserDefaults.standard.set(48, forKey: key)
        #expect(SessionDisk.resolvedHomeImageGB(freeBytes: 10 * Self.gib) == 48)
        UserDefaults.standard.set(2, forKey: key)
        #expect(SessionDisk.resolvedHomeImageGB(freeBytes: 500 * Self.gib) == 8)
    }

    @Test("free space is read where the home will be, or its nearest existing parent")
    func freeNear() throws {
        let missing = testTemp
            .appendingPathComponent("no-such-\(UUID().uuidString)/profiles/X", isDirectory: true)
        let free = SessionDisk.freeBytes(near: missing)
        let there = EphemeralDisk.freeBytes(at: testTemp.path)
        let (a, b) = (try #require(free), try #require(there))
        #expect(max(a, b) - min(a, b) < Self.gib, "same volume (other tests write meanwhile)")
    }

    @Test("an existing home isn't grown by a default or the override; its own size or a migration grows it")
    func growOnlyWhenAsked() throws {
        let key = "vm.homeImageGB"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { saved.map { UserDefaults.standard.set($0, forKey: key) } ?? UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        let root = testTemp.appendingPathComponent("vmsize-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProfileStore(rootDir: root)
        var p = Profile(name: "h", tool: .claude, authMode: .token)
        var disk = SessionDisk(profile: p, store: store, baseDiskURL: URL(fileURLWithPath: "/dev/null"))
        // A home made small (a full disk at the time).
        try FileManager.default.createDirectory(at: disk.homeImageURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: disk.homeImageURL.path, contents: nil)
        let h = try FileHandle(forWritingTo: disk.homeImageURL)
        try h.truncate(atOffset: 4 * Self.gib); try h.close()
        func size() throws -> UInt64 {
            (try FileManager.default.attributesOfItem(atPath: disk.homeImageURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        }
        #expect(!disk.homeGrowsToTarget)
        let note = try disk.growHomeImageIfNeeded()
        #expect(try size() == 4 * Self.gib, "\(note)")
        #expect(note.contains("default size, kept"))
        // Its own size grows it.
        p.homeImageGB = 10
        disk = SessionDisk(profile: p, store: store, baseDiskURL: URL(fileURLWithPath: "/dev/null"))
        #expect(disk.homeGrowsToTarget)
        _ = try disk.growHomeImageIfNeeded()
        #expect(try size() == 10 * Self.gib)
        // The app-wide override sizes new homes only (manual: Advanced).
        p.homeImageGB = nil
        disk = SessionDisk(profile: p, store: store, baseDiskURL: URL(fileURLWithPath: "/dev/null"))
        UserDefaults.standard.set(32, forKey: key)
        #expect(!disk.homeGrowsToTarget)
        _ = try disk.growHomeImageIfNeeded()
        #expect(try size() == 10 * Self.gib)
        // A migration does grow it.
        disk.migrateHomeThisBoot = true
        #expect(disk.homeGrowsToTarget)
        _ = try disk.growHomeImageIfNeeded()
        #expect(try size() == 64 * Self.gib)
    }
}
