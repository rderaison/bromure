import Foundation
import Testing
@testable import ACLinux

/// base/home/{proj/app, own/sub (Bromure's), to-own → own, to-out → base/srv, to-proj → proj}
/// base/{srv/data, run-own (Bromure's, outside the home)}.
func withShareTree<T>(_ body: (_ base: String, _ home: String, _ excluded: [String]) async throws -> T) async throws -> T {
    let fm = FileManager.default
    let made = try shortTempDir()
    defer { try? fm.removeItem(atPath: made) }
    let base = String(cString: realpath(made, nil)), home = base + "/home"
    for d in ["home/proj/app", "home/own/sub", "srv/data", "run-own"] {
        try fm.createDirectory(atPath: base + "/" + d, withIntermediateDirectories: true)
    }
    try fm.createSymbolicLink(atPath: home + "/to-own", withDestinationPath: home + "/own")
    try fm.createSymbolicLink(atPath: home + "/to-out", withDestinationPath: base + "/srv")
    try fm.createSymbolicLink(atPath: home + "/to-proj", withDestinationPath: home + "/proj")
    return try await body(base, home, [home + "/own", base + "/run-own"])
}

@Suite("What a Linux server lets a workspace share (ShareRules)")
struct ShareRulesLinuxTests {
    private func judge(_ p: String, _ home: String?, _ ex: [String], kept: [String] = []) -> Result<String, ShareRules.Refusal> {
        ShareRules.judge(p, home: home, excluded: ex, alreadyShared: kept)
    }
    private func ok(_ r: Result<String, ShareRules.Refusal>) -> String? {
        if case .success(let v) = r { return v }
        return nil
    }
    private func refusal(_ r: Result<String, ShareRules.Refusal>) -> String? {
        if case .failure(let e) = r { return e.reason }
        return nil
    }

    @Test("rule 1: Bromure's own folders, what's in them, and links there are never shared, kept or not")
    func ownFolders() async throws {
        try await withShareTree { base, home, ex in
            for p in [home + "/own", home + "/own/sub", home + "/own/missing/x", home + "/to-own", home + "/to-own/sub",
                      home + "/proj/../own", home + "/proj/../to-own/sub", base + "/run-own", base + "/run-own/x"] {
                let why = refusal(judge(p, home, ex, kept: [p]))
                #expect(why?.contains("inside Bromure's own data") == true, "\(p): \(why ?? "allowed")")
                #expect(why?.contains(p) == true, "the sentence names the folder asked for")
            }
        }
    }

    @Test("rule 3: a folder holding one of Bromure's own is refused, kept or not")
    func holdingOwnFolders() async throws {
        try await withShareTree { base, home, ex in
            for p in [home, home + "/", base, "/", home + "/proj/..", base + "/home/../home"] {
                let why = refusal(judge(p, home, ex, kept: [p]))
                #expect(why?.contains("holds Bromure's own data") == true, "\(p): \(why ?? "allowed")")
            }
        }
    }

    @Test("rule 2: a new folder outside the home is refused; one already shared is kept, however it's spelled")
    func outsideTheHome() async throws {
        try await withShareTree { base, home, ex in
            for p in [base + "/srv", base + "/srv/data", home + "/to-out", home + "/to-out/data", home + "/../srv",
                      home + "/proj/missing/../../../srv", base + "/srv/missing/x"] {
                let why = refusal(judge(p, home, ex))
                #expect(why?.contains("only folders in your home folder") == true, "\(p): \(why ?? "allowed")")
            }
            #expect(ok(judge(base + "/srv", home, ex, kept: [base + "/srv"])) == base + "/srv")
            #expect(ok(judge(home + "/to-out", home, ex, kept: [base + "/srv"])) == base + "/srv", "same folder, other spelling")
            #expect(ok(judge(base + "/srv/", home, ex, kept: [base + "/srv"])) == base + "/srv")
            #expect(refusal(judge(base + "/srv/data", home, ex, kept: [base + "/srv"])) != nil, "a folder inside a kept one is a new one")
        }
    }

