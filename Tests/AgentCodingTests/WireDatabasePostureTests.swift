import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
fileprivate typealias WorkspaceProfile = ACLinux.Profile
#else
@testable import bromure_ac
fileprivate typealias WorkspaceProfile = bromure_ac.Profile
#endif

/// Leftover from the Postgres / MySQL proxy: the Mac's Security Overview left
/// Guardrails dark when the only write policy was on a wire database (the
/// database proxy enforces it, so the HTTP guardrails config leaves it out).
@Suite("Security Overview: a Postgres / MySQL write policy lights Guardrails")
@MainActor
struct WireDatabasePostureTests {
    private func profile(_ engine: HTTPDatabaseEndpoint.Engine, mode: GuardrailsPolicy.Mode,
                         usable: Bool = true) -> WorkspaceProfile {
        var p = WorkspaceProfile(name: "ws", tool: .claude, authMode: .token)
        var db = HTTPDatabaseEndpoint.newWire(engine: engine, existing: [])
        db.host = "db.example.com"; db.username = "app"; db.secret = usable ? "s3cret" : ""
        db.guardrail = mode
        p.httpDatabases = [db]
        return p
    }

    @Test("a policy on a usable Postgres or MySQL credential counts; off or unusable doesn't")
    func wirePolicy() {
        #expect(ACAppDelegate.guardrailsRestrict(profile(.postgres, mode: .readOnly)))
        #expect(ACAppDelegate.guardrailsRestrict(profile(.mysql, mode: .readOnly)))
        #expect(!ACAppDelegate.guardrailsRestrict(profile(.postgres, mode: .off)))
        #expect(!ACAppDelegate.guardrailsRestrict(profile(.postgres, mode: .readOnly, usable: false)))
        // A password of only spaces or newlines: the session plan drops it.
        var blank = profile(.mysql, mode: .readOnly)
        blank.httpDatabases[0].secret = " \n\t "
        #expect(!blank.httpDatabases[0].isUsable)
        #expect(!ACAppDelegate.guardrailsRestrict(blank))
        // "Ask before use" on a credential that can't be used doesn't count either.
        var ask = profile(.postgres, mode: .off, usable: false)
        ask.httpDatabases[0].requireApproval = true
        #expect(!ACAppDelegate.guardrailsRestrict(ask))
        ask.httpDatabases[0].secret = "s3cret"
        #expect(ACAppDelegate.guardrailsRestrict(ask))
    }

    @Test("the Database credential subtitle names Postgres and MySQL")
    func subtitle() {
        let s = CredentialEditorType.database.subtitle
        #expect(s.contains("PostgreSQL") && s.contains("MySQL"))
    }
}
