import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Docker, Kubernetes and registries inside a workspace.

extension ACAppDelegate {
    /// Attach to a running docker container in a new tab → the guest spawns a
    /// tmux window running `docker exec -it <id> <shell>`. The shell is
    /// user-supplied (the popover field), so sanitise it to a conservative
    /// charset and fall back to `sh` for anything empty or suspicious — the
    /// command is interpolated into a guest shell line, so this is the trust
    /// boundary. The container id comes from `docker ps`, not the user.
    /// `sh` (not `bash`) is the default: it's present in virtually every image,
    /// whereas bash often isn't (alpine/distroless), where attach would fail.
    func requestDockerAttach(containerID: String, shell: String, in pane: SessionPane) {
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/_-.")
        let trimmed = shell.trimmingCharacters(in: .whitespaces)
        let safe = !trimmed.isEmpty && trimmed.unicodeScalars.allSatisfy(allowed.contains)
            ? trimmed : "sh"
        sendCommand("docker-attach \(containerID) \(safe)", in: pane)
    }

    private func sanitizedDockerID(_ raw: String) -> String? { DockerGuestVerbs.sanitizedID(raw) }

    func requestDockerStart(containerID: String, in pane: SessionPane) {
        guard let id = sanitizedDockerID(containerID) else { return }
        sendCommand("docker-start \(id)", in: pane)
    }

    func requestDockerStop(containerID: String, in pane: SessionPane) {
        guard let id = sanitizedDockerID(containerID) else { return }
        sendCommand("docker-stop \(id)", in: pane)
    }

    func requestDockerRemove(containerID: String, in pane: SessionPane) {
        guard let id = sanitizedDockerID(containerID) else { return }
        sendCommand("docker-remove \(id)", in: pane)
    }

    /// Open `docker logs -f <container>` in a new tmux tab nested under the
    /// container in the source-list.
    func requestDockerLogs(containerID: String, in pane: SessionPane) {
        guard let id = sanitizedDockerID(containerID) else { return }
        sendCommand("docker-logs \(id)", in: pane)
    }

    static func sanitizedVolumeName(_ raw: String) -> String? { DockerGuestVerbs.sanitizedVolumeName(raw) }

    func requestDockerVolumeCreate(name: String, in pane: SessionPane) {
        guard let n = Self.sanitizedVolumeName(name) else { return }
        sendCommand("docker-volume-create \(n)", in: pane)
    }

    func requestDockerVolumeRemove(name: String, in pane: SessionPane) {
        guard let n = Self.sanitizedVolumeName(name) else { return }
        sendCommand("docker-volume-remove \(n)", in: pane)
    }

    /// Install cross-arch QEMU emulation (binfmt handlers) in the workspace.
    func requestDockerBinfmtInstall(in pane: SessionPane) {
        sendCommand("docker-binfmt", in: pane)
    }

    /// Disable cross-arch emulation (unregister binfmt + drop the marker).
    func requestDockerBinfmtUninstall(in pane: SessionPane) {
        sendCommand("docker-binfmt-off", in: pane)
    }

    typealias DockerRunSpec = DockerGuestVerbs.RunSpec

    /// Launch a new container. The whole `docker run -d …` command is assembled
    /// HERE with POSIX single-quoting of every user field, then run on the guest
    /// via `bash -c` — so values can't break out of their argument. Newlines are
    /// stripped (the command travels as one line in the cmd file).
    func requestDockerRun(spec: DockerRunSpec, in pane: SessionPane) {
        guard let verb = Self.dockerRunVerb(spec: spec) else { return }
        sendCommand(verb, in: pane)
    }

    static func dockerRunVerb(spec: DockerRunSpec) -> String? { DockerGuestVerbs.runVerb(spec: spec) }

    /// Toggle the guest's expensive dashboard polling (CPU/mem + images) by
    /// creating/removing the `.docker-watch` marker in the outbox. Called when a
    /// Docker dashboard is shown/hidden so `docker stats` only runs when visible.
    func setDockerWatch(_ on: Bool, in pane: SessionPane) {
        guard let outbox = pane.sandbox?.sessionDisk?.outboxDirectory else { return }
        let marker = outbox.appendingPathComponent(".docker-watch")
        if on {
            // The outbox is a read-write share the (untrusted) guest writes to.
            // `.docker-watch` is the only host write here with a fixed,
            // guest-predictable name, so a non-atomic write would follow a
            // symlink the guest plants in its place (e.g. → ~/.ssh/authorized_keys)
            // and truncate that host file. `.atomic` writes a temp file and
            // renames it into place, replacing any planted symlink instead of
            // following it — matching the safe pattern `sendCommand` uses below.
            try? Data().write(to: marker, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: marker)
        }
    }

