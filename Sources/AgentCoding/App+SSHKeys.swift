import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// The SSH keys workspaces may use.

extension ACAppDelegate {
    /// Load the profile's ssh keys from its host-only agent dir.
    /// Returns an empty array if the new-format raw key hasn't been
    /// generated yet — vocally so the user knows they need to
    /// regenerate (the old OpenSSH-format files we used to write
    /// aren't loadable through this path).
    func loadAgentKeys(for profile: Profile) -> [AgentKey] {
        let dir = store.profileDirectory(for: profile)
            .appendingPathComponent("agent", isDirectory: true)
        let raw = dir.appendingPathComponent("id_ed25519.raw")

        guard FileManager.default.fileExists(atPath: raw.path) else {
            if profile.sshPublicKey != nil {
                FileHandle.standardError.write(Data(
                    "[mitm] profile '\(profile.name)' has an SSH public key on file but no agent/id_ed25519.raw — regenerate via Credentials → SSH key → Regenerate\n".utf8))
            } else if runningSessions[profile.id]?.kubeClusterID == nil,
                      profiles.contains(where: { $0.id == profile.id }) {
                // Only a user workspace: the infrastructure machines (cluster
                // nodes, registries, the messaging connector) never have one.
                FileHandle.standardError.write(Data(
                    "[mitm] profile '\(profile.name)' has no SSH key configured — toggle 'Generate' in Credentials if you want one\n".utf8))
            }
            return []
        }
        guard let rawData = try? Data(contentsOf: raw), rawData.count == 64 else {
            FileHandle.standardError.write(Data(
                "[mitm] profile '\(profile.name)' agent/id_ed25519.raw is malformed (\(((try? Data(contentsOf: raw))?.count) ?? -1) bytes, expected 64) — regenerate\n".utf8))
            return []
        }
        // raw layout: 32-byte seed (private) + 32-byte public.
        let secret = rawData.prefix(32)
        let publicKey = rawData.suffix(32)
        FileHandle.standardError.write(Data(
            "[mitm] loaded 1 agent key from \(raw.path)\n".utf8))
        return [AgentKey(comment: "bromure-ac",
                         publicKey: Data(publicKey),
                         seed: Data(secret),
                         requireApproval: profile.sshKeyRequiresApproval,
                         consentCredentialID: ConsentCredentialID.bromureSSHKey())]
    }

    /// Extract the SSH wire-format public-key blob from an OpenSSH
    /// public-key line (`<keytype> <base64> [comment]`). The base64
    /// payload IS the wire-format blob the SSH client passes to
    /// SIGN_REQUEST as the key identifier, so callers can match it
    /// 1:1 against incoming sign requests.
    ///
    /// Returns nil for empty / malformed input — callers that can't
    /// resolve a blob skip the consent gate (better than refusing to
    /// sign for keys we can't identify).
    /// The imported keys whose signing asks first (`requireApproval`), by
    /// public-key blob. Keys without a public key can't be matched by blob
    /// and sign without a prompt.
    nonisolated static func importedKeyApprovals(_ profile: Profile) -> [Data: SSHAgentServer.ImportedApproval] {
        var approvals: [Data: SSHAgentServer.ImportedApproval] = [:]
        for k in profile.importedSSHKeys where k.requireApproval {
            guard let blob = sshPublicKeyBlob(fromOpenSSHText: k.publicKeyText) else { continue }
            approvals[blob] = SSHAgentServer.ImportedApproval(
                label: k.label, consentCredentialID: ConsentCredentialID.sshKey(k.id.uuidString))
        }
        return approvals
    }

    /// A running session's gates after a live edit: the saved profile's —
    /// plus every gate `running` holds for a key no longer on the list. A
    /// key taken off stays loaded in the agent until the restart: it stays
    /// gated, through any number of later edits (carried from the running
    /// map, not from the profile before this one), never let through ungated.
    nonisolated static func liveImportedKeyApprovals(running: [Data: SSHAgentServer.ImportedApproval],
                                                     to new: Profile) -> [Data: SSHAgentServer.ImportedApproval] {
        var approvals = importedKeyApprovals(new)
        let listed = Set(new.importedSSHKeys.compactMap { sshPublicKeyBlob(fromOpenSSHText: $0.publicKeyText) })
        for (blob, a) in running where !listed.contains(blob) { approvals[blob] = a }
        return approvals
    }

