import Foundation
import Testing
@testable import bromure_ac

/// Leftover from the Postgres / MySQL proxy: the Mac's Security Overview left
/// Guardrails dark when the only write policy was on a wire database (the
/// database proxy enforces it, so the HTTP guardrails config leaves it out).
@Suite("Security Overview: a Postgres / MySQL write policy lights Guardrails")
@MainActor
struct WireDatabasePostureTests {
    private func profile(_ engine: HTTPDatabaseEndpoint.Engine, mode: GuardrailsPolicy.Mode,
                         usable: Bool = true) -> bromure_ac.Profile {
        var p = bromure_ac.Profile(name: "ws", tool: .claude, authMode: .token)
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
    }

    @Test("the Database credential subtitle names Postgres and MySQL")
    func subtitle() {
        let s = CredentialEditorType.database.subtitle
        #expect(s.contains("PostgreSQL") && s.contains("MySQL"))
    }
}
