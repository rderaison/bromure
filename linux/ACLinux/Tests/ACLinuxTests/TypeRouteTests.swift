import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// `POST /vms/<id>/type` (macOS: ACAutomationServer.handleType): every
    /// reply is marked "typeRoute"; a bad body is 400; a VM that can't be
    /// asked (unknown, or not running) is "unreachable", not a 404 a client
    /// would take for an older server.
    @Suite("Type route", .serialized)
    struct TypeRouteTests {
        @Test func edges() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let rec = RepairMarksTests.stopped(UUID().uuidString.lowercased())
            try await d.registerForTesting(rec)
            let target: JSONValue = ["ref": ["index": ["_0": 0]], "foreground": ["shell": [:]]]
            func obj(_ r: ControlResponse) -> [String: JSONValue] {
                if case .object(let o) = r.body { return o }
                return [:]
            }
            let bad = await d.vmRoute("POST", "/vms/\(rec.id)/type", ["text": "hi"])
            #expect(bad.status == 400 && obj(bad)["typeRoute"] == .bool(true))
            let stopped = await d.vmRoute("POST", "/vms/\(rec.id)/type", ["text": "hi", "target": target])
            #expect(stopped.status == 200 && obj(stopped)["unreachable"] == .bool(true) && obj(stopped)["typeRoute"] == .bool(true))
            let unknown = await d.vmRoute("POST", "/vms/nope/type", ["text": "hi", "target": target])
            #expect(unknown.status == 200 && obj(unknown)["unreachable"] == .bool(true))
            #expect(await d.vmRoute("POST", "/vms/nope/exec", [:]).status == 404, "other routes still 404")
            await d.shutdown()
        }

        /// A step the guest refused keeps its exit code and stderr for the
        /// daemon's log, as macOS's guestExec does; other errors stay as
        /// they are.
        @Test func aFailedStepKeepsItsExitCodeForTheLog() async throws {
            let failed = await LinuxMachines.tracedExec("x") { _ in
                throw Daemon.GuestCommandError.failed(exitCode: 1, stderr: "can't find pane: %3\n")
            }
            #expect(SendTrace.describe(kind: "type", result: failed, seconds: 1) == "type 1.0s ERROR exit 1: can't find pane: %3")
            let off = await LinuxMachines.tracedExec("x") { _ in throw Daemon.GuestCommandError.unavailable("The VM is off") }
            #expect(SendTrace.describe(kind: "type", result: off, seconds: 1) == "type 1.0s ERROR The VM is off")
            guard case .success("out") = await LinuxMachines.tracedExec("x", { _ in "out" }) else {
                Issue.record("an answer was lost"); return
            }
            // The whole type: nothing went in, the caller hears nothing.
            let out = await LinuxMachines.typeIntoPane(profileID: UUID(), target: .index(0), text: "hi") { _ in
                throw Daemon.GuestCommandError.unavailable("The VM is off")
            }
            #expect(out == nil)
        }
    }
}