    @Test("inside the home: allowed, as judged (links followed, a missing path by its nearest parent)")
    func insideTheHome() async throws {
        try await withShareTree { _, home, ex in
            #expect(ok(judge(home + "/proj", home, ex)) == home + "/proj")
            #expect(ok(judge(home + "/to-proj/app", home, ex)) == home + "/proj/app", "virtiofsd gets the target")
            #expect(ok(judge(home + "/proj/new/deeper", home, ex)) == home + "/proj/new/deeper")
            #expect(ok(judge(home + "/proj/new/../app", home, ex)) == home + "/proj/app")
            #expect(refusal(judge("proj", home, ex))?.contains("full path") == true)
            #expect(refusal(judge("", home, ex)) != nil)
        }
    }

    @Test("a home that can't be read: every new folder is outside, kept ones still start")
    func noHome() async throws {
        try await withShareTree { base, home, ex in
            let why = refusal(judge(home + "/proj", nil, ex))
            #expect(why?.contains("can't open yours") == true, "\(why ?? "allowed")")
            #expect(ok(judge(base + "/srv", nil, ex, kept: [base + "/srv"])) == base + "/srv")
            #expect(refusal(judge(home + "/own", nil, ex, kept: [home + "/own"])) != nil, "rule 1 still")
        }
    }

    @Test("checkSave: folders left as they were pass (start judges them); any change judges them all")
    func checkSave() async throws {
        try await withShareTree { base, home, ex in
            var p = Profile(name: "x", tool: .claude, authMode: .token)
            p.folderPaths = [base + "/srv", home + "/own"]
            try ShareRules.checkSave(p, alreadyShared: p.folderPaths, home: home, excluded: ex)
            let before = p.folderPaths
            p.folderPaths = [base + "/srv"]
            try ShareRules.checkSave(p, alreadyShared: before, home: home, excluded: ex)
            p.folderPaths = [base + "/srv", home + "/own", home + "/proj"]
            #expect(throws: ShareRules.Refusal.self) { try ShareRules.checkSave(p, alreadyShared: before, home: home, excluded: ex) }
            p.readOnlyFolderPaths = [home + "/own"]
            #expect(throws: ShareRules.Refusal.self, "read-only makes no difference") {
                try ShareRules.checkSave(p, alreadyShared: [base + "/srv"], home: home, excluded: ex)
            }
        }
    }
}

extension DaemonGlobalSuites {
    /// Every way a folder gets in, on a daemon whose home holds its own state
    /// (a single-user server's): home = the daemon's temp dir.
    @Suite("What a Linux server lets a workspace share: saves, routes, starts", .serialized)
    @MainActor
    struct ShareRulesDaemonLinuxTests {
        struct World {
            let d: Daemon, dir: String, home: String, outside: String, host: LinuxSessionHost
            @MainActor var store: ProfileStore { host.store }
        }

