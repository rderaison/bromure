import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// What the app asks of a guest: commands, files, typing, links.

extension ACAppDelegate {
    /// Whether a workspace's guardrails actually restrict something
    /// (`GuardrailsConfig.restricts`).
    static func guardrailsRestrict(_ p: Profile) -> Bool { GuardrailsConfig.restricts(p) }

    /// The proxy's guardrails for a workspace (`GuardrailsConfig.make`).
    static func makeGuardrailsConfig(for profile: Profile) -> GuardrailsConfig { GuardrailsConfig.make(for: profile) }

    /// The port of a guest page's loopback OAuth redirect -- the one the
    /// host's forwarder must own before the page may open (see
    /// `loopbackCallbackRefusal`). Any host the browser would take to this
    /// Mac's loopback counts (`reachesLoopback`): only `127.0.0.1` and
    /// `localhost` did, so a `[::1]` redirect -- which the forwarder also
    /// listens on -- skipped the ownership check and the page opened, the
    /// code landing on whichever workspace held the port (Finding CWE-441,
    /// "Sign-in refusal ignores a [::1] redirect, so the other workspace
    /// still receives the OAuth code").
    static func loopbackCallbackPort(from url: URL) -> UInt16? { GuestURLGate.loopbackCallbackPort(from: url) }

    // The host checks are GuestURLGate's (shared with Bromure Remote, which
    // opens the same guest sign-in URLs); these keep their names here.
    typealias URLIPv4 = GuestURLGate.URLIPv4

    nonisolated static func bareHost(_ h: String) -> String { GuestURLGate.bareHost(h) }
    nonisolated static func browserHost(_ h: String) -> String? { GuestURLGate.browserHost(h) }
    nonisolated static func urlIPv4(_ h: String) -> URLIPv4 { GuestURLGate.urlIPv4(h) }
    nonisolated static func ipv4IsLocalOrPrivate(_ a: UInt32) -> Bool { GuestURLGate.ipv4IsLocalOrPrivate(a) }
    nonisolated static func reachesLoopback(_ h: String) -> Bool { GuestURLGate.reachesLoopback(h) }
    nonisolated static func opensInRealBrowser(_ url: URL) -> Bool { GuestURLGate.opensInRealBrowser(url) }
    nonisolated static func hostIsLocalOrPrivate(_ h: String) -> Bool { GuestURLGate.hostIsLocalOrPrivate(h) }

    /// Open a guest-relayed URL (from the VM's `bromure-open` outbox) in the
    /// user's REAL browser. A compromised guest must not be able to point the
    /// host browser at loopback / LAN services (H2 "local drive-by"): the
    /// browser would fetch them carrying the user's cookies + session. A
    /// local/private host is refused; an agent's sign-in page opens (the
    /// browser then follows its `127.0.0.1:<port>` redirect to the loopback
    /// forwarder itself); any other page -- a public name can resolve to the
    /// LAN, a public page can redirect there -- opens only once the user says
    /// so (`GuestURLGate.disposition`).
    /// `signInFor`: the agent whose Bromure-started sign-in waits on this
    /// page (see `GuestURLGate.disposition`).
    static func openGuestRelayedURL(_ url: URL, workspace: String? = nil, signInFor: String? = nil) {
        switch GuestURLGate.disposition(for: url, signInFor: signInFor) {
        case .refuse:
            FileHandle.standardError.write(Data(
                "[ac] refused to open guest URL with local/private host: \(url.host ?? "?")\n".utf8))
        case .open:
            NSWorkspace.shared.open(url)
        case .ask:
            askBeforeOpeningGuestURL(url, workspace: workspace)
        }
    }

    /// Guest pages waiting on the user's word: a guest can't stack sheets.
    private static var guestURLAsksPending = 0

    /// "Open this page from the workspace?" as a sheet (a modal would stall
    /// the main queue). No window to ask in (an unattended launch), or three
    /// already waiting: not opened.
    private static func askBeforeOpeningGuestURL(_ url: URL, workspace: String?) {
        let delegate = NSApp.delegate as? ACAppDelegate
        guard guestURLAsksPending < 3,
              let window = NSApp.keyWindow ?? delegate?.unifiedWindow as NSWindow? ?? delegate?.mainWindow else {
            FileHandle.standardError.write(Data(
                "[ac] did not open guest URL (no window to ask in, or asks pending): \(url.host ?? "?")\n".utf8))
            return
        }
        guestURLAsksPending += 1
        let alert = guestURLOpenAlert(url, workspace: workspace)
        alert.beginSheetModal(for: window) { response in
            guestURLAsksPending -= 1
            if response == .alertSecondButtonReturn { NSWorkspace.shared.open(url) }
        }
    }

