import Foundation
import Testing
@testable import ACLinux

/// A Linux server's folders, for a client's Add folder… (as
/// Tests/AgentCodingTests/HostFoldersTests.swift): a server is always
/// confined to its user's home folder.
/// base/home/{Projects/app, .config, "a b&c=é", file.txt, out → base/outside, in → Projects}
/// and base/{outside/secret, home-other}.
private func withTree<T>(_ body: (_ base: String, _ home: String) async throws -> T) async throws -> T {
    let fm = FileManager.default
    let made = fm.temporaryDirectory.appendingPathComponent("hf-\(UUID().uuidString)")
    try fm.createDirectory(at: made, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: made) }
    let base = String(cString: realpath(made.path, nil)), home = base + "/home"
    for d in ["home/Projects/app", "home/.config", "home/a b&c=é", "outside/secret", "home-other"] {
        try fm.createDirectory(atPath: base + "/" + d, withIntermediateDirectories: true)
    }
    try Data("x".utf8).write(to: URL(fileURLWithPath: home + "/file.txt"))
    try fm.createSymbolicLink(atPath: home + "/out", withDestinationPath: base + "/outside")
    try fm.createSymbolicLink(atPath: home + "/in", withDestinationPath: home + "/Projects")
    return try await body(base, home)
}

private func names(_ body: [String: Any]) -> Set<String> {
    Set((HostFolderListing(body)?.folders ?? []).map(\.name))
}

@Suite("A Linux server's folders, for a client's Add folder…")
struct HostFoldersLinuxTests {
    private func ask(_ folder: String?, _ home: String, limit: Int = HostFolders.limit) -> (Int, [String: Any]) {
        let r = HostFolders.answer(HostFolders.requestPath(folder), home: home, confined: true, limit: limit)
        return (r.status, r.body)
    }

    @Test("the home folder and what's in it, folders only, and no way up")
    func confinedHome() async throws {
        try await withTree { _, home in
            let (status, body) = ask(nil, home)
            #expect(status == 200)
            #expect(names(body) == ["Projects", ".config", "a b&c=é", "in"])   // no file, no link that leads out
            let l = try #require(HostFolderListing(body))
            #expect(l.path == home && l.parent == nil && l.confined && !l.truncated)
            let inside = try #require(HostFolderListing(ask(home + "/Projects", home).1))
            #expect(inside.parent == home && inside.folders.map(\.path) == [home + "/Projects/app"])
        }
    }

    @Test("outside is refused however it's asked for, and never named")
    func confinedOutside() async throws {
        try await withTree { base, home in
            for p in ["/", "/etc", base, base + "/outside", home + "/..", home + "/../outside", home + "/out",
                      home + "/out/secret", base + "/home-other", "~/..", "~/../outside", base + "/no-such", home + "/../no-such"] {
                let (status, body) = ask(p, home)
                #expect(status == 403 && body["code"] as? String == "outside", "\(p)")
                #expect(body["folders"] == nil && body["path"] == nil, "\(p)")
            }
        }
    }

    @Test("a link that stays inside is followed, and ~ is the server's home")
    func linksAndTilde() async throws {
        try await withTree { _, home in
            #expect(ask(home + "/in", home).1["path"] as? String == home + "/Projects")
            #expect(ask("~/Projects", home).1["path"] as? String == home + "/Projects")
            #expect(ask("~", home).1["path"] as? String == home)
        }
    }

    @Test("a home that is itself a link still opens")
    func linkedHome() async throws {
        try await withTree { base, home in
            try FileManager.default.createSymbolicLink(atPath: base + "/h", withDestinationPath: home)
            let (status, body) = ask(base + "/h/Projects", base + "/h")
            #expect(status == 200 && body["path"] as? String == home + "/Projects")
        }
    }