        static func withWorld(_ body: (World) async throws -> Void) async throws {
            let (d, _, made) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: made) }
            let dir = String(cString: realpath(made, nil))
            let out = try shortTempDir()
            defer { try? FileManager.default.removeItem(atPath: out) }
            let outside = String(cString: realpath(out, nil)) + "/srv"
            for f in [dir + "/proj/app", outside + "/data"] {
                try FileManager.default.createDirectory(atPath: f, withIntermediateDirectories: true)
            }
            let priorRoot = ProfileStore.defaultRootDir, priorHome = Daemon.hostFoldersHome
            ProfileStore.defaultRootDir = URL(fileURLWithPath: d.config.stateDir + "/profiles", isDirectory: true)
            Daemon.hostFoldersHome = { dir }
            Daemon.launchHookForTesting.withLockedValue { $0 = { _ in throw CancellationError() } }
            defer {
                ProfileStore.shareGuard = nil
                ProfileStore.defaultRootDir = priorRoot
                Daemon.hostFoldersHome = priorHome
                Daemon.launchHookForTesting.withLockedValue { $0 = nil }
            }
            let host = LinuxSessionHost(daemon: d, stateDir: d.config.stateDir)
            let priorHost = LinuxSessionHost.shared
            LinuxSessionHost.shared = host
            defer { LinuxSessionHost.shared = priorHost }
            try await body(World(d: d, dir: dir, home: dir, outside: outside, host: host))
            await d.shutdown()
        }

        /// A workspace saved as it was before the rules (no guard), then the rules on.
        static func existing(_ w: World, _ name: String, _ folders: [String]) throws -> Profile {
            ProfileStore.shareGuard = nil
            var p = w.store.newProfileFromTemplate(name: name)
            p.folderPaths = folders
            p = try w.store.save(p)
            Daemon.installShareGuard(w.d.config)
            return p
        }

        @Test("a save of any kind: new folders judged, nothing written when refused, kept ones kept")
        func saves() async throws {
            try await Self.withWorld { w in
                Daemon.installShareGuard(w.d.config)
                let state = w.d.config.stateDir
                var p = w.store.newProfileFromTemplate(name: "fine")
                p.folderPaths = [w.home + "/proj", w.home + "/proj/not-yet"]
                _ = try w.store.save(p)
                for (folders, says) in [([w.outside], "only folders in your home folder"), ([w.home], "holds Bromure's own data"),
                                        ([state + "/profiles"], "inside Bromure's own data"),
                                        ([w.home + "/proj/../state"], "inside Bromure's own data")] {
                    var n = w.store.newProfileFromTemplate(name: "no-\(UUID().uuidString.prefix(6))")
                    n.folderPaths = folders
                    do { _ = try w.store.save(n); Issue.record("\(folders) saved") } catch let r as ShareRules.Refusal {
                        #expect(r.reason.contains(says), "\(folders): \(r.reason)")
                    }
                    #expect(!FileManager.default.fileExists(atPath: w.store.profileDirectory(for: n).path), "nothing written")
                }
                // A link in the home to the state dir.
                try FileManager.default.createSymbolicLink(atPath: w.home + "/st", withDestinationPath: state)
                var l = w.store.newProfileFromTemplate(name: "link")
                l.folderPaths = [w.home + "/st/vms"]
                #expect(throws: ShareRules.Refusal.self) { try w.store.save(l) }

                // An existing workspace with /srv: an unrelated edit saves, it keeps /srv, a new outside one is refused.
                var e = try Self.existing(w, "has-srv", [w.outside])
                e.name = "renamed"
                e = try w.store.save(e)
                e.folderPaths.append(w.home + "/proj")
                e = try w.store.save(e)
                #expect(e.folderPaths == [w.outside, w.home + "/proj"])
                var more = e
                more.folderPaths.append(w.outside + "/data")
                #expect(throws: ShareRules.Refusal.self) { try w.store.save(more) }
                #expect(w.store.storedFolderPaths(id: e.id) == [w.outside, w.home + "/proj"])
                // Another store (not this daemon's: a test's, a tool's) isn't judged.
                let other = ProfileStore(rootDir: URL(fileURLWithPath: w.outside + "/../profiles", isDirectory: true))
                var o = other.newProfileFromTemplate(name: "elsewhere")
                o.folderPaths = [w.outside]
                _ = try other.save(o)
                // A duplicate carries the outside folder over.
                let copy = try w.store.duplicate(e, named: "copy")
                #expect(copy.folderPaths == e.folderPaths)
            }
        }

        @Test("the preferences template: a new outside folder refused; a workspace made from it keeps the template's")
        func template() async throws {
            try await Self.withWorld { w in
                ProfileStore.shareGuard = nil
                var t = w.store.loadTemplate()
                t.folderPaths = [w.outside]
                try w.store.saveTemplate(t)
                Daemon.installShareGuard(w.d.config)
                var n = w.store.newProfileFromTemplate(name: "from-template")
                #expect(n.folderPaths == [w.outside])
                n = try w.store.save(n)
                t.folderPaths = [w.outside, w.outside + "/data"]
                #expect(throws: ShareRules.Refusal.self) { try w.store.saveTemplate(t) }
                #expect(w.store.loadTemplate().folderPaths == [w.outside])
                t.folderPaths = [w.d.config.stateDir]
                #expect(throws: ShareRules.Refusal.self) { try w.store.saveTemplate(t) }
            }
        }

        @Test("the routes: create, PUT and PATCH say which folder and why, and change nothing")
        func routes() async throws {
            try await Self.withWorld { w in
                Daemon.installShareGuard(w.d.config)
                let name = "srv-\(UUID().uuidString.prefix(6))"
                let made = await w.d.createProfile(.object(["name": .string(name), "tool": "claude", "authMode": "token",
                                                            "folderPaths": .array([.string(w.outside)])]))
                #expect(made.status == 400 && (made.body["error"]?.stringValue ?? "").contains(w.outside), "\(made.status) \(made.body)")
                #expect(!w.store.loadAll().contains { $0.name == name })
                #expect(!(await w.d.registry.records.contains { $0.name == name }))

                let e = try Self.existing(w, "route-srv", [w.outside])
                let id = e.id.uuidString
                let rename = await w.d.handle(ControlRequest(method: "PATCH", path: "/profiles/" + id, body: ["name": "route-srv-2"]))
                #expect(rename.status == 200, "\(rename.body)")
                let put = await w.d.handle(ControlRequest(method: "PUT", path: "/profiles/" + id,
                                                          body: ["folderPaths": .array([.string(w.outside), .string(w.d.config.stateDir + "/mitm")])]))
                #expect(put.status == 400 && (put.body["error"]?.stringValue ?? "").contains("Bromure's own data"), "\(put.body)")
                #expect(w.store.storedFolderPaths(id: e.id) == [w.outside])
                let inside = await w.d.handle(ControlRequest(method: "PATCH", path: "/profiles/" + id,
                                                             body: ["folderPaths": .array([.string(w.outside), .string(w.home + "/proj")])]))
                #expect(inside.status == 200, "\(inside.body)")
            }
        }

        @Test("vm run -v: refused with the folder and why, nothing saved")
        func vmRunMounts() async throws {
            try await Self.withWorld { w in
                Daemon.installShareGuard(w.d.config)
                for (m, says) in [(w.outside, "only folders in your home folder"), (w.d.config.stateDir, "inside Bromure's own data")] {
                    let name = "run-\(UUID().uuidString.prefix(6))"
                    guard case .failure(let r) = await w.d.vmRunWorkspace(.object(["name": .string(name), "mounts": .array([.string(m)])])) else {
                        Issue.record("\(m) mounted"); continue
                    }
                    #expect(r.response.status == 403 && (r.response.body["error"]?.stringValue ?? "").contains(says), "\(r.response.body)")
                    #expect(r.response.body["refusedFolder"] == .string(m))
                    #expect(!w.store.loadAll().contains { $0.name == name })
                }
            }
        }

        @Test("a start: an existing workspace with /srv starts; with Bromure's own folder, or a link swapped there, it doesn't")
        func starts() async throws {
            try await Self.withWorld { w in
                // Kept outside folder, and a link in the home: judged to their targets.
                try FileManager.default.createSymbolicLink(atPath: w.home + "/lp", withDestinationPath: w.home + "/proj")
                let ok = try Self.existing(w, "start-srv", [w.outside, w.home + "/lp"])
                var vm = RepairMarksTests.stopped(ok.id.uuidString.lowercased())
                vm.name = "start-srv"
                try await w.d.registerForTesting(vm)
                let judged = try await w.d.judgedShareFolders(vm)
                #expect(judged == [w.outside, w.home + "/proj"])
                #expect(await w.d.hiddenSharedFolders(vm) == nil)
                // The link swapped to the state dir between save and start.
                try FileManager.default.removeItem(atPath: w.home + "/lp")
                try FileManager.default.createSymbolicLink(atPath: w.home + "/lp", withDestinationPath: w.d.config.stateDir)
                await #expect(throws: ShareRules.Refusal.self) { try await w.d.judgedShareFolders(vm) }
                let refused = await w.d.start(vm)
                #expect(refused.status == 409 && (refused.body["error"]?.stringValue ?? "").contains("Bromure's own data"), "\(refused.body)")

                // An existing workspace saved with the mitm folder before the rules.
                let bad = try Self.existing(w, "start-mitm", [w.d.config.stateDir + "/mitm"])
                var vm2 = RepairMarksTests.stopped(bad.id.uuidString.lowercased())
                vm2.name = "start-mitm"
                vm2.cid = 4
                try await w.d.registerForTesting(vm2)
                let r = await w.d.start(vm2)
                #expect(r.status == 409 && r.body["hiddenFolders"] == .array([.string(w.d.config.stateDir + "/mitm")]), "\(r.body)")
                // An unrelated edit of it still saves (its start keeps refusing).
                var renamed = bad
                renamed.name = "start-mitm-2"
                _ = try w.store.save(renamed)
            }
        }

        @Test("a home the daemon can't open counts as none: every new share is refused at save")
        func unopenableHome() async throws {
            try await Self.withWorld { w in
                Daemon.installShareGuard(w.d.config)
                let missing = w.dir + "/no-such-home"
                Daemon.hostFoldersHome = { missing }
                #expect(Daemon.shareHome() == nil)
                var n = w.store.newProfileFromTemplate(name: "hidden-home")
                n.folderPaths = [missing + "/proj"]
                do { _ = try w.store.save(n); Issue.record("saved under a missing home") } catch let r as ShareRules.Refusal {
                    #expect(r.reason.contains("can't open yours"), "\(r.reason)")
                }
                let shut = w.outside + "/../shut-home"
                try FileManager.default.createDirectory(atPath: shut + "/proj", withIntermediateDirectories: true)
                chmod(shut, 0)
                defer { chmod(shut, 0o755) }
                Daemon.hostFoldersHome = { shut }
                if geteuid() != 0 {
                    #expect(Daemon.shareHome() == nil)
                    // Under it, nothing can be looked at either (ProtectHome's
                    // /home): said as a home it can't open.
                    n.folderPaths = [shut + "/proj"]
                    do { _ = try w.store.save(n); Issue.record("saved under a shut home") } catch let r as ShareRules.Refusal {
                        #expect(r.reason.contains("can't open yours"), "\(r.reason)")
                    }
                    // Kept, it can't be judged: said as that.
                    let kept = ShareRules.judge(shut + "/proj", home: nil, excluded: [], alreadyShared: [shut + "/proj"])
                    if case .failure(let r) = kept { #expect(r.reason.contains("can't look at every folder"), "\(r.reason)") }
                    else { Issue.record("a kept folder under a shut home was judged") }
                }
                Daemon.hostFoldersHome = { "" }
                #expect(Daemon.shareHome() == nil)
                Daemon.hostFoldersHome = { w.home }
                #expect(Daemon.shareHome() == w.home)
            }
        }

        @Test("a multi-user daemon's own folders are its whole state root (a system account's home is in it)")
        func multiUserStateRoot() async throws {
            try await Self.withWorld { w in
                var c = w.d.config
                c.multiUser = false
                #expect(!Daemon.hostFoldersExcluded(c).contains(MultiUserAdmin.stateRoot))
                c.multiUser = true
                let ex = Daemon.hostFoldersExcluded(c)
                #expect(ex.contains(MultiUserAdmin.stateRoot))
                // `admin add`'s account: its passwd home is its StateDirectory.
                let home = MultiUserAdmin.stateRoot + "/someone"
                for p in [home, home + "/proj", MultiUserAdmin.stateRoot + "/other/x", MultiUserAdmin.stateRoot + "/secrets"] {
                    let r = ShareRules.judge(p, home: home, excluded: ex, alreadyShared: [p], mounts: [])
                    if case .failure(let why) = r { #expect(why.reason.contains("Bromure's own data"), "\(why.reason)") }
                    else { Issue.record("\(p) shared") }
                }
            }
        }

        @Test("a share spelled through a link keeps its own name in the guest; virtiofsd gets the target")
        func linkKeepsItsName() async throws {
            try await Self.withWorld { w in
                try FileManager.default.createSymbolicLink(atPath: w.home + "/lp", withDestinationPath: w.home + "/proj")
                let p = try Self.existing(w, "named", [w.home + "/lp"])
                var vm = RepairMarksTests.stopped(p.id.uuidString.lowercased())
                vm.name = "named"
                try await w.d.registerForTesting(vm)
                let judged = try await w.d.judgedShareFolders(vm)
                #expect(judged == [w.home + "/proj"])
                let meta = w.dir + "/meta-named"
                try FileManager.default.createDirectory(atPath: meta, withIntermediateDirectories: true)
                try await w.d.writeSharesFile(vm, meta: meta)
                #expect(try String(contentsOfFile: meta + "/shares.txt", encoding: .utf8) == "1 lp\n", "~/lp in the guest, not ~/proj")
            }
        }

        @Test("a VM taken back running with a share the rules refuse: said by name, not stopped")
        func adoptionWarns() async throws {
            try await Self.withWorld { w in
                let bad = try Self.existing(w, "adopted-mitm", [w.d.config.stateDir + "/mitm"])
                var vm = RepairMarksTests.stopped(bad.id.uuidString.lowercased())
                vm.name = "adopted-mitm"
                try await w.d.registerForTesting(vm)
                let warning = try #require(await w.d.adoptedShareWarning(vm))
                #expect(warning.contains("'adopted-mitm'") && warning.contains("keeps it until it's restarted"), "\(warning)")
                let fine = try Self.existing(w, "adopted-fine", [w.home + "/proj"])
                var vm2 = RepairMarksTests.stopped(fine.id.uuidString.lowercased())
                vm2.name = "adopted-fine"
                vm2.cid = 5
                try await w.d.registerForTesting(vm2)
                #expect(await w.d.adoptedShareWarning(vm2) == nil)
            }
        }

        @Test("a managed machine shares only the daemon's own folders")
        func managedMachine() async throws {
            try await Self.withWorld { w in
                var rec = RepairMarksTests.stopped()
                rec.folders = [w.d.config.stateDir + "/vms/x"]
                rec.kube = UUID().uuidString.lowercased()
                let judged = try await w.d.judgedShareFolders(rec)
                let realState = String(cString: realpath(w.d.config.stateDir, nil)!)
                #expect(judged == [realState + "/vms/x"])
                rec.folders = [w.outside]
                await #expect(throws: ShareRules.Refusal.self) { try await w.d.judgedShareFolders(rec) }
            }
        }
    }
}

