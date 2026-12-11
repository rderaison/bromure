import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// A write policy applies only to a service the workspace holds a credential
/// for: the AWS / DigitalOcean / forge policies match on the host alone, so a
/// workspace with no AWS key asked before every upload to a presigned S3 URL.
@Suite("Guardrails apply to managed credentials only")
@MainActor struct GuardrailsManagedOnlyTests {
    private func workspace() -> Profile {
        var p = Profile(name: "ws", tool: .claude, authMode: .token)
        p.guardrails = GuardrailsPolicy.defaultForNewProfile()
        return p
    }

    private func presignedPUT(_ p: Profile) -> GuardrailsConfig.Denial? {
        ACAppDelegate.makeGuardrailsConfig(for: p).deny(
            host: "bucket.s3.us-east-1.amazonaws.com", method: "PUT",
            path: "/clip.mp3?X-Amz-Credential=AKIA%2F20261203&X-Amz-Signature=ab",
            amzTarget: nil, formAction: nil)
    }

    @Test("No credentials: every protocol policy is off on the wire; the stored modes are kept")
    func noCredentials() {
        let p = workspace()
        let g = p.enforcedGuardrails()
        #expect(g.aws == .off && g.digitalOcean == .off)
        #expect(g.github == .off && g.gitlab == .off && g.bitbucket == .off)
        #expect(p.guardrails.aws == .promptOnWrite)
        #expect(presignedPUT(p) == nil)
        let c = ACAppDelegate.makeGuardrailsConfig(for: p)
        #expect(c.deny(host: "api.github.com", method: "POST", path: "/repos/a/b/issues",
                       amzTarget: nil, formAction: nil) == nil)
        #expect(c.deny(host: "api.digitalocean.com", method: "DELETE", path: "/v2/droplets/1",
                       amzTarget: nil, formAction: nil) == nil)
    }

    @Test("A workspace AWS key, or one the proxy minted, keeps the AWS policy")
    func awsManaged() {
        var p = workspace()
        p.awsCredentials = AWSCredentials(accessKeyID: "AKIAEXAMPLE", secretAccessKey: "s")
        #expect(p.enforcedGuardrails().aws == .promptOnWrite)
        #expect(presignedPUT(p) != nil)

        var m = workspace()
        m.mintedCredentials = [MintedCredential(kind: .sigV4, source: "sts:AssumeRole",
                                                accessKeyID: "ASIAEXAMPLE", secret: "s")]
        #expect(m.enforcedGuardrails().aws == .promptOnWrite)
        // A minted S3-compatible key for another provider isn't an AWS one.
        m.mintedCredentials[0].hosts = ["digitaloceanspaces.com"]
        #expect(m.enforcedGuardrails().aws == .off)
    }

    @Test("A forge policy follows that forge's token only")
    func forges() {
        var p = workspace()
        p.gitHTTPSCredentials = [GitHTTPSCredential(host: "github.com", token: "ghp_x")]
        let g = p.enforcedGuardrails()
        #expect(g.github == .promptOnWrite)
        #expect(g.gitlab == .off && g.bitbucket == .off)
        p.gitHTTPSCredentials = [GitHTTPSCredential(host: "api.gitlab.com", token: "glpat_x"),
                                 GitHTTPSCredential(host: "api.bitbucket.org", token: "b")]
        #expect(p.enforcedGuardrails().gitlab == .promptOnWrite)
        #expect(p.enforcedGuardrails().bitbucket == .promptOnWrite)
        // A host with no token isn't a usable credential.
        p.gitHTTPSCredentials = [GitHTTPSCredential(host: "github.com", token: "")]
        #expect(p.enforcedGuardrails().github == .off)
    }

    @Test("A DigitalOcean token keeps the DigitalOcean policy")
    func digitalOcean() {
        var p = workspace()
        p.digitalOceanToken = "dop_v1_x"
        #expect(p.enforcedGuardrails().digitalOcean == .promptOnWrite)
    }
}
