import Foundation
import Testing
@testable import bromure_ac

@Suite("A server's folders, for a client's Add folder…")
struct HostFoldersTests {
    /// base/home/{Projects/app, .config, "a b&c=é", file.txt, out → base/outside, in → Projects}
    /// and base/{outside/secret, home-other}.
    private func withTree(_ body: (_ base: String, _ home: String) throws -> Void) throws {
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
        try body(base, home)
    }

    private func ask(_ folder: String?, _ home: String, confined: Bool, limit: Int = HostFolders.limit) -> (Int, [String: Any]) {
        let r = HostFolders.answer(HostFolders.requestPath(folder), home: home, confined: confined, limit: limit)
        return (r.status, r.body)
    }

    private func names(_ body: [String: Any]) -> Set<String> {
        Set((HostFolderListing(body)?.folders ?? []).map(\.name))
    }

    @Test("confined: the home folder and what's in it, folders only, and no way up")
    func confinedHome() throws {
        try withTree { _, home in
            let (status, body) = ask(nil, home, confined: true)
            #expect(status == 200)
            #expect(names(body) == ["Projects", ".config", "a b&c=é", "in"])   // no file, no link that leads out
            let l = try #require(HostFolderListing(body))
            #expect(l.path == home && l.parent == nil && l.confined && !l.truncated)
            let inside = try #require(HostFolderListing(ask(home + "/Projects", home, confined: true).1))
            #expect(inside.parent == home && inside.folders.map(\.path) == [home + "/Projects/app"])
        }
    }

    @Test("confined: outside is refused however it's asked for, and never named")
    func confinedOutside() throws {
        try withTree { base, home in
            for p in ["/", "/etc", base, base + "/outside", home + "/..", home + "/../outside", home + "/out",
                      home + "/out/secret", base + "/home-other", "~/..", "~/../outside", base + "/no-such", home + "/../no-such"] {
                let (status, body) = ask(p, home, confined: true)
                #expect(status == 403 && body["code"] as? String == "outside", "\(p)")
                #expect(body["folders"] == nil && body["path"] == nil, "\(p)")
            }
        }
    }

    @Test("a link that stays inside is followed, and ~ is the server's home")
    func linksAndTilde() throws {
        try withTree { _, home in
            #expect(ask(home + "/in", home, confined: true).1["path"] as? String == home + "/Projects")
            #expect(ask("~/Projects", home, confined: true).1["path"] as? String == home + "/Projects")
            #expect(ask("~", home, confined: true).1["path"] as? String == home)
        }
    }

    @Test("a home that is itself a link still opens")
    func linkedHome() throws {
        try withTree { base, home in
            try FileManager.default.createSymbolicLink(atPath: base + "/h", withDestinationPath: home)
            let (status, body) = ask(base + "/h/Projects", base + "/h", confined: true)
            #expect(status == 200 && body["path"] as? String == home + "/Projects")
        }
    }

    @Test("a Mac goes above the home folder")
    func unconfined() throws {
        try withTree { base, home in
            let l = try #require(HostFolderListing(ask(home, home, confined: false).1))
            #expect(l.parent == base && !l.confined && l.folders.contains { $0.name == "out" })
            #expect(names(ask(base, home, confined: false).1) == ["home", "home-other", "outside"])
            let root = try #require(HostFolderListing(ask("/", home, confined: false).1))
            #expect(root.parent == nil && root.folders.contains { $0.path == "/usr" })
        }
    }

    @Test("what can't be listed says why")
    func refusals() throws {
        try withTree { _, home in
            func refused(_ p: String) -> HostFolderError { let r = ask(p, home, confined: true); return HostFolderError(status: r.0, body: r.1) }
            #expect(refused(home + "/gone") == .missing)
            #expect(refused(home + "/file.txt") == .missing)
            #expect(ask("Projects", home, confined: true).0 == 400)
            #expect(ask(home + "\0/x", home, confined: true).0 == 400)
            chmod(home + "/.config", 0)
            defer { chmod(home + "/.config", 0o755) }
            #expect(refused(home + "/.config") == .unreadable)
            // An older server has no such route.
            #expect(HostFolderError(status: 404, body: ["error": "Not found"]) == .unsupported)
        }
    }

    @Test("names survive the trip, and a huge folder is cut and says so")
    func encodingAndLimit() throws {
        try withTree { _, home in
            #expect(ask(home + "/a b&c=é", home, confined: true).0 == 200)
            let l = try #require(HostFolderListing(ask(nil, home, confined: true, limit: 2).1))
            #expect(l.truncated && l.folders.count == 2)
        }
    }

    @Test("the control server answers it")
    func overTheSocket() async throws {
        let path = "/tmp/hf-\(UUID().uuidString.prefix(8)).sock"
        let server = ACAutomationServer(unixSocketPath: path)
        server.start()
        defer { server.stop(); unlink(path) }
        try await Task.sleep(for: .milliseconds(200))
        let r = try await Task.detached { try ControlClient(socketPath: path).request("GET", HostFolders.requestPath("/usr")) }.value
        let l = try #require(HostFolderListing(r.json))
        #expect(r.status == 200 && l.path == "/usr" && l.parent == "/" && l.folders.contains { $0.name == "bin" })
    }
}
