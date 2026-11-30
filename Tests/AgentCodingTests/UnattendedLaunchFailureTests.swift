import Foundation
import Testing
@testable import bromure_ac

/// Finding: "Failed grant consumption opens a modal during unattended VM
/// start". A launch that failed recorded the unattended refusal and then
/// called `showError` anyway -- in a local GUI process, `NSAlert.runModal()`,
/// which no automation can dismiss: the scheduled start, and the main
/// thread, waited on it. Now an unattended failure is recorded and logged,
/// and only an attended one alerts.
@Suite("Launch: an unattended start that fails never opens a modal")
@MainActor
struct UnattendedLaunchFailureTests {
    private struct Boom: LocalizedError { var errorDescription: String? { "the grants file won't go" } }

    @Test("unattended: the refusal is recorded for its caller; attended: none is")
    func recorded() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("unattended-\(UUID().uuidString)", isDirectory: true)
        let delegate = ACAppDelegate(
            imageManager: UbuntuImageManager(storageDir: tmp, setupDir: tmp), headless: true)
        let p = Profile(name: "w", tool: .claude, authMode: .token)
        delegate.reportLaunchFailure(p, Boom(), unattended: true)
        #expect(delegate.unattendedLaunchRefusal(p.id)?.contains("the grants file won't go") == true)
        let q = Profile(name: "x", tool: .claude, authMode: .token)
        delegate.reportLaunchFailure(q, Boom(), unattended: false)   // headless: logged, no modal either
        #expect(delegate.unattendedLaunchRefusal(q.id) == nil)
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the unattended branch never reaches showError; both launch failures go through it")
    func wired() throws {
        let app = try src("Sources/AgentCoding/BromureAC.swift")
        let f = try #require(app.range(of: "func reportLaunchFailure(_ profile: Profile, _ error: Error, unattended: Bool) {"))
        let body = app[f.upperBound...].prefix(600)
        let unattended = try #require(body.range(of: "if unattended {"))
        let otherwise = try #require(body.range(of: "} else {"))
        let alert = try #require(body.range(of: "showError("))
        #expect(unattended.lowerBound < otherwise.lowerBound && otherwise.lowerBound < alert.lowerBound,
                "an unattended failure reaches the modal")
        // The grants' boot check and the VM's start both report through it.
        #expect(app.contains("releaseLeaseIfIdle(profile.id)\n            reportLaunchFailure(profile, error, unattended: unattended)"))
        #expect(app.contains("self.reportLaunchFailure(profile, error, unattended: unattended)\n                self.unifiedWindow?.removePane(profile.id)"))
        // No other launch path pairs a recorded refusal with an alert.
        #expect(!app.contains("error.localizedDescription)\n                }\n                self.showError(error, message: \"Couldn't start the VM"))
        #expect(!app.contains("error.localizedDescription)\n            }\n            showError(error, message: \"Couldn't start the VM"))
    }
}
