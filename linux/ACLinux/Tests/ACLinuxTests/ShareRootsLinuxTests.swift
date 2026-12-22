import Foundation
import Testing
@testable import ACLinux

/// The folders a server's admin lets accounts share from
/// (/etc/bromure-ac/share-roots), here a list of the test's own, owned by
/// the test's user in place of root.
@Suite("Folders an admin lets every account share from (ShareRoots)")
struct ShareRootsLinuxTests {
    final class Said: @unchecked Sendable {
        var lines: [String] = []
        func callAsFunction(_ l: String) { lines.append(l) }
    }

    /// base/etc/share-roots (0644, in a 0755 folder) with `text`.
    private func list(_ base: String, _ text: String) throws -> String {
        let dir = base + "/etc"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        chmod(dir, 0o755)
        let f = dir + "/share-roots"
        try? FileManager.default.removeItem(atPath: f)
        try text.write(toFile: f, atomically: false, encoding: .utf8)
        chmod(f, 0o644)
        return f
    }

    @Test("no list is none, and says nothing; root's alone is read; otherwise it is ignored, said why")
    func trust() async throws {
        try await withShareTree { base, _, ex in
            let me = getuid(), said = Said()
            func roots(_ f: String, owner: uid_t = getuid()) -> [String] {
                ShareRoots.current(excluded: ex, path: f, owner: owner, top: base, say: { said($0) })
            }
            #expect(roots(base + "/etc/share-roots").isEmpty)
            #expect(roots(base + "/nowhere/share-roots").isEmpty)
            #expect(said.lines.isEmpty)
            let f = try list(base, "# shared projects\n\n  \(base)/srv  \n")
            #expect(roots(f) == [base + "/srv"])
            #expect(said.lines.isEmpty)
            // Someone else's (here: not the owner required).
            #expect(roots(f, owner: me &+ 1).isEmpty)
            #expect(said.lines.last?.contains("a folder above it") == true, "\(said.lines)")
            // Writable by the group, or by anyone.
            for m: mode_t in [0o664, 0o646] {
                chmod(f, m)
                said.lines = []
                #expect(roots(f).isEmpty)
                #expect(said.lines.last?.contains("writable by no one else") == true, "\(said.lines)")
            }
            chmod(f, 0o644)
            // Its folder writable by others.
            chmod(base + "/etc", 0o777)
            said.lines = []
            #expect(roots(f).isEmpty)
            #expect(said.lines.last?.contains("\(base)/etc, a folder above it") == true, "\(said.lines)")
            chmod(base + "/etc", 0o755)
            // Any folder further up, up to the top (here the test's own).
            var bs = stat()
            stat(base, &bs)
            chmod(base, 0o775)
            said.lines = []
            #expect(roots(f).isEmpty)
            #expect(said.lines.last?.contains("\(base), a folder above it") == true, "\(said.lines)")
            chmod(base, bs.st_mode & 0o7777)
            #expect(roots(f) == [base + "/srv"])
            // A folder above it that is a link.
            try FileManager.default.moveItem(atPath: base + "/etc", toPath: base + "/etc-real")
            try FileManager.default.createSymbolicLink(atPath: base + "/etc", withDestinationPath: base + "/etc-real")
            said.lines = []
            #expect(roots(f).isEmpty)
            #expect(said.lines.last?.contains("is a link") == true, "\(said.lines)")
            try FileManager.default.removeItem(atPath: base + "/etc")
            try FileManager.default.moveItem(atPath: base + "/etc-real", toPath: base + "/etc")
            // A link to a list (that one trusted) is not the list.
            let real = base + "/etc/real-roots"
            try FileManager.default.moveItem(atPath: f, toPath: real)
            try FileManager.default.createSymbolicLink(atPath: f, withDestinationPath: real)
            said.lines = []
            #expect(roots(f).isEmpty)
            #expect(said.lines.last?.contains("link") == true)
            // Not a file.
            try FileManager.default.removeItem(atPath: f)
            try FileManager.default.createDirectory(atPath: f, withIntermediateDirectories: false)
            said.lines = []
            #expect(roots(f).isEmpty)
            #expect(said.lines.last?.contains("plain file") == true)
        }
    }

