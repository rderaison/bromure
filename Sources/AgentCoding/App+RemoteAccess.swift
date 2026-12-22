import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Remote access: the SSH front door and the account's keys.

extension ACAppDelegate {
    // MARK: - Lifecycle

    // MARK: - Remote access (optional SSH front door)

    /// `BROMURE_AC_NO_REMOTE=1`: no SSH front door and no P2P serving — for a
    /// test instance running beside the real one.
    nonisolated static var remoteAccessSuppressed: Bool {
        ProcessInfo.processInfo.environment["BROMURE_AC_NO_REMOTE"] == "1"
    }

    /// UserDefaults-backed remote config. Defaults: disabled, port 2222,
    /// bind 0.0.0.0, both auth methods on.
    func remoteAccessConfig() -> RemoteAccessServer.Config {
        let d = UserDefaults.standard
        var c = RemoteAccessServer.Config()
        let p = ProcessInfo.processInfo.environment["BROMURE_AC_REMOTE_PORT"]
            .flatMap(Int.init) ?? d.integer(forKey: "remoteAccess.port")
        if p > 0 { c.port = p }
        c.bindAddress = d.string(forKey: "remoteAccess.bindAddress") ?? "0.0.0.0"
        // `object(forKey:) == nil` → key never set → default on.
        c.passwordAuth = d.object(forKey: "remoteAccess.passwordAuth") == nil ? true : d.bool(forKey: "remoteAccess.passwordAuth")
        c.pubkeyAuth = d.object(forKey: "remoteAccess.pubkeyAuth") == nil ? true : d.bool(forKey: "remoteAccess.pubkeyAuth")
        return c
    }