    @Test("what can't be listed says why")
    func refusals() async throws {
        try await withTree { _, home in
            func refused(_ p: String) -> HostFolderError { let r = ask(p, home); return HostFolderError(status: r.0, body: r.1) }
            #expect(refused(home + "/gone") == .missing)
            #expect(refused(home + "/file.txt") == .missing)
            #expect(ask("Projects", home).0 == 400)
            #expect(ask(home + "\0/x", home).0 == 400)
            chmod(home + "/.config", 0)
            defer { chmod(home + "/.config", 0o755) }
            // Root reads it anyway: only a normal user is told it can't.
            if geteuid() != 0 { #expect(refused(home + "/.config") == .unreadable) }
            #expect(HostFolderError(status: 404, body: ["error": "Not found"]) == .unsupported)
        }
    }

    @Test("an excluded folder is outside: not listed, not opened, not named, nor what links to it")
    func excluded() async throws {
        try await withTree { base, home in
            func ask(_ p: String?, excluding: [String]) -> (Int, [String: Any]) {
                let r = HostFolders.answer(HostFolders.requestPath(p), home: home, confined: true, excluding: excluding)
                return (r.status, r.body)
            }
            // Excluded as it is, and as a link to it: the same.
            for fence in [home + "/Projects", home + "/in"] {
                let (status, body) = ask(nil, excluding: [fence])
                #expect(status == 200 && names(body) == [".config", "a b&c=é"], "\(fence): Projects and the link to it are left out")
                for p in [home + "/Projects", home + "/Projects/app", home + "/in", home + "/in/app", "~/Projects", home + "/Projects/../Projects",
                          home + "/Projects/no-such"] {
                    let (s, b) = ask(p, excluding: [fence])
                    #expect(s == 403 && b["code"] as? String == "outside" && b["path"] == nil && b["folders"] == nil, "\(fence): \(p)")
                    #expect(b["error"] as? String == ask(base + "/outside", excluding: []).1["error"] as? String, "said as outside is")
                }
                #expect(ask(home + "/.config", excluding: [fence]).0 == 200, "the rest still opens")
            }
            // A folder that isn't there excludes nothing; the home itself, everything.
            #expect(names(ask(nil, excluding: [base + "/no-such"]).1).count == 4)
            #expect(ask(nil, excluding: [home]).0 == 403 && ask(home + "/Projects", excluding: [base]).0 == 403)
        }
    }

    @Test("a home that can't be read says so, and nothing else is tried")
    func unreadableHome() async throws {
        try await withTree { base, home in
            // As ProtectHome hides /home: the home can't even be resolved.
            try FileManager.default.createDirectory(atPath: base + "/locked/me", withIntermediateDirectories: true)
            chmod(base + "/locked", 0)
            defer { chmod(base + "/locked", 0o755) }
            if geteuid() != 0 {
                for p in [nil, "~", base + "/locked/me", "/etc", home] as [String?] {
                    let r = HostFolders.answer(HostFolders.requestPath(p), home: base + "/locked/me", confined: true)
                    #expect(r.status == 403 && r.body["code"] as? String == "unreadable" && r.body["path"] == nil, "\(p ?? "nil")")
                }
                // A home that resolves but can't be listed.
                chmod(home, 0)
                defer { chmod(home, 0o755) }
                let r = HostFolders.answer(HostFolders.requestPath(nil), home: home, confined: true)
                #expect(r.status == 403 && r.body["code"] as? String == "unreadable")
            }
            // No home at all (no passwd entry): the same.
            let none = HostFolders.answer(HostFolders.requestPath(nil), home: "", confined: true)
            #expect(none.status == 403 && none.body["code"] as? String == "unreadable")
        }
    }

    @Test("names survive the trip, and a huge folder is cut and says so")
    func encodingAndLimit() async throws {
        try await withTree { _, home in
            #expect(ask(home + "/a b&c=é", home).0 == 200)
            let l = try #require(HostFolderListing(ask(nil, home, limit: 2).1))
            #expect(l.truncated && l.folders.count == 2)
        }
    }
}

extension DaemonGlobalSuites {
    /// The route, through Daemon.handle, as a client's request arrives:
    /// queries as written on the wire, %2F included.
    @Suite("A Linux server's folders: GET /host-folders", .serialized)
    struct HostFoldersRouteLinuxTests {
        @Test("only the home folder and what's under it answer; .., %2F.. and a link out are refused")
        func throughTheRouter() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try await withTree { base, home in
                let prior = Daemon.hostFoldersHome
                Daemon.hostFoldersHome = { home }
                defer { Daemon.hostFoldersHome = prior }
                func get(_ path: String) async -> ControlResponse {
                    await d.handle(ControlRequest(method: "GET", path: path, body: .object([:])))
                }
                let raw = home.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? home

                let plain = await get("/host-folders")
                #expect(plain.status == 200 && plain.body["path"] == .string(home), "\(plain.body)")
                let tilde = await get("/host-folders?path=~")
                #expect(tilde.status == 200 && tilde.body["path"] == .string(home))
                let sub = await get(HostFolders.requestPath(home + "/Projects"))
                #expect(sub.status == 200 && sub.body["path"] == .string(home + "/Projects") && sub.body["parent"] == .string(home))
                var names: [String] = []
                if case .array(let list)? = plain.body["folders"] { names = list.compactMap { $0["name"]?.stringValue } }
                #expect(Set(names) == ["Projects", ".config", "a b&c=é", "in"], "the link out isn't listed")

                for q in ["/", "/etc", "%2F", "%2Fetc", "%2F..", "~%2F..", "~/..", "~%2F..%2Foutside",
                          raw + "%2F..", raw + "%2F..%2Foutside", raw + "%2Fout", raw + "%2Fout%2Fsecret",
                          HostFolders.requestPath(home + "/..").dropFirst((HostFolders.route + "?path=").count).description,
                          HostFolders.requestPath(base + "/outside").dropFirst((HostFolders.route + "?path=").count).description] {
                    let r = await get("/host-folders?path=" + q)
                    #expect(r.status == 403 && r.body["code"] == .string("outside"), "\(q) -> \(r.status) \(r.body)")
                    #expect(r.body["folders"] == nil && r.body["path"] == nil, "\(q): nothing outside named")
                }
                #expect(await get("/host-folders?path=%ZZ").status == 400, "not percent-decodable")
                #expect(await get("/host-folders?path=Projects").status == 400, "not a full path")
                #expect(await get(HostFolders.requestPath(home + "/gone")).status == 404)
            }
            await d.shutdown()
        }