/// The gaps found in review: a link past a "..", a dangling link, the same
/// folder under another mount, a home that can't be opened.
@Suite("ShareRules: links, mounts and homes that hide where a folder is")
struct ShareRulesHidingLinuxTests {
    private func refused(_ r: Result<String, ShareRules.Refusal>) -> String? {
        if case .failure(let e) = r { return e.reason }
        return nil
    }
    /// No component of `p` is a link.
    private func linkFree(_ p: String) -> Bool {
        var at = ""
        for c in p.split(separator: "/") {
            at += "/" + c
            var st = stat()
            if lstat(at, &st) == 0, st.st_mode & S_IFMT == S_IFLNK { return false }
        }
        return true
    }

    @Test("a link reached past a missing part and a '..' is followed; a dangling one is judged by its target")
    func linksPastMissingParts() async throws {
        try await withShareTree { base, home, _ in
            let fm = FileManager.default
            try fm.createDirectory(atPath: home + "/.local/mitm", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: home + "/link", withDestinationPath: home + "/.local/mitm")
            try fm.createSymbolicLink(atPath: home + "/dangling", withDestinationPath: home + "/.local/later")
            try fm.createSymbolicLink(atPath: home + "/rel", withDestinationPath: "proj/../.local/mitm")
            try fm.createSymbolicLink(atPath: home + "/loop", withDestinationPath: home + "/loop")
            let own = [home + "/.local/mitm", home + "/.local/later"]
            #expect(ShareRules.resolved(home + "/missing/../link") == home + "/.local/mitm")
            #expect(ShareRules.resolved(home + "/missing/x/../../link/sub") == home + "/.local/mitm/sub")
            #expect(ShareRules.resolved(home + "/dangling") == home + "/.local/later")
            #expect(ShareRules.resolved(home + "/dangling/x") == home + "/.local/later/x")
            #expect(ShareRules.resolved(home + "/rel") == home + "/.local/mitm")
            #expect(ShareRules.resolved(home + "/loop") == nil)
            for p in [home + "/missing/../link", home + "/missing/x/../../link/sub", home + "/dangling", home + "/rel",
                      home + "/proj/../missing/../dangling/x"] {
                let why = refused(ShareRules.judge(p, home: home, excluded: own, alreadyShared: [p]))
                #expect(why?.contains("inside Bromure's own data") == true, "\(p): \(why ?? "allowed")")
            }
            #expect(refused(ShareRules.judge(home + "/loop", home: home, excluded: own, alreadyShared: [])) != nil)
            // Whatever is allowed holds no link.
            try fm.createSymbolicLink(atPath: home + "/pl", withDestinationPath: "proj")
            for p in [home + "/pl/app", home + "/missing/../pl/app", home + "/to-proj/../to-proj/app", base + "/home/pl/new"] {
                guard case .success(let at) = ShareRules.judge(p, home: home, excluded: own, alreadyShared: []) else {
                    Issue.record("\(p) refused"); continue
                }
                #expect(linkFree(at) && at.hasPrefix(home + "/proj"), "\(p) -> \(at)")
            }
        }
    }

