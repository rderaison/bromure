import Foundation
import Testing
@testable import ACLinux

/// macOS's OutboxFloodTests over the daemon's outbox poll (CWE-400): what a
/// guest, or a sandboxed agent in `urls/` and `agent/`, piles up in the
/// outbox costs a bounded amount of work a tick, drains, and never hides a
/// real sign-in URL or status for good.
extension DaemonGlobalSuites {
    @Suite("The outbox can't be flooded (Linux)", .serialized)
    @MainActor
    struct OutboxFloodLinuxTests {
        private func names(_ dir: String) -> [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        }
        private func touch(_ path: String, _ text: String = "") {
            #expect(FileManager.default.createFile(atPath: path, contents: Data(text.utf8)))
        }

        /// A host with one running workspace and its outbox.
        private func withOutbox(_ body: (LinuxSessionHost, UUID, String) throws -> Void) async throws {
            let dir = try shortTempDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (d, _, ddir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: ddir) }
            let priorStores = SessionStores.shared
            SessionStores.shared = SessionStores(stateDir: dir + "/stores")
            defer { SessionStores.shared = priorStores }
            let host = LinuxSessionHost(daemon: d, stateDir: dir)
            let pid = UUID()
            let outbox = dir + "/vms/" + pid.uuidString.lowercased() + "/outbox"
            try HomeSeed.prepareOutboxDirectory(URL(fileURLWithPath: outbox), forRestore: false)
            LinuxSessionHost.running.withLockedValue { _ = $0.insert(pid) }
            defer {
                LinuxSessionHost.running.withLockedValue { _ = $0.remove(pid) }
                GuestLinkRelay.shared.clear(pid)
            }
            try body(host, pid, outbox)
            await d.shutdown()
        }

        @Test("a cursor's slice is bounded, and the next resumes where it stopped")
        func cursor() throws {
            let dir = try shortTempDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            for i in 0..<500 { touch(dir + "/f\(i)") }
            let url = URL(fileURLWithPath: dir), cursor = OutboxDirCursor()
            var seen: [String] = []
            for _ in 0..<5 { seen += try #require(cursor.next(url, examine: 100, keep: 100)) }
            #expect(seen.count == 500 && Set(seen).count == 500, "every name once")
            #expect(!seen.contains(".") && !seen.contains(".."))
            #expect(cursor.next(url, examine: 10, keep: 10)?.isEmpty == true, "the end closes it")
            #expect(cursor.next(url, examine: 10, keep: 10)?.count == 10, "then it starts over")
            cursor.reset()
            #expect(cursor.next(url, examine: 500, keep: 3) { $0.hasPrefix("f1") }?.count == 3)
            #expect(OutboxDirCursor().next(url.appendingPathComponent("none"), examine: 1, keep: 1) == nil)
        }

        @Test("a URL flood drains with bounded work; what's under the mark is read 8 a tick")
        func urlFloodDrains() async throws {
            try await withOutbox { host, _, outbox in
                for i in 0..<300 { touch(outbox + "/urls/url-\(i).txt", "https://example.com/\(i)") }
                host.readGuestOutboxes()
                let left = names(outbox + "/urls").count
                #expect(left == 300 - OutboxDirCursor.maxRelayEntriesPerTick, "only the listed ones went")
                host.readGuestOutboxes()
                #expect(names(outbox + "/urls").count == left - 8)
                for _ in 0..<(left / 8 + 1) { host.readGuestOutboxes() }
                #expect(names(outbox + "/urls").isEmpty)
            }
        }

        @Test("junk hides neither a URL nor a status, and is left alone")
        func junkCantHide() async throws {
            try await withOutbox { host, pid, outbox in
                for i in 0..<5000 {
                    touch(outbox + "/urls/junk-\(i)")
                    touch(outbox + "/agent/junk-\(i)")
                    touch(outbox + "/junk-\(i).dat")
                }
                touch(outbox + "/urls/url-1.txt", "https://example.com/login")
                touch(outbox + "/agent/agent-status-3.txt", "working")
                touch(outbox + "/agent-status-2.txt", "working")
                let first = try #require(host.outboxSlices()[pid])
                #expect(first.names.count == OutboxDirCursor.maxOutboxEntriesPerTick)
                // 5000 names, 2048 a tick: every one within 3 ticks, wherever
                // the slice above left the cursors.
                for _ in 0..<6 { host.readGuestOutboxes() }
                #expect(GuestLinkRelay.shared.links.filter { $0.profileID == pid }.map(\.url) == ["https://example.com/login"])
                #expect(!names(outbox).contains("agent-status-2.txt"))
                #expect(!names(outbox + "/agent").contains("agent-status-3.txt"))
                #expect(names(outbox + "/urls").count == 5000)
            }
        }

        /// readdir's last entry in its buffer, with nothing mapped after it:
        /// copying the whole d_name field crashed the daemon there.
        @Test("a name is read without going past its entry")
        func aNameAtTheEndOfItsBuffer() throws {
            let page = Int(sysconf(Int32(_SC_PAGESIZE)))
            let map = try #require(mmap(nil, page * 2, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0))
            try #require(map != MAP_FAILED)
            defer { munmap(map, page * 2) }
            try #require(mprotect(map + page, page, PROT_NONE) == 0)
            let name = Array("url-1.txt".utf8) + [0]
            let offset = try #require(MemoryLayout<dirent>.offset(of: \.d_name))
            // As getdents lays it out: 8-aligned, the name up to the end.
            let size = (offset + name.count + 7) & ~7
            let entry = map + page - size
            (entry + offset).copyMemory(from: name, byteCount: name.count)
            #expect(DirEntry.name(entry.assumingMemoryBound(to: dirent.self)) == "url-1.txt")
        }

        @Test("a folder replaced by a link is not listed, and its cursor starts over")
        func aLinkIsNotListed() async throws {
            try await withOutbox { host, pid, outbox in
                touch(outbox + "/urls/url-1.txt", "https://example.com/a")
                #expect(host.outboxSlices()[pid]?.relay == ["url-1.txt"])
                try FileManager.default.moveItem(atPath: outbox + "/urls", toPath: outbox + "/moved")
                symlink(outbox + "/moved", outbox + "/urls")
                #expect(host.outboxSlices()[pid]?.relay == [])
            }
        }

        @Test("a stopped workspace's cursors go")
        func cursorsArePruned() async throws {
            try await withOutbox { host, pid, _ in
                _ = host.outboxSlices()
                #expect(host.outboxCursors[pid] != nil)
                LinuxSessionHost.running.withLockedValue { _ = $0.remove(pid) }
                _ = host.outboxSlices()
                #expect(host.outboxCursors[pid] == nil)
            }
        }
    }
}
