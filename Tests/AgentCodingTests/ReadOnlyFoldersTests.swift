import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// A shared Mac folder can be mounted read-only: its virtiofs share is
/// read-only in the hypervisor, so nothing in the VM -- root, a remount --
/// writes to the Mac.
@Suite("Read-only shared folders")
struct ReadOnlyFoldersTests {
    private static func src(_ path: String) throws -> String {
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: top.appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the read-only set survives a save and reload; an older profile has none")
    func codable() throws {
        var p = Profile(name: "w", tool: .claude, authMode: .token)
        p.folderPaths = ["/Users/me/src", "/Users/me/docs"]
        p.readOnlyFolderPaths = ["/Users/me/docs"]
        let back = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(p))
        #expect(back.readOnlyFolderPaths == ["/Users/me/docs"])
        // Not written when empty, and absent decodes to empty.
        p.readOnlyFolderPaths = []
        let json = try #require(String(data: JSONEncoder().encode(p), encoding: .utf8))
        #expect(!json.contains("readOnlyFolderPaths"))
        #expect(try JSONDecoder().decode(Profile.self, from: Data(json.utf8)).readOnlyFolderPaths.isEmpty)
    }

    /// Finding: "Remote menu keeps a removed folder's read-only setting when
    /// it is added again". The remote menu saves the whole document with only
    /// `folderPaths` changed; the removed folder's read-only mark stayed, and
    /// re-adding the folder mounted it read-only again, unasked.
    @Test("the finding: a removed folder's read-only mark goes; re-added, it's read-write")
    func removedFolderForgetsReadOnly() throws {
        var p = Profile(name: "w", tool: .claude, authMode: .token)
        p.folderPaths = ["/Users/me/src", "/Users/me/docs"]
        p.readOnlyFolderPaths = ["/Users/me/docs/"]
        // The remote menu: remove docs, save (the doc carries the old
        // read-only list back), then add it again and save.
        let removed = try ProfileDocument.merge(["folderPaths": ["/Users/me/src"],
                                                 "readOnlyFolderPaths": ["/Users/me/docs/"]], over: p).get()
        #expect(removed.readOnlyFolderPaths.isEmpty)
        let json = try #require(String(data: JSONEncoder().encode(removed), encoding: .utf8))
        #expect(!json.contains("readOnlyFolderPaths"))
        let readded = try ProfileDocument.merge(["folderPaths": ["/Users/me/src", "/Users/me/docs"]], over: removed).get()
        #expect(!readded.isFolderReadOnly("/Users/me/docs"))
        // A folder still shared keeps its mark, however it's spelled.
        let kept = try ProfileDocument.merge(["folderPaths": ["/Users/me/docs"]], over: p).get()
        #expect(kept.readOnlyFolderPaths == ["/Users/me/docs/"])
        #expect(kept.isFolderReadOnly("/Users/me/docs"))
        // A profile already saved with a stale mark sheds it on load.
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as? [String: Any])
        old["readOnlyFolderPaths"] = ["/Users/me/docs", "/Users/me/gone"]
        let d = try JSONDecoder().decode(Profile.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(d.readOnlyFolderPaths == ["/Users/me/docs"])
        #expect(Profile.readOnly(["/x", "/Y/"], of: ["/y"]) == ["/Y/"])
    }