        @Test("the daemon's own folders are never listed or opened, even inside the home, even through a link")
        func daemonFoldersExcluded() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let prior = Daemon.hostFoldersHome
            defer { Daemon.hostFoldersHome = prior }
            func get(_ path: String) async -> ControlResponse {
                await d.handle(ControlRequest(method: "GET", path: path, body: .object([:])))
            }
            let state = d.config.stateDir, runtime = d.config.runtimeDir
            try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: runtime, withIntermediateDirectories: true)
            // A home that holds them (a single-user daemon's ~/.local/state…).
            let real = String(cString: realpath(dir, nil))
            Daemon.hostFoldersHome = { real }
            let listed = await get("/host-folders")
            #expect(listed.status == 200, "\(listed.body)")
            var shown: [String] = []
            if case .array(let list)? = listed.body["folders"] { shown = list.compactMap { $0["path"]?.stringValue } }
            for own in [state, runtime] {
                let at = String(cString: realpath(own, nil))
                #expect(!shown.contains { HostFolders.contains(at, $0) || $0 == at }, "\(own) listed: \(shown)")
                let r = await get(HostFolders.requestPath(own))
                #expect(r.status == 403 && r.body["code"] == .string("outside") && r.body["path"] == nil, "\(own): \(r.body)")
            }
            // A link in the home to the state dir.
            try await withTree { _, home in
                try FileManager.default.createSymbolicLink(atPath: home + "/st", withDestinationPath: state)
                Daemon.hostFoldersHome = { home }
                let l = await get("/host-folders")
                var names: [String] = []
                if case .array(let list)? = l.body["folders"] { names = list.compactMap { $0["name"]?.stringValue } }
                #expect(!names.contains("st"), "\(names)")
                for q in [home + "/st", home + "/st/profiles"] {
                    let r = await get(HostFolders.requestPath(q))
                    #expect(r.status == 403 && r.body["code"] == .string("outside"), "\(q): \(r.body)")
                }
            }
            // No passwd home: unreadable, never the state dir.
            Daemon.hostFoldersHome = { "" }
            let none = await get("/host-folders")
            #expect(none.status == 403 && none.body["code"] == .string("unreadable"), "\(none.body)")
            await d.shutdown()
        }

        @Test("the home is the passwd entry's, not $HOME")
        func passwdHome() {
            var pw = passwd(), result: UnsafeMutablePointer<passwd>?
            var buf = [CChar](repeating: 0, count: 16384)
            #expect(getpwuid_r(geteuid(), &pw, &buf, buf.count, &result) == 0 && result != nil)
            #expect(Daemon.passwdHome() == String(cString: pw.pw_dir))
        }
    }
}