    @Test("a folder that can't be looked at on the way isn't judged")
    func unreadableOnTheWay() async throws {
        guard geteuid() != 0 else { return }
        try await withShareTree { _, home, ex in
            try FileManager.default.createDirectory(atPath: home + "/shut/in", withIntermediateDirectories: true)
            chmod(home + "/shut", 0)
            defer { chmod(home + "/shut", 0o755) }
            let why = refused(ShareRules.judge(home + "/shut/in", home: home, excluded: ex, alreadyShared: []))
            #expect(why?.contains("can't look at every folder") == true, "\(why ?? "allowed")")
        }
    }

    /// This host's own layout (bromure-setup-environment): /opt/bromure is
    /// the filesystem, /var/lib/bromure-ac/<user> its state/<user>.
    static let mountinfo = """
        43 1 259:2 / / rw,relatime shared:1 - ext4 /dev/nvme0n1p2 rw
        254 43 0:48 / /opt/bromure rw,noatime shared:219 - btrfs /dev/loop0 rw
        253 43 0:48 /state/bob /var/lib/bromure-ac/bob rw,noatime shared:219 - btrfs /dev/loop0 rw
        261 43 0:48 /image /var/lib/bromure-ac-image rw,noatime shared:219 - btrfs /dev/loop0 rw
        270 43 0:48 /state/bob/bromure-ac/vms /srv/with\\040space rw - btrfs /dev/loop0 rw
        """