    /// Host-agent keys (YubiKey & co.) the VM may see and sign with: blob → socket.
    nonisolated static func hostAgentKeys(_ profile: Profile) -> [Data: String] {
        var keys: [Data: String] = [:]
        for k in profile.importedSSHKeys {
            guard let socket = k.hostAgentSocket,
                  let blob = sshPublicKeyBlob(fromOpenSSHText: k.publicKeyText) else { continue }
            keys[blob] = socket
        }
        return keys
    }

    private func sshPublicKeyBlob(fromOpenSSHText text: String) -> Data? {
        Self.sshPublicKeyBlob(fromOpenSSHText: text)
    }

    nonisolated static func sshPublicKeyBlob(fromOpenSSHText text: String) -> Data? {
        let line = text.split(whereSeparator: \.isNewline)
            .first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let parts = line.split(separator: " ", maxSplits: 2,
                               omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        return Data(base64Encoded: String(parts[1]))
    }

    /// Copy a user-supplied SSH private key into the profile's
    /// host-only `agent/imported/` dir, optionally storing the
    /// passphrase in the macOS keychain. Reads the matching `.pub`
    /// file if present so the editor can show the public key text
    /// without re-deriving it. Returns the metadata to store on the
    /// profile.
    func importSSHKey(at sourceURL: URL,
                      passphrase: String?,
                      label: String,
                      for profile: Profile) throws -> ImportedSSHKey {
        let importedDir = store.profileDirectory(for: profile)
            .appendingPathComponent("agent/imported", isDirectory: true)
        try FileManager.default.createDirectory(
            at: importedDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)])

