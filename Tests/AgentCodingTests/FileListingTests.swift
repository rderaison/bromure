import Foundation
import Testing
@testable import bromure_ac

/// "The machine didn't answer" in the Files pane: the list waited for git
/// status, and one lost request was waited on for its whole timeout.
@MainActor
@Suite("The Files pane lists before it asks git")
struct FileListingTests {
    private final class Guest {
        var statusCalls = 0, listCalls = 0, priorities: [GuestPriority] = []
        var list: (Int) async throws -> String = { _ in FileListingTests.listing() }
        var status: (Int) async throws -> String = { _ in FileListingTests.b64("\u{2}/r\u{1} M a.txt\0") }
    }
    nonisolated static func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }
    nonisolated static func listing(repo: Bool = true) -> String {
        b64((repo ? "/r" : "") + "\u{3}\u{2}/r\u{1}fa.txt\0dsub\0\u{3}" + (repo ? "/r\n" : ""))
    }

    private func model(_ g: Guest) -> FileExplorerModel {
        let m = FileExplorerModel()
        m.execProvider = { _, command, _ in
            if command.contains("status --porcelain") {
                g.statusCalls += 1
                return try await g.status(g.statusCalls)
            }
            g.listCalls += 1
            g.priorities.append(GuestPriority.current)
            return try await g.list(g.listCalls)
        }
        m.setLocation(profileID: UUID(), cwd: "/r", repoRoot: nil)
        return m
    }

    private func until(_ ok: () -> Bool) async {
        for _ in 0..<1000 where !ok() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @Test("a git status that doesn't answer leaves the files on show")
    func slowStatus() async {
        let g = Guest()
        g.status = { _ in try await Task.sleep(nanoseconds: 60_000_000_000); return "" }
        let m = model(g)
        await until { !m.rootNodes.isEmpty }
        #expect(Set(m.rootNodes.map(\.name)) == ["a.txt", "sub"])
        #expect(!m.loading && m.loadError == nil && m.repoRoot == "/r")
        #expect(g.priorities == [.user])
    }

    @Test("the marks land after the list, and one lost status keeps them")
    func marks() async {
        let g = Guest()
        let m = model(g)
        await until { !m.statuses.isEmpty }
        #expect(m.statuses["a.txt"] != nil)
        g.status = { _ in throw GuestExecError.busy }
        await m.refresh()
        #expect(m.statuses["a.txt"] != nil && !m.statusFailed)
        await m.refresh()
        #expect(m.statuses.isEmpty && m.statusFailed)
        #expect(!m.rootNodes.isEmpty && m.loadError == nil)
    }

    @Test("a lost listing is asked for again; two are an error")
    func secondAsk() async {
        let g = Guest()
        g.list = { n in
            if n == 1 { throw GuestExecError.connectionFailed }
            return Self.listing()
        }
        let m = model(g)
        await until { !m.loading }
        #expect(m.loadError == nil && !m.rootNodes.isEmpty && g.listCalls == 2)

        let h = Guest()
        h.list = { _ in throw GuestExecError.connectionFailed }
        let n = model(h)
        await until { !n.loading }
        #expect(n.loadError != nil && h.listCalls == 2)
    }

    @Test("a listing that never answers is overtaken by a second one")
    func hedged() async {
        let g = Guest()
        g.list = { n in
            if n == 1 { try await Task.sleep(nanoseconds: 60_000_000_000) }
            return Self.listing()
        }
        let start = Date()
        let m = model(g)
        await until { !m.loading }
        #expect(!m.rootNodes.isEmpty && g.listCalls == 2)
        #expect(Date().timeIntervalSince(start) >= FileExplorerModel.secondAsk - 0.5)
    }

    @Test("outside a repository, git status isn't asked")
    func noRepo() async {
        let g = Guest()
        g.list = { _ in Self.listing(repo: false) }
        let m = model(g)
        await until { !m.loading }
        await m.refresh()
        #expect(g.statusCalls == 0 && m.repoRoot == nil && !m.statusFailed)
    }
}
