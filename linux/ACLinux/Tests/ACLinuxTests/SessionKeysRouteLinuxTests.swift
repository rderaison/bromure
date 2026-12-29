import Foundation
import Testing
@testable import ACLinux

/// GET and POST /profiles/{id}/keys on a Linux daemon (the keys panel's
/// server half, session-keys.md): the routes, what one user's workspaces
/// offer each other, and that another user's are never seen or copied.
extension DaemonGlobalSuites {
    @Suite("Keys panel: /profiles/{id}/keys on a Linux daemon", .serialized)
    struct SessionKeysRouteLinuxTests {
        typealias World = ShareRulesDaemonLinuxTests.World

        /// Made up, and like no provider's real key.
        static let secretA = "made-up-value-for-a-test-0001"
        static let secretB = "made-up-value-for-a-test-0002"

        @MainActor static func workspace(_ w: World, _ name: String, linear: String = "") throws -> Profile {
            var p = w.store.newProfileFromTemplate(name: name)
            p.linearToken = linear
            return try w.store.save(p)
        }

        static func call(_ w: World, _ method: String, _ path: String, _ body: [String: Any]? = nil) async -> (Int, [String: Any], String) {
            let r = await w.d.workspaceRoute(method, path, body.flatMap { JSONValue(foundation: $0) } ?? .null)
            let obj = r?.body.foundationObject as? [String: Any] ?? [:]
            let text = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return (r?.status ?? -1, obj, text)
        }

        @MainActor static func stored(_ w: World, _ id: UUID) -> Profile? { w.store.loadAll().first { $0.id == id } }

        @Test("GET and POST answer; other methods 405, a longer path 404; no secret in an answer; no VM started")
        func routes() async throws {
            try await ShareRulesDaemonLinuxTests.withWorld { w in
                let p = try await MainActor.run { try Self.workspace(w, "web-app") }
                let path = "/profiles/\(p.id.uuidString)/keys"

                let (s0, b0, _) = await Self.call(w, "GET", path)
                #expect(s0 == 200)
                #expect(b0["name"] as? String == "web-app")
                #expect(b0["running"] as? Bool == false)
                #expect((b0["keys"] as? [Any])?.isEmpty == true)

                let (s1, b1, t1) = await Self.call(w, "POST", path, ["op": "add", "keys": [["kind": "linear", "secret": Self.secretA]]])
                #expect(s1 == 200, "\(b1)")
                #expect((b1["added"] as? [String]) == ["linear"])
                #expect(!t1.contains(Self.secretA))
                // Saved, through the store (a reload finds it).
                #expect(await MainActor.run { Self.stored(w, p.id)?.linearToken } == Self.secretA)

                let (_, b2, t2) = await Self.call(w, "GET", path)
                #expect((b2["keys"] as? [[String: Any]])?.map { $0["ref"] as? String } == ["linear"])
                #expect(!t2.contains(Self.secretA))

                // The same value again: no error, not added again.
                let (s3, b3, _) = await Self.call(w, "POST", path, ["op": "add", "keys": [["kind": "linear", "secret": Self.secretA]]])
                #expect(s3 == 200)
                #expect((b3["added"] as? [String])?.isEmpty == true)
                // Another value: 409 with what's there, nothing saved.
                let (s4, b4, _) = await Self.call(w, "POST", path, ["op": "add", "keys": [["kind": "linear", "secret": Self.secretB]]])
                #expect(s4 == 409)
                #expect((b4["exists"] as? [String]) == ["Linear"])
                #expect(await MainActor.run { Self.stored(w, p.id)?.linearToken } == Self.secretA)
                // A bad op: 400.
                #expect(await Self.call(w, "POST", path, ["op": "steal"]).0 == 400)

                for m in ["PUT", "DELETE", "PATCH"] { #expect(await Self.call(w, m, path).0 == 405, "\(m)") }
                #expect(await Self.call(w, "GET", path + "/linear").0 == 404)
                #expect(await Self.call(w, "GET", "/profiles/\(UUID().uuidString)/keys").0 == 404)

                // Removed, then gone from the store.
                let (s5, _, _) = await Self.call(w, "POST", path, ["op": "remove", "ref": "linear"])
                #expect(s5 == 200)
                #expect(await MainActor.run { Self.stored(w, p.id)?.linearToken } == "")

                // Nothing was started or woken.
                #expect(await w.d.live.isEmpty)
            }
        }

        @Test("one user's other workspaces offer their keys, and a copy takes the value")
        func offersAndCopy() async throws {
            try await ShareRulesDaemonLinuxTests.withWorld { w in
                let (src, dst) = try await MainActor.run {
                    (try Self.workspace(w, "website", linear: Self.secretA), try Self.workspace(w, "web-app"))
                }
                let path = "/profiles/\(dst.id.uuidString)/keys"
                let (_, b, t) = await Self.call(w, "GET", path)
                let offers = b["offers"] as? [[String: Any]] ?? []
                #expect(offers.count == 1)
                #expect(offers.first?["from"] as? String == src.id.uuidString)
                #expect(offers.first?["workspace"] as? String == "website")
                #expect(offers.first?["ref"] as? String == "linear")
                #expect(!t.contains(Self.secretA))

                let (s, b2, t2) = await Self.call(w, "POST", path, ["op": "copy", "from": src.id.uuidString, "ref": "linear"])
                #expect(s == 200, "\(b2)")
                #expect((b2["added"] as? [String]) == ["linear"])
                #expect(!t2.contains(Self.secretA))
                #expect(await MainActor.run { Self.stored(w, dst.id)?.linearToken } == Self.secretA)
                // Taken: no longer offered.
                #expect((await Self.call(w, "GET", path).1["offers"] as? [Any])?.isEmpty == true)
            }
        }

        @Test("two users: another user's workspace is never offered, named, or copied from")
        func twoUsers() async throws {
            // User one's daemon: a workspace with a key.
            var theirs: UUID?
            try await ShareRulesDaemonLinuxTests.withWorld { w in
                theirs = try await MainActor.run { try Self.workspace(w, "one-private", linear: Self.secretA).id }
            }
            let other = try #require(theirs)
            // User two's daemon: its own store, its own workspaces.
            try await ShareRulesDaemonLinuxTests.withWorld { w in
                let mine = try await MainActor.run { try Self.workspace(w, "two-site") }
                let path = "/profiles/\(mine.id.uuidString)/keys"
                let (s, b, t) = await Self.call(w, "GET", path)
                #expect(s == 200)
                #expect((b["offers"] as? [Any])?.isEmpty == true)
                #expect(!t.contains("one-private"))
                #expect(!t.contains(other.uuidString))

                // A copy naming user one's workspace: refused as gone, nothing saved.
                let (s2, b2, t2) = await Self.call(w, "POST", path, ["op": "copy", "from": other.uuidString, "ref": "linear"])
                #expect(s2 == 409, "\(b2)")
                #expect(!t2.contains(Self.secretA))
                #expect(await MainActor.run { Self.stored(w, mine.id)?.linearToken } == "")
                // And user one's workspace isn't one this daemon answers for.
                #expect(await Self.call(w, "GET", "/profiles/\(other.uuidString)/keys").0 == 404)
            }
        }
    }
}