    @Test("the finding, in one menu session: removed then re-added before or after a save, the folder is read-write")
    func remoteMenuRemoveThenReadd() throws {
        var p = Profile(name: "w", tool: .claude, authMode: .token)
        p.folderPaths = ["/Users/me/src", "/Users/me/docs"]
        p.readOnlyFolderPaths = ["/Users/me/src", "/Users/me/docs/"]
        // The menu's document, fetched once and saved whole.
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        var doc = try #require(JSONSerialization.jsonObject(with: enc.encode(p)) as? [String: Any])
        var folders = doc["folderPaths"] as? [String] ?? []
        RemoteMenuApp.dropReadOnly(of: folders.remove(at: 1), in: &doc)
        #expect(doc["readOnlyFolderPaths"] as? [String] == ["/Users/me/src"])
        folders.append("/Users/me/docs")
        doc["folderPaths"] = folders
        let saved = try ProfileDocument.merge(doc, over: p).get()
        #expect(!saved.isFolderReadOnly("/Users/me/docs"))
        #expect(saved.isFolderReadOnly("/Users/me/src"))
        // No list: nothing to drop, nothing added.
        var bare: [String: Any] = ["folderPaths": ["/a"]]
        RemoteMenuApp.dropReadOnly(of: "/a", in: &bare)
        #expect(bare["readOnlyFolderPaths"] == nil)
    }

    @Test("each share carries its read-only flag; names are unchanged")
    func shares() {
        let shares = SessionDisk.sharedFolders(["/a/src", "/b/src", "/c/docs"], readOnly: [Profile.folderKey("/b/src")])
        #expect(shares.map(\.mountName) == ["src", "src-2", "docs"])
        #expect(shares.map(\.readOnly) == [false, true, false])
        #expect(SessionDisk.sharedFolders(["/a/src"]).map(\.readOnly) == [false])
    }

    @Test("an entry spelled differently (a trailing slash, a dot segment) still marks its folder read-only")
    func sameFolderOtherSpelling() {
        var p = Profile(name: "w", tool: .claude, authMode: .token)
        p.folderPaths = ["/Users/me/docs", "/Users/me/src/"]
        p.readOnlyFolderPaths = ["/Users/me/docs/", "/Users/me/./src"]
        #expect(p.isFolderReadOnly("/Users/me/docs"))
        #expect(p.isFolderReadOnly("/Users/me/src/"))
        #expect(p.folderShareSignature == ["ro:/Users/me/docs", "ro:/Users/me/src/"])
        let disk = SessionDisk.sharedFolders(p.folderPaths, readOnly: Set(p.readOnlyFolderPaths.map(Profile.folderKey)))
        #expect(disk.map(\.readOnly) == [true, true])
        #expect(!p.isFolderReadOnly("/Users/me/docs2"))
        // Another case, as the Mac's disks read it.
        p.readOnlyFolderPaths = ["/users/ME/Docs"]
        #expect(p.isFolderReadOnly("/Users/me/docs"))
    }

    @Test("an entry naming the folder through a symlink still marks it read-only")
    func symlinkSpelling() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ro-link-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        let link = dir.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        var p = Profile(name: "w", tool: .claude, authMode: .token)
        p.folderPaths = [real.path]
        p.readOnlyFolderPaths = [link.path]
        #expect(p.isFolderReadOnly(real.path))
    }

    /// Finding: "Case-sensitive volumes cannot set independent modes for
    /// case-distinct folders". `folderKey` lowercased every path, so on a
    /// case-sensitive volume marking `Repo` read-only marked `repo` too.
    @Test("the finding: on a case-sensitive volume, Repo and repo each keep their own mode")
    func caseDistinctFolders() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("ro-case-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
#if os(Linux)
        // The temporary folder's volume tells case apart already.
        let mount = tmp.path
#else
        // A small case-sensitive APFS volume of our own.
        let image = tmp.appendingPathComponent("cs.sparseimage").path
        let mount = tmp.appendingPathComponent("mnt").path
        func hdiutil(_ args: [String]) -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return -1 }
            p.waitUntilExit()
            return p.terminationStatus
        }
        try #require(hdiutil(["create", "-size", "8m", "-fs", "Case-sensitive APFS", "-volname", "ro-case",
                              "-type", "SPARSE", image]) == 0)
        try #require(hdiutil(["attach", "-nobrowse", "-noverify", "-mountpoint", mount, image]) == 0)
        defer { _ = hdiutil(["detach", "-force", mount]) }
