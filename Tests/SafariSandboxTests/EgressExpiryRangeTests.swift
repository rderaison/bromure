import Foundation
import Testing
@testable import SandboxEngine

/// Finding: "Large numeric firewall expiry crashes rule editing and quick
/// actions". `#@until=` took any `Double` (1e20, inf, nan), and writing the
/// rule back converted it to `Int` unchecked: Swift traps out of range, so
/// opening the ruleset in the editor or a Timeline quick action that
/// re-serialized it ended the app. Now a time out of range is clamped when
/// read, never converted unchecked when written, and the editor's (strict)
/// check names it.
@Suite("Egress rules: a firewall time limit out of range")
struct EgressExpiryRangeTests {
    @Test("an out-of-range time limit parses, clamped, and writes back without trapping",
          arguments: ["1e20", "-1e20", "inf", "-inf", "nan", "9223372036854775808", "1e308"])
    func clamped(_ v: String) throws {
        let text = "allow tcp a.example.com:443 #@until=\(v)\ndefault deny"
        let p = try EgressPolicy.parse(text)
        let rule = try #require(p.rules.first)
        let t = try #require(rule.expiresAt).timeIntervalSince1970
        #expect(t >= 0 && t <= EgressPolicy.maxExpiry)
        // The editor's and the quick actions' round trip (this trapped).
        let again = try EgressPolicy.parse(p.serialize())
        #expect(again.rules.first?.expiresAt == rule.expiresAt)
        _ = EgressPolicy.pfText(rows: p.editRows(), defaultAllow: false)
        // The deny posture holds: the ruleset still parses for enforcement.
        #expect(p.defaultAction == .deny)
    }

    @Test("a huge time is far future; a negative or not-a-number one has passed")
    func clampDirection() throws {
        func expiry(_ v: String) throws -> TimeInterval {
            try #require(try EgressPolicy.parse("allow tcp a.com:443 #@until=\(v)").rules.first?.expiresAt)
                .timeIntervalSince1970
        }
        #expect(try expiry("1e20") == EgressPolicy.maxExpiry)
        #expect(try expiry("inf") == EgressPolicy.maxExpiry)
        #expect(try expiry("-5") == 0)
        #expect(try expiry("nan") == 0)
        // Not a number on a deny: it stays (the safe way for a deny).
        let deny = try EgressPolicy.parse("deny tcp a.com:443 #@until=nan\ndefault allow")
        #expect(deny.rules.first?.expiresAt == nil)
        #expect(try expiry("1760000000") == 1_760_000_000)
    }

    @Test("the editor's strict parse names a bad time limit; enforcement's lenient one doesn't fail")
    func strict() throws {
        for bad in ["1e20", "nan", "inf", "-1", "soon"] {
            let text = "allow tcp a.com:443\nallow tcp b.com:443 #@until=\(bad)\ndefault deny"
            #expect(throws: EgressPolicy.ParseError.self) { try EgressPolicy.parse(text, strict: true) }
            do { _ = try EgressPolicy.parse(text, strict: true) } catch let e as EgressPolicy.ParseError {
                #expect(e.line == 2)
                #expect(e.message.contains("#@until=\(bad)"))
            }
            #expect((try? EgressPolicy.parse(text)) != nil)
        }
        for ok in ["stop", "1760000000", "STOP"] {
            #expect((try? EgressPolicy.parse("allow tcp a.com:443 #@until=\(ok)", strict: true)) != nil)
        }
    }

    @Test("a rule whose expiry came in out of range (a decoded edit) writes back without trapping")
    func decodedDate() throws {
        var p = try EgressPolicy.parse("allow tcp a.com:443")
        for t in [1e20, -1e20, Double.infinity, -Double.infinity, Double.nan] {
            p.rules[0].expiresAt = Date(timeIntervalSince1970: t)
            let text = p.serialize()
            #expect((try? EgressPolicy.parse(text, strict: true)) != nil, "\(text)")
        }
    }
}