        // Rename on copy: original filename leaks intent ("work_id_rsa")
        // and could collide. UUID-prefix keeps things scoped + unique.
        let basename = "\(UUID().uuidString)-\(sourceURL.lastPathComponent)"
        let dst = importedDir.appendingPathComponent(basename)
        try FileManager.default.copyItem(at: sourceURL, to: dst)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: dst.path)

        // Pull the matching .pub for display purposes if the user had
        // one alongside (typical: ~/.ssh/id_ed25519 + .pub).
        var pubText = ""
        let candidatePub = sourceURL.deletingPathExtension()
            .appendingPathExtension("pub")
        // ssh keypair convention: the file might be id_ed25519 with no
        // extension and id_ed25519.pub. Try both forms.
        let altPub = URL(fileURLWithPath: sourceURL.path + ".pub")
        for pubURL in [altPub, candidatePub] {
            if let s = try? String(contentsOf: pubURL, encoding: .utf8) {
                pubText = s.trimmingCharacters(in: .whitespacesAndNewlines)
                let pubDst = importedDir.appendingPathComponent(basename + ".pub")
                try? FileManager.default.copyItem(at: pubURL, to: pubDst)
                break
            }
        }

        let trimmed = passphrase?.trimmingCharacters(in: CharacterSet()) ?? ""

        // If we still don't have the public-key text (common for .pem
        // imports), derive it from the private key via `ssh-keygen
        // -y -f <key> -P <passphrase>`. Captures stdout, caches the
        // result on disk so future launches don't re-run ssh-keygen,
        // and unblocks the per-key consent gate (which keys requests
        // by the wire-format public-key blob).
        if pubText.isEmpty {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            // -y: print public-key text from a private file.
            // -P: passphrase. Empty string for unencrypted keys —
            //     ssh-keygen accepts empty -P silently.
            p.arguments = ["-y", "-f", dst.path, "-P", trimmed]
            let outPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
            if p.terminationStatus == 0,
               let data = try? outPipe.fileHandleForReading.readToEnd(),
               let s = String(data: data, encoding: .utf8) {
                let derived = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !derived.isEmpty {
                    pubText = derived
                    // Cache the derived pub next to the private key so
                    // future launches read it from disk (avoids the
                    // ssh-keygen shell-out and avoids needing the
                    // passphrase again post-import).
                    let pubDst = importedDir.appendingPathComponent(basename + ".pub")
                    try? derived.write(to: pubDst, atomically: true, encoding: .utf8)
                }
            }
        }
        let hasPass = !trimmed.isEmpty
        if hasPass {
            try PassphraseKeychain.set(passphrase: trimmed,
                                       profileID: profile.id,
                                       filename: basename)
        }

        return ImportedSSHKey(
            label: label.isEmpty ? sourceURL.lastPathComponent : label,
            filename: basename,
            publicKeyText: pubText,
            hasPassphrase: hasPass)
    }

    /// The Guardrails pane's view of one workspace's consent grants.
    nonisolated static func consentGrantControls(_ broker: ConsentBroker,
                                                 profileID: UUID) -> ProfileEditorView.ConsentGrantControls {
        ProfileEditorView.ConsentGrantControls(
            status: {
                var out: [String: ProfileEditorView.ConsentGrantStatus] = [:]
                for e in await broker.snapshot() where e.profileID == profileID {
                    out[e.credentialID] = .init(denied: e.kind == .deny, expiration: e.expiration,
                                                sessionScoped: e.isSessionScoped)
                }
                return out
            },
            allow: { id, name, minutes in
                let decision: ConsentBroker.Decision = switch minutes {
                case nil: .allowSession
                case 5: .allow5min
                default: .allow1hr
                }
                await broker.grant(profileID: profileID, credentialID: id, decision,
                                   credentialDisplayName: name)
            },
            deny: { id, name, minutes in
                await broker.deny(profileID: profileID, credentialID: id,
                                  for: minutes.map { TimeInterval($0 * 60) },
                                  credentialDisplayName: name)
            },
            revoke: { id in await broker.revoke(profileID: profileID, credentialID: id) })
    }

    /// The keys a host ssh-agent holds, as `ImportedSSHKey`s ready to
    /// add to a profile: nothing is copied — `hostAgentSocket` points
    /// signing back at the agent. `socket` is a `hostAgentSocket` value
    /// ("" = this process's SSH_AUTH_SOCK).
    nonisolated static func listHostAgentKeys(socket: String) throws -> [ImportedSSHKey] {
        func fail(_ msg: String) -> NSError {
            NSError(domain: "BromureAC", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        guard let path = HostAgentClient.resolveHostSocket(socket) else {
            throw fail(NSLocalizedString("SSH_AUTH_SOCK isn't set for Bromure.", comment: ""))
        }
        guard FileManager.default.fileExists(atPath: path) else {
            throw fail(String(format: NSLocalizedString("No agent socket at %@.", comment: ""), path))
        }
        return HostAgentClient(socketPath: path, timeout: 10, hostAgent: true).identities().compactMap { ident in
            // The blob opens with the key type as an ssh-string.
            guard ident.blob.count > 4 else { return nil }
            let n = ident.blob.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, 4 + n <= ident.blob.count,
                  let type = String(data: ident.blob.subdata(in: 4..<(4 + n)), encoding: .utf8)
            else { return nil }
            let comment = ident.comment.trimmingCharacters(in: .whitespacesAndNewlines)
            return ImportedSSHKey(
                label: comment.isEmpty ? type : comment,
                filename: "",
                publicKeyText: "\(type) \(ident.blob.base64EncodedString())"
                    + (comment.isEmpty ? "" : " \(comment)"),
                hostAgentSocket: socket)
        }
    }

    /// Remove an imported key: file + (optional) keychain entry. The
    /// editor calls this when the user clicks the row's minus button.
    func removeImportedSSHKey(_ key: ImportedSSHKey, for profile: Profile) {
        // A host-agent key has no file (filename "" would name the whole
        // imported/ dir) — the agent keeps it.
        guard !key.isFromHostAgent, !key.filename.isEmpty else { return }
        let importedDir = store.profileDirectory(for: profile)
            .appendingPathComponent("agent/imported", isDirectory: true)
        try? FileManager.default.removeItem(
            at: importedDir.appendingPathComponent(key.filename))
        try? FileManager.default.removeItem(
            at: importedDir.appendingPathComponent(key.filename + ".pub"))
        if key.hasPassphrase {
            PassphraseKeychain.delete(profileID: profile.id, filename: key.filename)
        }
    }

    /// Walk the profile's imported keys and ssh-add each one into the
    /// private bromure agent. Called from `launch()` after the auto-
    /// generated key is loaded so multiple keys end up live in the
    /// agent simultaneously.
    func loadImportedSSHKeys(for profile: Profile) {
        guard !profile.importedSSHKeys.isEmpty,
              let agentSocket = mitmEngine?.sshAgentSocket(for: profile.id) else { return }
        let importedDir = store.profileDirectory(for: profile)
            .appendingPathComponent("agent/imported", isDirectory: true)
        for key in profile.importedSSHKeys where !key.isFromHostAgent {
            let path = importedDir.appendingPathComponent(key.filename).path
            guard FileManager.default.fileExists(atPath: path) else {
                FileHandle.standardError.write(Data(
                    "[mitm] imported key '\(key.label)' missing on disk (\(path))\n".utf8))
                continue
            }
            sshAddImportedKey(path: path,
                              label: key.label,
                              passphrase: key.hasPassphrase
                                  ? PassphraseKeychain.get(profileID: profile.id, filename: key.filename)
                                  : nil,
                              agentSocket: agentSocket)
        }
    }

    /// Run `ssh-add <path>` against our private agent, feeding the
    /// passphrase via the SSH_ASKPASS env-var protocol when one is
    /// known. The askpass script lives in /tmp for the duration of
    /// the call and is unlinked immediately after. SSH_ASKPASS_REQUIRE=force
    /// makes ssh-add use the script even though we're not running
    /// under X11 / a TTY.
    private func sshAddImportedKey(path: String,
                                   label: String,
                                   passphrase: String?,
                                   agentSocket: String) {
        var env = ProcessInfo.processInfo.environment
        env["SSH_AUTH_SOCK"] = agentSocket

        // ssh-add never prompts on a terminal. It reads a passphrase from
        // /dev/tty, not stdin — and an app started from a shell has one:
        // ssh-add tried it from the background, the kernel stopped it
        // (SIGTTOU), and the launch waited on it forever with the main
        // thread (a 20-minute beachball on a key with no stored
        // passphrase). So askpass, always (Apple's ssh-add wants DISPLAY
        // too, or SSH_ASKPASS_REQUIRE=force: both), and it answers once:
        // the stored passphrase, then nothing — a wrong one would be
        // offered again on every "Bad passphrase, try again".
        let askpassURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bromure-ac-askpass-\(UUID().uuidString).sh")
        try? Self.askpassScript(passphrase: passphrase)
            .write(to: askpassURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: askpassURL.path)
        env["SSH_ASKPASS"] = askpassURL.path
        env["DISPLAY"] = ":0"
        env["SSH_ASKPASS_REQUIRE"] = "force"

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
        p.arguments = [path]
        p.environment = env
        p.standardInput = FileHandle(forReadingAtPath: "/dev/null")
        p.standardOutput = Pipe()
        let stderr = Pipe()
        p.standardError = stderr
        defer {
            try? FileManager.default.removeItem(at: askpassURL)
            try? FileManager.default.removeItem(atPath: askpassURL.path + ".used")
        }
        do {
            guard try Self.runBounded(p, seconds: 15) else {
                FileHandle.standardError.write(Data(
                    "[mitm] ssh-add (imported '\(label)') didn't finish in 15 s — stopped it\n".utf8))
                return
            }
            if p.terminationStatus != 0 {
                let msg = String(data: stderr.fileHandleForReading.readDataToEndOfFile(),
                                 encoding: .utf8) ?? ""
                FileHandle.standardError.write(Data(
                    "[mitm] ssh-add (imported '\(label)') failed (\(p.terminationStatus)): \(msg)\n".utf8))
            } else {
                FileHandle.standardError.write(Data(
                    "[mitm] added imported key '\(label)' from \(path)\n".utf8))
            }
        } catch {
            FileHandle.standardError.write(Data(
                "[mitm] ssh-add (imported '\(label)') launch failed: \(error)\n".utf8))
        }
    }

    /// The askpass ssh-add runs for an imported key: the passphrase (when
    /// there is one) on its first call, a refusal after — ssh-add asks
    /// again after a wrong one, for as long as it gets an answer.
    nonisolated static func askpassScript(passphrase: String?) -> String {
        guard let pass = passphrase, !pass.isEmpty else { return "#!/bin/sh\nexit 1\n" }
        let escaped = pass.replacingOccurrences(of: "'", with: "'\\''")
        return "#!/bin/sh\n[ -e \"$0.used\" ] && exit 1\n: > \"$0.used\"\nprintf '%s\\n' '\(escaped)'\n"
    }

    /// Run `p` and wait at most `seconds` for it; past that it is killed
    /// (SIGKILL: a stopped process ignores the rest until continued).
    /// false = it had to be killed.
    nonisolated static func runBounded(_ p: Process, seconds: TimeInterval) throws -> Bool {
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        try p.run()
        if done.wait(timeout: .now() + seconds) == .success { return true }
        kill(p.processIdentifier, SIGKILL)
        _ = done.wait(timeout: .now() + 2)
        return false
    }

    /// Add the per-profile key to bromure's private ssh-agent so the
    /// in-VM ssh client can sign with it without the user having to
    /// `ssh-add` anything by hand. Idempotent — re-adding an already-
    /// loaded key is harmless. Removed in `windowWillClose`.
    ///
    /// The user's macOS launchd ssh-agent is intentionally NOT a
    /// target — exposing it to the VM was the source of an earlier
    /// security gap; see `SSHAgentServer` for the full rationale.
    func addKeyToHostAgent(seed: Data, publicKey: Data, comment: String,
                                   profileID: UUID) {
        // Target THIS WORKSPACE's ssh-agent: predictable lifecycle (key
        // gone when the session ends) and, critically, no other
        // workspace's VM can enumerate or sign with it — an agent signs
        // for anything it holds, so the agent boundary is the isolation
        // boundary.
        guard let sock = mitmEngine?.sshAgentSocket(for: profileID) else {
            FileHandle.standardError.write(Data(
                "[mitm] skipping ssh-add — no ssh-agent for this workspace\n".utf8))
            return
        }
        let pem = OpenSSHKeyFormat.ed25519PEM(
            seed: seed, publicKey: publicKey, comment: comment)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
        p.arguments = ["-"]
        var env = ProcessInfo.processInfo.environment
        env["SSH_AUTH_SOCK"] = sock
        // Belt-and-braces: macOS ssh-add uses `--apple-use-keychain`
        // when adding to the system agent — but not setting that means
        // in-memory only, which is exactly what we want for ephemeral
        // session loads.
        p.environment = env
        let stdin = Pipe()
        let stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = Pipe()
        p.standardError = stderr
        do {
            try p.run()
            try stdin.fileHandleForWriting.write(contentsOf: pem)
            try stdin.fileHandleForWriting.close()
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                let msg = String(data: stderr.fileHandleForReading.readDataToEndOfFile(),
                                 encoding: .utf8) ?? ""
                FileHandle.standardError.write(Data(
                    "[mitm] ssh-add failed (\(p.terminationStatus)): \(msg)\n".utf8))
            } else {
                FileHandle.standardError.write(Data(
                    "[mitm] added per-profile key to host ssh-agent (\(comment))\n".utf8))
            }
        } catch {
            FileHandle.standardError.write(Data(
                "[mitm] ssh-add launch failed: \(error)\n".utf8))
        }
    }

    /// Remove a key from the host ssh-agent by sending the agent
    /// protocol's REMOVE_IDENTITY message directly — sidesteps
    /// `ssh-add -d` needing a file path. Best-effort.
    func removeKeyFromHostAgent(publicKey: Data, profileID: UUID) {
        guard let host = HostAgentClient.client(for: profileID) else { return }
        let blob = OpenSSHKeyFormat.ed25519PublicBlob(publicKey: publicKey)
        // SSH_AGENTC_REMOVE_IDENTITY = 18; payload = ssh-string(blob).
        var msg = Data([18])
        var len = UInt32(blob.count).bigEndian
        msg.append(Data(bytes: &len, count: 4))
        msg.append(blob)
        _ = host.request(msg)
    }

    /// Mint a fresh Curve25519 ed25519 keypair into `dir` (the profile's
    /// host-only agent directory). The raw seed + public bytes are
    /// written to `id_ed25519.raw` so the in-process ssh-agent can load
    /// it; an OpenSSH-format public key is written to `id_ed25519.pub`
    /// for display + paste-into-GitHub. **No private key file** is
    /// produced — there's literally no plaintext form to leak.
    func makeSSHKey(in dir: URL) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: NSNumber(value: 0o700)])

        let key = Curve25519.Signing.PrivateKey()
        let seed = key.rawRepresentation             // 32 bytes
        let pub  = key.publicKey.rawRepresentation   // 32 bytes

        // raw layout: 32 seed + 32 public = 64 bytes. Single file so
        // host-side load is one read; agent-side, the seed reconstructs
        // the full PrivateKey via Curve25519.Signing.PrivateKey(rawRepresentation:).
        var raw = Data()
        raw.append(seed)
        raw.append(pub)
        let rawURL = dir.appendingPathComponent("id_ed25519.raw")
        try raw.write(to: rawURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                             ofItemAtPath: rawURL.path)

        // OpenSSH public key: ssh-ed25519 <base64-blob> <comment>
        // Blob: ssh-string("ssh-ed25519") || ssh-string(public-key)
        let label = "ssh-ed25519"
        var blob = Data()
        blob.append(uint32be(UInt32(label.utf8.count)))
        blob.append(Data(label.utf8))
        blob.append(uint32be(UInt32(pub.count)))
        blob.append(pub)
        let pubText = "ssh-ed25519 \(blob.base64EncodedString()) bromure-ac"
        let pubURL = dir.appendingPathComponent("id_ed25519.pub")
        try pubText.write(to: pubURL, atomically: true, encoding: .utf8)

        // Belt-and-braces: nuke any prior OpenSSH-private-key in the
        // profile's VM-visible home dir. The previous codepath wrote
        // one there; under the new model nothing private should ever
        // sit in /home/ubuntu/.ssh.
        let homeSSH = store.homeDirectory(for: profileFromAgentDir(dir))
            .appendingPathComponent(".ssh", isDirectory: true)
        let stalePriv = homeSSH.appendingPathComponent("id_ed25519")
        try? fm.removeItem(at: stalePriv)
        // Keep id_ed25519.pub in the VM home for the user's reference.
        if fm.fileExists(atPath: homeSSH.path) {
            try? pubText.write(
                to: homeSSH.appendingPathComponent("id_ed25519.pub"),
                atomically: true, encoding: .utf8)
        }

        return pubText
    }

    /// Reverse-derive the profile from the agent dir URL — the agent
    /// dir is `…/profiles/<UUID>/agent`, two levels above. Used only
    /// for the housekeeping step in makeSSHKey.
    private func profileFromAgentDir(_ url: URL) -> Profile {
        let id = url.deletingLastPathComponent().lastPathComponent
        guard let uuid = UUID(uuidString: id),
              let p = profiles.first(where: { $0.id == uuid }) else {
            // Fallback: return a placeholder profile; the cleanup
            // step is best-effort anyway.
            return Profile(name: "", tool: .claude, authMode: .token)
        }
        return p
    }
}