    /// The "Open a Page from the Workspace?" alert: Cancel first (the
    /// default), "Open in Browser" second. A fat client asks with the same
    /// one for a page a remote workspace opened (FatClientController).
    static func guestURLOpenAlert(_ url: URL, workspace: String?) -> NSAlert {
        // The host in full, only the path and query cut (Finding CWE-451).
        let shown = GuestURLGate.shownInAsk(url.absoluteString)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("Open a Page from the Workspace?", comment: "guest URL open prompt")
        alert.informativeText = workspace.map {
            String(format: NSLocalizedString(
                "Something in “%1$@” wants to open this page in your browser:\n\n%2$@\n\nOpen it only if you expect it: a page can lead your browser to services on this Mac or your network.",
                comment: "guest URL open prompt: workspace name, URL"), $0, shown)
        } ?? String(format: NSLocalizedString(
            "Something in a workspace wants to open this page in your browser:\n\n%@\n\nOpen it only if you expect it: a page can lead your browser to services on this Mac or your network.",
            comment: "guest URL open prompt: URL"), shown)
        // Cancel is the default: Return doesn't open it.
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Open in Browser", comment: "guest URL open prompt"))
        return alert
    }

    /// True while a streamed planning session for this branch is running —
    /// the plan watchdog's "the session exists" signal in driver mode.
    func planStreamLive(profileID: Profile.ID, branch: String) -> Bool {
        planStreamHub.isLive(profileID: profileID, branch: branch)
    }

    /// Tear a streamed planning session down: the driver replies with its
    /// terminal result and exits, releasing the guest agent processes. Safe
    /// no-op when no live stream claims the branch — callers fire it on
    /// every session-over path without checking first.
    func endPlanStream(profileID: Profile.ID, branch: String) {
        guard planStreamHub.isLive(profileID: profileID, branch: branch) else { return }
        _ = planEventBridges[profileID]?.send(branch: branch, .end)
    }