#endif

        let upper = mount + "/Repo", lower = mount + "/repo"
        try fm.createDirectory(atPath: upper, withIntermediateDirectories: false)
        try fm.createDirectory(atPath: lower, withIntermediateDirectories: false)
        var p = Profile(name: "w", tool: .claude, authMode: .token)
        p.folderPaths = [upper, lower]
        p.readOnlyFolderPaths = [upper]
        #expect(p.isFolderReadOnly(upper))
        #expect(!p.isFolderReadOnly(lower), "the working directory stays writable")
        #expect(p.folderShareSignature == ["ro:" + upper, lower])
        let disk = SessionDisk.sharedFolders(p.folderPaths, readOnly: Set(p.readOnlyFolderPaths.map(Profile.folderKey)))
        #expect(disk.map(\.readOnly) == [true, false])
        // And the other way round.
        p.readOnlyFolderPaths = [lower]
        #expect(!p.isFolderReadOnly(upper) && p.isFolderReadOnly(lower))

        // An entry that can't be looked up (here: no such folder) still
        // marks a folder spelled like it read-only: doubt errs toward it.
        let entryOnly = mount + "/Notes"
        try fm.createDirectory(atPath: mount + "/notes", withIntermediateDirectories: false)
        p.folderPaths = [mount + "/notes"]
        p.readOnlyFolderPaths = [entryOnly]
        #expect(p.isFolderReadOnly(mount + "/notes"))
    }

    @Test("on a case-insensitive volume an entry in another case is still the same folder")
    func caseInsensitiveSameFolder() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ro-ci-\(UUID().uuidString)")
        let real = dir.appendingPathComponent("Docs")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let other = dir.appendingPathComponent("docs").path
        // Only meaningful where the temporary folder's volume ignores case.
        guard fm.fileExists(atPath: other) else { return }
        var p = Profile(name: "w", tool: .claude, authMode: .token)
        p.folderPaths = [real.path]
        p.readOnlyFolderPaths = [other]
        #expect(p.isFolderReadOnly(real.path))
    }

    @MainActor
    @Test("turning read-only on or off needs a cold boot, like adding a folder")
    func restartRequired() {
        var a = Profile(name: "w", tool: .claude, authMode: .token)
        a.folderPaths = ["/x", "/y"]
        var b = a
        #expect(a.folderShareSignature == b.folderShareSignature)
        b.readOnlyFolderPaths = ["/y"]
        #expect(a.folderShareSignature != b.folderShareSignature)
#if !os(Linux)   // the fat client's
        #expect(RemoteHostController.restartRequiringChanges(from: a, to: b))
#endif
        // A stale entry for a folder no longer shared changes nothing.
        var c = a
        c.readOnlyFolderPaths = ["/gone"]
        #expect(a.folderShareSignature == c.folderShareSignature)
    }

    @Test("the hypervisor share is read-only for a read-only folder; every folder-change check reads it")
    func wiring() throws {
        let vm = try Self.src("Sources/AgentCoding/UbuntuSandboxVM.swift")
        #expect(vm.contains("directory: VZSharedDirectory(url: share.url, readOnly: share.readOnly)"))
        #expect(!vm.contains("VZSharedDirectory(url: share.url, readOnly: false)"))
        let ac = try Self.src("Sources/AgentCoding/BromureAC.swift")
        #expect(!ac.contains("original.folderPaths != profile.folderPaths"))
        #expect(!ac.contains("existing.folderPaths != incoming.folderPaths"))
        #expect(!ac.contains("old.folderPaths != new.folderPaths"))
        let fc = try Self.src("Sources/AgentCoding/FatClientController.swift")
        #expect(!fc.contains("old.folderPaths != new.folderPaths"))
        // The API's upsert (shared with Linux) refuses a folder change while suspended.
        let edits = try Self.src("Sources/AgentCoding/ProfileEdits.swift")
        #expect(edits.contains("existing.folderShareSignature != incoming.folderShareSignature"))
        #expect(!edits.contains("existing.folderPaths != incoming.folderPaths"))
    }
}