    func sendCommand(_ command: String, in pane: SessionPane) {
        guard let outbox = pane.sandbox?.sessionDisk?.outboxDirectory else { return }
        let file = outbox.appendingPathComponent("cmd-\(UUID().uuidString).txt")
        try? (command + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    /// Window-independent outbox verb for a profile's running session — the
    /// counterpart of `sendCommand(_:in:)` for remote (fat-client) actions,
    /// where no local pane exists.
    private func sendGuestCommand(_ command: String, profileID: Profile.ID) {
        guard let outbox = runningSessions[profileID]?.sandbox.sessionDisk?.outboxDirectory else { return }
        let file = outbox.appendingPathComponent("cmd-\(UUID().uuidString).txt")
        try? (command + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    /// `setDockerWatch(_:in:)` for a window-less (remote-driven) session.
    /// Same atomic-write rationale as the pane variant above.
    func setDockerWatch(_ on: Bool, profileID: Profile.ID) {
        guard let outbox = runningSessions[profileID]?.sandbox.sessionDisk?.outboxDirectory else { return }
        let marker = outbox.appendingPathComponent(".docker-watch")
        if on {
            try? Data().write(to: marker, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: marker)
        }
    }

    /// Handle a fat-client `POST /vms/{id}/docker` action: validate host-side
    /// exactly like the local dashboard's request* methods, then send the same
    /// outbox verb the GUI would.
    @MainActor func automationDockerCommand(idOrName: String, doc: [String: Any]) -> [String: Any] {
        guard let id = resolveRunningSessionID(idOrName), runningSessions[id] != nil else {
            return ["ok": false, "error": "VM not running: \(idOrName)"]
        }
        switch DockerGuestVerbs.automationAction(doc) {
        case .send(let verb): sendGuestCommand(verb, profileID: id)
        case .watch(let on): setDockerWatch(on, profileID: id)
        case .refused(let error): return ["ok": false, "error": error]
        }
        return ["ok": true]
    }

    /// Handle a fat-client Kubernetes verb (`POST /k8s` with action "create",
    /// or `POST /k8s/{id}/{action}`). Mirrors what the local dashboard does
    /// through `kubeClusterEngine` directly.
    @MainActor func automationKubeCommand(id: String?, doc: [String: Any]) -> [String: Any] {
        let action = (doc["action"] as? String) ?? ""
        func decodeAccess(_ raw: Any?) -> KubeWorkspaceAccess? {
            guard let raw, JSONSerialization.isValidJSONObject([raw]),
                  let data = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed]) else { return nil }
            return try? JSONDecoder().decode(KubeWorkspaceAccess.self, from: data)
        }
        if id == nil {
            guard action == "create" else { return ["ok": false, "error": "unknown action: \(action)"] }
            guard let name = doc["name"] as? String, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
                return ["ok": false, "error": "missing name"]
            }
            var spec = KubeClusterSpec()
            if let raw = doc["spec"], JSONSerialization.isValidJSONObject([raw]),
               let data = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed]),
               let decoded = try? JSONDecoder().decode(KubeClusterSpec.self, from: data) {
                spec = decoded
            }
            let access = decodeAccess(doc["access"]) ?? .all
            let cluster = kubeClusterEngine.create(name: name, spec: spec, access: access,
                                                   autoStart: (doc["autoStart"] as? Bool) ?? true,
                                                   synologyPassword: doc["synologyPassword"] as? String)
            return ["ok": true, "id": cluster.id.uuidString]
        }
        guard let id, let uuid = UUID(uuidString: id), kubeClusterStore.cluster(uuid) != nil else {
            return ["ok": false, "error": "no such cluster"]
        }
        switch action {
        case "start":   kubeClusterEngine.start(uuid)
        case "stop":    Task { await self.kubeClusterEngine.stop(uuid) }
        case "restart": kubeClusterEngine.restart(uuid)
        case "delete":  Task { await self.kubeClusterEngine.delete(uuid) }
        case "access":
            guard let access = decodeAccess(doc["access"]) else { return ["ok": false, "error": "bad access"] }
            kubeClusterEngine.setAccess(uuid, access)
        case "autostart":
            kubeClusterEngine.setAutoStart(uuid, (doc["on"] as? Bool) ?? true)
        case "watch":
            kubeClusterEngine.setWatch(uuid, (doc["on"] as? Bool) ?? false)
        case "kubeconfig":
            guard let yaml = kubeClusterEngine.kubeconfigYAML(uuid) else {
                return ["ok": false, "error": "no kubeconfig yet"]
            }
            return ["ok": true, "kubeconfig": yaml]
        default:
            return ["ok": false, "error": "unknown kube action: \(action)"]
        }
        return ["ok": true]
    }

    /// Handle a fat-client registry verb (`POST /registries` "create", or
    /// `POST /registries/{id}/{action}`).
    @MainActor func automationRegistryCommand(id: String?, doc: [String: Any]) -> [String: Any] {
        let action = (doc["action"] as? String) ?? ""
        func decodeAccess(_ raw: Any?) -> KubeWorkspaceAccess? {
            guard let raw, JSONSerialization.isValidJSONObject([raw]),
                  let data = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed]) else { return nil }
            return try? JSONDecoder().decode(KubeWorkspaceAccess.self, from: data)
        }
        if id == nil {
            guard action == "create" else { return ["ok": false, "error": "unknown action: \(action)"] }
            guard let name = doc["name"] as? String, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
                return ["ok": false, "error": "missing name"]
            }
            let registry = kubeClusterEngine.createRegistry(
                name: name, access: decodeAccess(doc["access"]) ?? .all,
                memoryGB: (doc["memoryGB"] as? Int) ?? 1, diskGB: (doc["diskGB"] as? Int) ?? 40,
                autoStart: (doc["autoStart"] as? Bool) ?? true)
            return ["ok": true, "id": registry.id.uuidString]
        }
        guard let id, let uuid = UUID(uuidString: id), kubeClusterStore.registry(uuid) != nil else {
            return ["ok": false, "error": "no such registry"]
        }
        switch action {
        case "start":   kubeClusterEngine.startRegistry(uuid)
        case "stop":    Task { await self.kubeClusterEngine.stopRegistry(uuid) }
        case "restart": kubeClusterEngine.restartRegistry(uuid)
        case "delete":  Task { await self.kubeClusterEngine.deleteRegistry(uuid) }
        case "access":
            guard let access = decodeAccess(doc["access"]) else { return ["ok": false, "error": "bad access"] }
            kubeClusterEngine.setRegistryAccess(uuid, access)
        case "autostart":
            kubeClusterEngine.setRegistryAutoStart(uuid, (doc["on"] as? Bool) ?? true)
        case "watch":
            kubeClusterEngine.setWatch(uuid, (doc["on"] as? Bool) ?? false)
        default:
            return ["ok": false, "error": "unknown registry action: \(action)"]
        }
        return ["ok": true]
    }

    /// Handle a fat-client `POST /vms/{id}/file` op — the remote file browser's
    /// data plane, bridged to the same vsock `{"file": …}` channel the local
    /// one uses.
    @MainActor func automationGuestFileOp(idOrName: String, op: [String: Any],
                                          timeout: Int) async -> [String: Any] {
        // Off, its files can still be read (guestFileOp), and a file copied
        // in starts it.
        let wake = op["wake"] as? Bool == true
        guard let id = resolveRunningSessionID(idOrName)
                ?? (wake || GuestExecError.answeredOff(op) ? UUID(uuidString: idOrName).flatMap { u in profiles.first { $0.id == u }?.id } : nil) else {
            return ["error": "VM not running: \(idOrName)"]
        }
        do {
            try await agentSessionEngine.ensureUp(for: op, in: id, remotely: true)
            var op = op
            op["wake"] = nil
            return try await guestFileOp(profileID: id, op: op, timeout: timeout)
        } catch let e as GuestExecError {
            // The guest's own message (commandFailed's stderr), not the enum
            // dump: clients read the refusal from its start (`[Errno 13] …`,
            // FolderUpload.refusedByFilesystem / permissionDenied in the web
            // client), so it must arrive as the guest said it.
            return ["error": e.errorDescription ?? String(describing: e)]
        } catch let e as AgentSessionEngine.DidNotStart {
            return ["error": e.localizedDescription]
        } catch {
            return ["error": String(describing: error)]
        }
    }
}