    /// Start the SSH front door iff `remoteAccess.enabled` (default OFF).
    ///
    /// Never before a base image exists (the first install): the remote
    /// side exists to create and run workspaces, which need one. A rebuild,
    /// an update or new recommended packages keep the server up -- the old
    /// image stays bootable until the new one is swapped in whole, a boot
    /// mid-swap is refused where every boot is (`prepare()` needs
    /// `hasBaseImage`), and a paused server cut every remote client off its
    /// running workspaces for the whole build. `startInit`/`startPostinstall`
    /// call this again from their completion path (a first install's start).
    @MainActor func startRemoteAccessIfNeeded() {
        guard UserDefaults.standard.bool(forKey: "remoteAccess.enabled") else { return }
        // A side-by-side test instance shares this Mac's device identity and
        // preferences: it must not answer for the Mac (SSH front door, P2P).
        guard !Self.remoteAccessSuppressed else {
            SupplyChainLog.shared.record("[remote] disabled for this instance (BROMURE_AC_NO_REMOTE).")
            return
        }
        guard imageManager.hasBaseImage else {
            SupplyChainLog.shared.record(
                "[remote] SSH front door deferred until the base image is installed.")
            return
        }
        do {
            let cfg = remoteAccessConfig()
            try RemoteAccessServer.shared.start(cfg)
            SupplyChainLog.shared.record("[remote] SSH front door started.")
            // If this Mac is enrolled as a P2P server device, also serve inbound
            // peer connection offers (no-op otherwise). Reachable clients splice
            // into the same sshd; NAT'd clients reach it via the broker.
            P2PBroker.shared.startServing(sshPort: cfg.port)
            // Pull the owner's other devices' SSH keys into authorized_keys so
            // they connect with no password and no manual `remote key add`.
            startAccountKeySync()
            updateStatusMenu()   // robot menu: reflect the now-running sshd
        } catch {
            SupplyChainLog.shared.record("[remote] start failed: \(error.localizedDescription)")
            // Surface it: remote access is enabled but the listener was refused
            // (firewall / Local Network privacy / port in use). The log alone is
            // invisible; show the decoded reason. (Headless has no GUI for this.)
            if !headless {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Remote access couldn’t start"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "OK")
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @MainActor func stopRemoteAccess() {
        RemoteAccessServer.shared.stop()
        P2PBroker.shared.stopServing()
        stopAccountKeySync()
        updateStatusMenu()   // robot menu: reflect the stopped sshd
    }

    // MARK: - Account SSH keys (passwordless fat-client authorization)

    /// The authorized_keys comment prefix that marks a key as account-managed
    /// (pulled from bromure.io) vs. a manual `remote key add`.
    private static let accountKeyMarker = "bromure-account:"

    /// Publish this Mac's SSH public key and pull the owner's OTHER devices' SSH
    /// keys into authorized_keys, so any of the user's devices connects with no
    /// password and no manual `remote key add`. Per-user scope (bromure.io only
    /// returns the caller's own devices). No-op unless enrolled + Remote Access on.
    @MainActor func syncAccountSSHKeys() {
        guard P2PBroker.remoteAccessEnabled,
              let (client, bearer) = ControlPlaneClient.current() else { return }
        let ownKey = RemoteTransport.clientPublicKey()
        let ownUser = NSUserName()   // the login clients must dial this server as
        let marker = Self.accountKeyMarker
        // Only publish when the key/login actually changed since we last did, so
        // a re-sync (esp. one triggered by a keysChanged push) doesn't re-poke
        // the control plane and echo back another keysChanged (see the storm note
        // on lastUploadedSSHKey).
        let shouldUpload = ownKey != nil && (ownKey != lastUploadedSSHKey || ownUser != lastUploadedSSHUser)
        if shouldUpload { lastUploadedSSHKey = ownKey; lastUploadedSSHUser = ownUser }
        Task {
            if shouldUpload, let ownKey {
                try? await client.uploadSSHKey(bearer: bearer, sshPublicKey: ownKey, sshUsername: ownUser)
            }
            guard let keys = try? await client.listSSHKeys(bearer: bearer) else { return }
            // Re-tag each key's comment with our marker + device id, so the
            // reconcile prunes only account keys and never manual ones.
            // An agent host's key is tagged so it can only attach its machine
            // (still under `marker`, so the reconcile manages it).
            let lines: [String] = keys.compactMap { k in
                let p = k.sshPublicKey.split(separator: " ").map(String.init)
                guard p.count >= 2 else { return nil }
                return "\(p[0]) \(p[1]) \(k.authorizedKeysComment)"
            }
            await MainActor.run {
                RemoteAccessServer.shared.setManagedKeys(marker: marker, lines: lines)
            }
        }
    }

    /// Sync now and every few minutes while Remote Access is on, so a device
    /// enrolled later is authorized without a restart (the reconcile only
    /// rewrites/reloads on an actual change, so this is cheap).
    @MainActor func startAccountKeySync() {
        syncAccountSSHKeys()
        guard accountKeySyncTimer == nil else { return }
        let t = Timer(timeInterval: 180, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.syncAccountSSHKeys() }
        }
        RunLoop.main.add(t, forMode: .common)
        accountKeySyncTimer = t
        // Push path: re-sync the instant bromure.io says a peer logged in/out,
        // so a new device is authorized (and a logged-out one dropped) in
        // seconds rather than on the next 3-minute tick.
        accountKeysObserver = NotificationCenter.default.addObserver(
            forName: .bromureAccountKeysChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.syncAccountSSHKeys() }
        }
    }

    @MainActor func stopAccountKeySync() {
        accountKeySyncTimer?.invalidate()
        accountKeySyncTimer = nil
        if let o = accountKeysObserver {
            NotificationCenter.default.removeObserver(o)
            accountKeysObserver = nil
        }
    }

    /// Apply a config change coming from the CLI (`remote …`) or Preferences.
    /// Persists to UserDefaults, then (re)starts or stops sshd. Returns a
    /// status dict (same shape as `remoteAccessStatus`).
    @MainActor func remoteAccessApply(_ spec: [String: Any]) -> [String: Any] {
        let d = UserDefaults.standard
        if let port = spec["port"] as? Int {
            guard port > 0, port < 65536 else { return ["error": "port must be in 1..65535"] }
            guard port >= 1024 else { return ["error": "port must be ≥ 1024 (non-root can't bind privileged ports)"] }
            d.set(port, forKey: "remoteAccess.port")
        }
        if let bind = spec["bindAddress"] as? String, !bind.isEmpty {
            d.set(bind, forKey: "remoteAccess.bindAddress")
        }
        if let pw = spec["passwordAuth"] as? Bool { d.set(pw, forKey: "remoteAccess.passwordAuth") }
        if let pk = spec["pubkeyAuth"] as? Bool { d.set(pk, forKey: "remoteAccess.pubkeyAuth") }

        if let enabled = spec["enabled"] as? Bool {
            let cfg = remoteAccessConfig()
            guard cfg.passwordAuth || cfg.pubkeyAuth else {
                return ["error": "Enable at least one of password / public-key auth."]
            }
            // No SSH before a base image exists -- same invariant
            // startRemoteAccessIfNeeded enforces at launch. Refuse instead of
            // deferring silently so the CLI/Preferences caller knows nothing
            // is listening. (A rebuild in flight is fine: the old image stays.)
            if enabled, !imageManager.hasBaseImage {
                return ["error": "No base image yet — enable remote access once it is installed."]
            }
            d.set(enabled, forKey: "remoteAccess.enabled")
            if enabled {
                do { try RemoteAccessServer.shared.start(cfg) }
                catch { return ["error": error.localizedDescription] }
                // Advertise this Mac as a P2P server too (if enrolled). Server
                // reachability follows the Remote Access switch.
                P2PBroker.shared.startServing(sshPort: cfg.port)
            } else {
                RemoteAccessServer.shared.stop()
                P2PBroker.shared.stopServing()
            }
        } else if d.bool(forKey: "remoteAccess.enabled") {
            // No enable/disable in this call but we're on → apply live.
            // (Skipped before a first image: the server isn't up yet; the
            // post-install start picks the new config up.)
            if imageManager.hasBaseImage {
                let cfg = remoteAccessConfig()
                do { try RemoteAccessServer.shared.start(cfg) }
                catch { return ["error": error.localizedDescription] }
                // A live port change moves sshd; P2P must advertise the new
                // port too, or peers keep being handed the old one. startServing
                // is idempotent and re-maps on a port change.
                P2PBroker.shared.startServing(sshPort: cfg.port)
            }
        }
        return remoteAccessStatus()
    }

    /// "<ip>:<port>" a remote client would use: the bound address, or — when
    /// bound to all interfaces (0.0.0.0) — this Mac's primary LAN IPv4.
    @MainActor func remoteReachableAddress() -> String {
        let cfg = remoteAccessConfig()
        let ip = cfg.bindAddress == "0.0.0.0"
            ? (HostNetwork.primaryIPv4() ?? "this Mac's IP") : cfg.bindAddress
        return "\(ip):\(cfg.port)"
    }

    @MainActor func remoteAccessStatus() -> [String: Any] {
        let d = UserDefaults.standard
        let cfg = remoteAccessConfig()
        let server = RemoteAccessServer.shared
        let user = NSUserName()
        let host = cfg.bindAddress == "0.0.0.0"
            ? (HostNetwork.primaryIPv4() ?? "<this-mac-ip>") : cfg.bindAddress
        let keys = server.listAuthorizedKeys().map { k in
            ["type": k.type, "comment": k.comment, "fingerprint": k.fingerprint] as [String: Any]
        }
        return [
            "enabled": d.bool(forKey: "remoteAccess.enabled"),
            "running": server.isRunning,
            "port": cfg.port,
            "bindAddress": cfg.bindAddress,
            "passwordAuth": cfg.passwordAuth,
            "pubkeyAuth": cfg.pubkeyAuth,
            "fingerprint": server.hostKeyFingerprint() ?? "(not generated yet)",
            "user": user,
            "connect": "ssh -p \(cfg.port) \(user)@\(host)",
            "authorizedKeys": keys,
            "authorizedKeysProblem": server.authorizedKeysProblem ?? "",
            // The fat-client E2E's app-generated login, by name only (its
            // password is only ever in POST /remote/test-login's reply).
            "testLoginUser": RemoteTestLogin.shared.current?.user ?? "",
            "testLoginKeys": RemoteTestLogin.shared.keyFingerprints,
        ]
    }

    @MainActor func remoteAccessAddKey(_ pub: String) -> [String: Any] {
        do {
            try RemoteAccessServer.shared.addAuthorizedKey(pub)
            let added = RemoteAccessServer.shared.listAuthorizedKeys().last
            return ["ok": true, "fingerprint": added?.fingerprint ?? "ok"]
        } catch { return ["error": error.localizedDescription] }
    }

    @MainActor func remoteAccessRemoveKey(_ selector: String) -> [String: Any] {
        do { try RemoteAccessServer.shared.removeAuthorizedKey(selector); return ["ok": true] }
        catch { return ["error": error.localizedDescription] }
    }
}