    @Test("an entry that isn't a full path, is /, or holds or lies in Bromure's own is ignored, said why")
    func entries() async throws {
        try await withShareTree { base, home, ex in
            let said = Said()
            try FileManager.default.createSymbolicLink(atPath: base + "/srv-link", withDestinationPath: base + "/srv")
            let text = """
                srv/data
                /
                /./
                \(base)
                \(home)/own/sub
                \(home)/to-own
                \(base)/run-own
                \(base)/srv-link
                \(base)/srv
                \(base)/new/not-yet
                """
            let roots = ShareRoots.entries(text, excluded: ex, mounts: ShareRules.mounts(), say: { said($0) })
            // Links resolved; a duplicate once; a folder not there yet kept as written.
            #expect(roots == [base + "/srv", base + "/new/not-yet"])
            #expect(said.lines.count == 7, "\(said.lines)")
            #expect(said.lines[0].contains("not a full path"))
            #expect(said.lines[1].contains("whole disk") && said.lines[2].contains("whole disk"))
            for l in said.lines[3...6] { #expect(l.contains("Bromure's own"), "\(l)") }
            // Mounts unreadable: nothing told apart, nothing taken.
            #expect(ShareRoots.entries("\(base)/srv", excluded: ex, mounts: nil, say: { said($0) }).isEmpty)
        }
    }

    @Test("a new share in a listed folder saves, judged through links; outside, or Bromure's own, it doesn't")
    func judged() async throws {
        try await withShareTree { base, home, ex in
            let roots = [base + "/srv"]
            func judge(_ p: String, home h: String? = home, roots r: [String] = roots) -> Result<String, ShareRules.Refusal> {
                ShareRules.judge(p, home: h, excluded: ex, alreadyShared: [], roots: r)
            }
            #expect((try? judge(base + "/srv/data").get()) == base + "/srv/data")
            #expect((try? judge(base + "/srv").get()) == base + "/srv")
            // Through a link in the home folder (~/to-out → base/srv).
            #expect((try? judge(home + "/to-out/data").get()) == base + "/srv/data")
            // A link in the listed folder that leads out of it.
            try FileManager.default.createSymbolicLink(atPath: base + "/srv/away", withDestinationPath: base + "/elsewhere")
            if case .failure(let r) = judge(base + "/srv/away", home: nil) {
                #expect(r.reason.contains("the ones this server's admin listed (\(base)/srv)"), "\(r.reason)")
            } else { Issue.record("a link out of the listed folder was shared") }
            if case .failure(let r) = judge(base + "/elsewhere") {
                #expect(r.reason.contains("your home folder (\(home)) or in the ones this server's admin listed"), "\(r.reason)")
            } else { Issue.record("outside shared") }
            // Bromure's own, even inside a listed folder (a list that slipped
            // past ShareRoots.entries' filter).
            for p in [base + "/run-own", base + "/run-own/x", home + "/own/sub"] {
                if case .failure(let r) = judge(p, roots: [base, home]) { #expect(r.reason.contains("Bromure's own"), "\(r.reason)") }
                else { Issue.record("\(p) shared") }
            }
            // The save rule takes the list.
            var p = Profile(name: "srv", tool: .claude, authMode: .token)
            p.folderPaths = [base + "/srv/data"]
            #expect(throws: ShareRules.Refusal.self) { try ShareRules.checkSave(p, alreadyShared: [], home: home, excluded: ex) }
            try ShareRules.checkSave(p, alreadyShared: [], home: home, excluded: ex, roots: roots)
        }
    }

    @Test("/host-folders: listed folders start a listing when the home can't; inside one, confined to it")
    func hostFolders() async throws {
        try await withShareTree { base, home, ex in
            let roots = [base + "/srv"]
            func ask(_ q: String, home h: String) -> (status: Int, body: [String: Any]) {
                Daemon.hostFoldersAnswer(q, home: h, excluding: ex, roots: roots)
            }
            func paths(_ b: [String: Any]) -> [String] { (b["folders"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String } }
            // A home that can't be read (a multi-user account's): the listed folders, at "/".
            for q in ["/host-folders", "/host-folders?path=", "/host-folders?path=%2F", "/host-folders?path=~"] {
                let r = ask(q, home: base + "/no-such-home")
                #expect(r.status == 200, "\(q)")
                #expect(r.body["path"] as? String == "/" && r.body["parent"] == nil)
                #expect(paths(r.body) == roots)
                #expect(HostFolderListing(r.body)?.folders.map(\.path) == roots, "a client reads it")
            }
            // Inside one: its folders, never above it.
            var r = ask("/host-folders?path=" + base + "/srv", home: base + "/no-such-home")
            #expect(r.status == 200 && paths(r.body) == [base + "/srv/data"])
            #expect(r.body["parent"] == nil && r.body["home"] as? String == base + "/srv")
            r = ask("/host-folders?path=" + base + "/srv/data", home: base + "/no-such-home")
            #expect(r.status == 200 && r.body["parent"] as? String == base + "/srv")
            // Outside every one, and not the start: refused as before.
            for q in [base + "/run-own", base, base + "/srv/../run-own"] {
                r = ask("/host-folders?path=" + q, home: base + "/no-such-home")
                #expect(r.status == 403 && r.body["code"] as? String == "outside", "\(q): \(r.body)")
            }
            // A folder of the home folder that isn't there: still "missing".
            r = ask("/host-folders?path=" + home + "/nothing", home: home)
            #expect(r.status == 404 && r.body["code"] as? String == "missing", "\(r.body)")
            r = ask("/host-folders?path=" + base + "/elsewhere", home: home)
            #expect(r.status == 403 && (r.body["error"] as? String)?.contains("admin listed") == true, "\(r.body)")
            // A home that can be read: its listing, the listed folders named
            // beside it, and theirs reachable by path.
            r = ask("/host-folders", home: home)
            #expect(r.status == 200 && r.body["path"] as? String == home)
            #expect((r.body["roots"] as? [[String: Any]])?.compactMap { $0["path"] as? String } == roots)
            r = ask("/host-folders?path=" + base + "/srv", home: home)
            #expect(r.status == 200 && paths(r.body) == [base + "/srv/data"])
            // No list: exactly as before.
            let before = HostFolders.answer("/host-folders", home: home, confined: true, excluding: ex)
            let now = Daemon.hostFoldersAnswer("/host-folders", home: home, excluding: ex, roots: [])
            #expect(now.status == before.status && now.body["roots"] == nil && paths(now.body) == paths(before.body))
        }
    }

    @Test("a save names the folders it accepted that are read-only on this server")
    func readOnlyNotice() async throws {
        try await withShareTree { base, _, _ in
            #expect(Daemon.readOnlyHere([base + "/srv", base + "/srv/not-yet"]).isEmpty)
            // A read-only mount of this host's, if there is one (a snap, a
            // credentials folder); a multi-user daemon sees /srv this way.
            let ro = (ShareRules.mounts() ?? []).map(\.point).first { p in
                var sv = statvfs()
                return access(p, X_OK) == 0 && statvfs(p, &sv) == 0 && sv.f_flag & UInt(ST_RDONLY) != 0 && p != "/"
            }
            guard let ro else { return }
            #expect(Daemon.readOnlyHere([ro, ro + "/not-there/x", base + "/srv"]) == [ro, ro + "/not-there/x"])
            let notes = Daemon.shareNotices(["name": "t", "folderPaths": [base + "/srv", ro]])
            #expect(notes.count == 1 && notes[0].contains("“\(ro)” is read-only on this server"), "\(notes)")
            // One the workspace shares read-only anyway (marked, as the save
            // answer's readOnlyFolderPaths names it): no notice; unmarked: one.
            let sub = ro + "/not-there"
            #expect(Daemon.shareNotices(["name": "t", "folderPaths": [ro, sub], "readOnlyFolderPaths": [ro]])
                == ["“\(sub)” is read-only on this server: the workspace can read it but not write to it."])
            #expect(Daemon.shareNotices(["name": "t", "folderPaths": [ro], "readOnlyFolderPaths": [ro + "/"]]).isEmpty)
            #expect(Daemon.shareNotices(["name": "t", "folderPaths": [ro], "readOnlyFolderPaths": [String]()]).count == 1)
        }
    }
}