    @Test("Bromure's folder under another mount: inside it and above it are refused, kept or not")
    func bindMounts() throws {
        let mounts = try #require(ShareRules.mounts(Self.mountinfo))
        #expect(mounts.contains { $0.point == "/srv/with space" }, "escapes undone")
        let own = "/var/lib/bromure-ac/bob/bromure-ac"
        #expect(Set(ShareRules.aliases(of: own, in: mounts)) == [own, "/opt/bromure/state/bob/bromure-ac", "/srv/with space"])
        func judge(_ p: String) -> String? {
            refused(ShareRules.judge(p, home: "/var/lib/bromure-ac/bob", excluded: [own], alreadyShared: [p], mounts: mounts, id: { _ in nil }))
        }
        for p in ["/opt/bromure/state/bob/bromure-ac/mitm", "/opt/bromure/state/bob/bromure-ac", "/srv/with space/x"] {
            #expect(judge(p)?.contains("inside Bromure's own data") == true, "\(p)")
        }
        for p in ["/opt/bromure", "/opt/bromure/state", "/opt/bromure/state/bob", "/srv"] {
            #expect(judge(p)?.contains("holds Bromure's own data") == true, "\(p)")
        }
        #expect(judge("/opt/bromure/state/alice") == nil, "another user's state is not this daemon's (and not readable to it)")
        #expect(judge("/opt/other") == nil)
        let none = refused(ShareRules.judge("/opt/x", home: nil, excluded: [own], alreadyShared: ["/opt/x"], mounts: nil))
        #expect(none?.contains("can't read where its folders are mounted") == true, "no mount table: nothing shared")
    }