    /// Wire a workspace's plan-stream bridge into the hub, including the
    /// died-without-a-terminal-event detection: a bound connection closing
    /// starts a grace period (the driver's reconnect backoff caps at 5s);
    /// if nothing rebinds the branch, the session is declared dead so the
    /// card doesn't spin until the 1-hour watchdog cap.
    func wirePlanBridge(_ bridge: PlanEventBridge, pid: Profile.ID) {
        bridge.onEvent = { [weak self] branch, event in
            self?.planStreamHub.handle(profileID: pid, branch: branch, event: event)
        }
        bridge.onConnectionLost = { [weak self, weak bridge] branch in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 90_000_000_000)
                guard let self, let bridge,
                      !bridge.isBound(branch: branch),
                      self.planStreamHub.isLive(profileID: pid, branch: branch)
                else { return }
                self.planStreamHub.handle(
                    profileID: pid, branch: branch,
                    event: .fatal(NSLocalizedString(
                        "The planning driver disconnected and did not reconnect.",
                        comment: "plan stream")))
            }
        }
    }

    /// Errors from `guestExec` (GuestExecError.swift).
    typealias GuestExecError = bromure_ac.GuestExecError

    /// The error for a guest with no shell bridge: names the VM's actual
    /// state (off / suspended) so the file explorer and the fat client can say
    /// "The VM is suspended" instead of a generic "isn't running".
    private func guestUnavailableError(_ profileID: Profile.ID) -> GuestExecError {
        guard let profile = profiles.first(where: { $0.id == profileID }) else { return .vmNotRunning }
        switch runState(for: profile) {
        case .off:       return .vmOff
        case .suspended: return .vmSuspended
        case .booting, .running: return .vmNotRunning
        }
    }

    /// Run a shell command in `profileID`'s guest over the vsock shell channel
    /// and return stdout. Async flavor of the AutomationServer exec route:
    /// same framed protocol and same stale-pool retry, but the blocking socket
    /// IO happens off the main actor, and a non-zero exit throws with stderr.
    /// vsock-only on purpose — keeps working with no virtiofs share mounted
    /// (the future remote-access case), which is why the file explorer uses it.
    /// A chat message typed by an attached machine itself: the Sidecar's
    /// `POST /vms/<id>/type` runs the whole guarded paste-and-Enter there.
    /// Step by step over /exec it is dozens of tmux calls, each a process
    /// start -- slow enough on Windows that the 20 s exec was cut after the
    /// paste and before the Enter (the text sat unsent in the box).
    /// `.unsupported`: not a machine, or a Sidecar without the route.
    func typeOnMachine(profileID: Profile.ID, target: PaneTarget, text: String) async -> RemoteTypeResult {
        guard let m = attachedMachines[profileID],
              let data = try? JSONEncoder().encode(target),
              let targetJSON = try? JSONSerialization.jsonObject(with: data) else { return .unsupported }
        // Staging, settling and confirming can take ~20 s there.
        guard let r = await m.control("POST", "/vms/\(profileID.uuidString)/type",
                                      ["target": targetJSON, "text": text], timeout: 75) else { return .output(nil) }
        return await Self.confirmMachineType(Self.machineTypeResult(status: r.status, json: r.json),
                                             target: target, text: text,
                                             alreadyConfirmed: r.json["confirmed"] as? Bool == true) { [weak self] cmd in
            try? await self?.guestExec(profileID: profileID, command: cmd, timeout: 20)
        }
    }

    /// The Sidecar calls its Enter taken once the screen moved at all (a
    /// spinner, the status line); for an agent, the input box decides --
    /// emptied, or the Enter again, else unconfirmed -- as runType does
    /// (`confirmTaken`), so a message left in the box isn't reported sent.
    /// Never a second time: a route that says it confirmed by the box
    /// itself (`confirmed`, as a Bromure server's runType does) is taken as
    /// is -- by now the box may hold the user's next draft, and an Enter
    /// would send it (Finding CWE-362, "Second Sidecar confirmation can
    /// submit a newly typed draft").
    nonisolated static func confirmMachineType(_ result: RemoteTypeResult, target: PaneTarget,
                                               text: String? = nil, alreadyConfirmed: Bool = false,
                                               pause: UInt64 = 700_000_000,
                                               exec: (String) async -> String?) async -> RemoteTypeResult {
        guard case .output(let out?) = result, target.foreground == .agent, !alreadyConfirmed else { return result }
        return .output(await PaneTypeGuard.confirmTaken(target: target, out: out, text: text, exec: exec, pause: pause))
    }

    /// A Sidecar's /type answer: its guard's markers, or `.unsupported` when
    /// it isn't that route answering (an older Sidecar, the macOS one).
    nonisolated static func machineTypeResult(status: Int, json: [String: Any]) -> RemoteTypeResult {
        guard json["typeRoute"] as? Bool == true, status != 501 else { return .unsupported }
        return .output(json["output"] as? String)
    }

    /// Type a message into a session's pane, guarded: by the machine itself
    /// when it can (`typeOnMachine`), else step by step over guestExec.
    func typeIntoPane(profileID: Profile.ID, target: PaneTarget, text: String, timeout: Int = PaneTypeGuard.execTimeout) async -> String? {
        let trace = SendTrace("type into \(target.ref)", target: target, chars: text.count), t = Date()
        if case .output(let out) = await typeOnMachine(profileID: profileID, target: target, text: text) {
            trace.routeAnswered("the Sidecar's /type route", out, since: t)
            trace.finish(.of(out))
            return out
        }
        // First in line and still no connection in `GuestPriority.wait`: the
        // guest is stuck, and each further step would wait as long again.
        var stuck: GuestExecError?
        let out = await PaneTypeGuard.runType(target: target, text: text) { [weak self] cmd in
            if stuck != nil { return nil }
            return await trace.step(cmd) {
                guard let self else { return .failure(NoAnswer()) }
                do { return .success(try await self.guestExec(profileID: profileID, command: cmd, timeout: timeout)) }
                catch {
                    if let e = error as? GuestExecError, case .busy = e { stuck = e }
                    return .failure(error)
                }
            }
        }
        trace.finish(.of(out))
        return out
    }

    /// A connection to the guest's shell agent, in line by the caller's
    /// `GuestPriority`. Throws what the machine's state is, or `.busy`.
    private func shellConnection(_ profileID: Profile.ID) async throws -> VZVirtioSocketConnection {
        guard let bridge = shellBridges[profileID] else { throw guestUnavailableError(profileID) }
        if let c = await bridge.connection(priority: GuestPriority.current.rawValue,
                                           within: bridge.isReady ? GuestPriority.wait : GuestPriority.bootWait) { return c }
        try Task.checkCancellation()
        // Stopped, or replaced by a new boot's, while waiting.
        guard shellBridges[profileID] === bridge else { throw guestUnavailableError(profileID) }
        throw bridge.isReady ? GuestExecError.busy : GuestExecError.vmNotRunning
    }

    func guestExec(profileID: Profile.ID, command: String, timeout: Int = 30) async throws -> String {
        // An attached native machine (Bromure Sidecar) runs it on that Mac —
        // the board's worktree lookups and reviews reach its sessions too.
        if let m = attachedMachines[profileID] {
            return try await m.hostExec(command, timeout: timeout)
        }
        // A dequeued connection can be dead without the pool knowing (stale
        // sockets from a previous guest boot). A dead socket fails before the
        // command ever runs, so falling through to the next pooled connection
        // is safe; a mid-stream failure is NOT retried (it may have executed).
        for _ in 0..<4 {
            let conn = try await shellConnection(profileID)
            let fd = conn.fileDescriptor
            let outcome = await Task.detached(priority: .userInitiated) {
                ACAutomationServer.executeShellCommand(fd: fd, command: command, timeout: timeout)
            }.value
            withExtendedLifetime(conn) {}   // fd must outlive the exchange
            switch outcome {
            case .success(let result):
                guard result.exitCode == 0 else {
                    throw GuestExecError.commandFailed(exitCode: result.exitCode,
                                                       stderr: result.stderr)
                }
                return result.stdout
            case .deadConnection:
                continue
            case .protocolFailure:
                throw GuestExecError.connectionFailed
            }
        }
        throw GuestExecError.connectionFailed
    }

    /// Run one native file op ({"file": {...}}) in `profileID`'s guest over
    /// the vsock shell channel — the file browser's data plane. Same pooled
    /// connection + stale-retry dance as `guestExec`, but payloads travel as
    /// base64 inside the JSON (no shell, so no 128 KB argv-string cap).
    /// Throws `commandFailed` with the guest's error string when the op
    /// itself failed; returns the raw response dict otherwise.
    func guestFileOp(profileID: Profile.ID, op: [String: Any],
                     timeout: Int = 30) async throws -> [String: Any] {
        if let m = attachedMachines[profileID] { return try await m.hostFileOp(op, timeout: timeout) }
        // A copy under way: memory saver must not turn the VM off in it.
        // Only a staged upload's pieces are followed by more (it ends with a
        // rename, or a remove when it failed or was stopped).
        let kind = op["op"] as? String ?? "", path = (op["archive"] ?? op["path"]) as? String ?? "", saver = MemorySaverMonitor.shared
        let copying = ["write", "untar", "rename", "remove"].contains(kind)
        if copying { saver.beginCopy(profileID, path) }
        defer { if copying { saver.endCopy(profileID, path, more: kind == "write" && (op["staged"] as? Bool == true || op["offset"] != nil)) } }
        do {
            return try await guestJSONRequest(profileID: profileID, request: ["file": op, "timeout": timeout])
        } catch let e as GuestExecError where e.isDown {
            guard GuestExecError.answeredOff(op, suspended: e.isSuspended),
                  let r = try await offlineFileOp(profileID: profileID, op: op) else { throw e }
            return r
        }
    }

    /// `list` and `read` for a workspace that is off or suspended, from its home image
    /// and its shared folders (OfflineFiles). nil: no home image
    /// to read.
    private func offlineFileOp(profileID: Profile.ID, op: [String: Any]) async throws -> [String: Any]? {
        guard let profile = profiles.first(where: { $0.id == profileID }),
              profile.homeModel == .ext4 else { return nil }
        let image = store.homeImageURL(for: profile).path
        guard FileManager.default.fileExists(atPath: image) else { return nil }
        let shares = SessionDisk.sharedFolders(profile.folderPaths).map {
            OfflineFiles.Share(name: $0.mountName, path: $0.url.path)
        }
        do {
            return try await Task.detached(priority: .userInitiated) {
                try OfflineFiles.reply(op, image: image, shares: shares)
            }.value
        } catch {
            throw GuestExecError.commandFailed(exitCode: 1, stderr: error.localizedDescription)
        }
    }

    /// One JSON request on the guest's vsock shell channel (a file op, a
    /// bridge abort…), with `guestExec`'s pooled-connection + stale-retry
    /// dance. Throws `commandFailed` when the guest reports an error.
    func guestJSONRequest(profileID: Profile.ID, request: [String: Any]) async throws -> [String: Any] {
        for _ in 0..<4 {
            let conn = try await shellConnection(profileID)
            let fd = conn.fileDescriptor
            let outcome = await Task.detached(priority: .userInitiated) {
                autoreleasepool { ACAutomationServer.exchangeJSON(fd: fd, request: request) }
            }.value
            withExtendedLifetime(conn) {}   // fd must outlive the exchange
            switch outcome {
            case .success(let obj):
                if let err = obj["error"] as? String {
                    throw GuestExecError.commandFailed(
                        exitCode: obj["exit_code"] as? Int ?? 1, stderr: err)
                }
                return obj
            case .deadConnection:
                continue
            case .protocolFailure:
                throw GuestExecError.connectionFailed
            }
        }
        throw GuestExecError.connectionFailed
    }
}
