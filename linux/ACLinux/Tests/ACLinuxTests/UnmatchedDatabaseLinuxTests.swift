import Foundation
import SandboxEngine
import Testing
@testable import ACLinux

/// Another server on a brokered database's port still answers to the
/// firewall, and strict credential mode doesn't relay it uninspected
/// (macOS ee311ba29; its UnmatchedDatabaseTests' cases).
@Suite("Database ports, on Linux: servers no credential is for")
struct UnmatchedDatabaseLinuxTests {
    @Test func aServerThatIsntTheBrokeredDatabaseStillAnswersToTheFirewall() throws {
        func refusal(_ pf: String?, strict: Bool = false, ip: String = "203.0.113.9", names: [String] = []) throws -> String? {
            MitmProxy.unmatchedDatabaseRefusal(policy: try pf.map { try EgressPolicy.parse($0) }, strict: strict,
                                               ip: EgressPolicy.parseIPv4Address(ip), names: names, port: 5432, identity: nil)
        }
        #expect(try refusal("allow tcp db.example.com:5432\ndefault deny") != nil)
        #expect(try refusal("allow tcp db.example.com:5432\ndefault deny", names: ["db.example.com"]) == nil)
        #expect(try refusal("deny tcp 203.0.113.0/24\ndefault allow") != nil)
        #expect(try refusal("default allow") == nil)
        #expect(try refusal(nil) == nil)
        #expect(try refusal(nil, strict: true) != nil)
    }
}