    @Test("the same folder by a path no mount line tells (device and inode): refused")
    func sameIdentity() async throws {
        try await withShareTree { base, home, ex in
            let own = home + "/own", other = base + "/srv"
            let ownID = try #require(ShareRules.fileID(own))
            let id: (String) -> ShareRules.FileID? = { $0 == other ? ownID : ShareRules.fileID($0) }
            let why = refused(ShareRules.judge(other + "/data", home: home, excluded: ex, alreadyShared: [other + "/data"],
                                               mounts: [ShareRules.Mount(device: "0:1", root: "/", point: "/")], id: id))
            #expect(why?.contains("inside Bromure's own data") == true, "\(why ?? "allowed")")
        }
    }

    @Test("on this host, if it is set up as a shared server: /opt/bromure is refused, and so is the state under it")
    func thisHostsMounts() throws {
        let mounts = try #require(ShareRules.mounts())
        guard let m = mounts.first(where: { $0.point.hasPrefix("/var/lib/bromure-ac/") }) else { return }
        let own = m.point + "/bromure-ac"
        let aliases = ShareRules.aliases(of: own, in: mounts)
        #expect(aliases.count > 1, "\(own) is mounted elsewhere too: \(aliases)")
        for p in ["/opt/bromure", "/opt/bromure/state"] where FileManager.default.fileExists(atPath: p) {
            #expect(refused(ShareRules.judge(p, home: nil, excluded: [own], alreadyShared: [p])) != nil, "\(p)")
        }
    }

    @Test("HostFolders: a link past a missing part, or dangling, lists and names nothing")
    func hostFoldersPaths() async throws {
        try await withShareTree { _, home, ex in
            try FileManager.default.createSymbolicLink(atPath: home + "/dangling", withDestinationPath: home + "/own/later")
            for p in [home + "/missing/../to-own", home + "/missing/../to-out", home + "/dangling", home + "/to-own", home + "/to-out"] {
                let r = HostFolders.answer(HostFolders.requestPath(p), home: home, confined: true, excluding: ex)
                #expect(r.status != 200 && r.body["folders"] == nil, "\(p): \(r.status)")
            }
        }
    }
}
