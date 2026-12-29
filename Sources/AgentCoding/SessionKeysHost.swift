import Foundation

// The keys panel's server half (SessionKeys.swift): GET and POST
// /profiles/{id}/keys. Answers name keys, never any part of a secret.

/// A key for a workspace, as a client sends it.
struct NewKey: Codable, Equatable {
    var kind: String
    var secret: String
    /// git, docker
    var host: String?
    var username: String?
    /// aws: the access key ID; twilio: the SID
    var id: String?
    /// aws
    var session: String?
    /// manual
    var name: String?
    var variable: String?
    var hosts: [String]?
}

enum SessionKeysHost {
    struct Refusal: Error {
        let status: Int
        let message: String
        var exists: [String] = []
    }

    /// What a panel shows of `p`. `others`: the same user's other workspaces.
    static func state(_ p: Profile, others: [Profile], running: Bool, restart: Bool) -> [String: Any] {
        [
            "ok": true, "name": p.name, "running": running, "restart": running && restart,
            "keys": p.configuredCredentials().map { ref -> [String: Any] in
                ["ref": ref.id, "kind": ref.editorType.rawValue, "title": p.keyTitle(ref), "hosts": p.credentialHosts(ref),
                 "asks": p.credentialAsksFirst(ref), "removable": removable(ref)]
            },
            "offers": offers(p, others),
        ]
    }

    static let mostOffers = 6

    /// One per kind and host: the workspace used last has it.
    private static func offers(_ p: Profile, _ others: [Profile]) -> [[String: Any]] {
        var out: [[String: Any]] = [], seen = Set<String>()
        let recent = others.filter { $0.id != p.id }
            .sorted { ($0.lastUsedAt ?? $0.createdAt) > ($1.lastUsedAt ?? $1.createdAt) }
        for o in recent {
            for ref in o.teleportOptions where p.teleportStatus(ref, from: o) == .missing {
                guard seen.insert(o.offerKey(ref)).inserted else { continue }
                out.append(["from": o.id.uuidString, "workspace": o.name, "ref": ref.id,
                            "kind": ref.editorType.rawValue, "title": o.keyTitle(ref)])
                if out.count == mostOffers { return out }
            }
        }
        return out
    }

    /// Agent keys are the Models settings'; SSH keys have files of their own.
    static func removable(_ ref: CredentialRef) -> Bool {
        switch ref {
        case .primaryToolKey, .additionalTool, .managedSSHKey, .importedSSHKey: return false
        default: return true
        }
    }

    /// Carry out `body` on `p`; the refs it added. Throws a `Refusal`, with
    /// `p` left as it was.
    static func apply(_ body: [String: Any], to p: inout Profile, others: [Profile]) throws -> [CredentialRef] {
        var new = p
        let added: [CredentialRef]
        switch body["op"] as? String {
        case "add":
            guard let list = body["keys"] as? [[String: Any]], !list.isEmpty, list.count <= 100,
                  let data = try? JSONSerialization.data(withJSONObject: list),
                  let keys = try? JSONDecoder().decode([NewKey].self, from: data) else { throw Refusal(status: 400, message: "keys required") }
            added = try add(keys, to: &new, replace: body["replace"] as? Bool ?? false)
        case "copy":
            guard let from = (body["from"] as? String).flatMap(UUID.init(uuidString:)),
                  let ref = (body["ref"] as? String).flatMap(CredentialRef.init(wireID:)),
                  let source = others.first(where: { $0.id == from }), source.id != p.id else { throw gone }
            let before = Set(new.configuredCredentials())
            guard new.addTeleportCredential(ref, from: source) else { throw gone }
            added = new.configuredCredentials().filter { !before.contains($0) }
        case "remove":
            guard let ref = (body["ref"] as? String).flatMap(CredentialRef.init(wireID:)), removable(ref),
                  new.configuredCredentials().contains(ref) else { throw gone }
            remove(ref, from: &new)
            added = []
        default: throw Refusal(status: 400, message: "op must be add, copy or remove")
        }
        p = new
        return added
    }

    private static var gone: Refusal {
        Refusal(status: 409, message: NSLocalizedString("Something changed in the meantime. Check the credentials again.", comment: "teleport"))
    }

    private static func remove(_ ref: CredentialRef, from p: inout Profile) {
        switch ref {
        case .git(let id): p.gitHTTPSCredentials.removeAll { $0.id == id }
        case .manual(let id): p.manualTokens.removeAll { $0.id == id }
        case .docker(let id): p.dockerRegistries.removeAll { $0.id == id }
        case .database(let id): p.httpDatabases.removeAll { $0.id == id }
        case .kube(let id): p.kubeconfigs.removeAll { $0.id == id }
        case .aws: p.awsCredentials = AWSCredentials()
        case .digitalOcean: p.digitalOceanToken = ""
        case .linear: p.linearToken = ""
        case .twilio: p.twilioCredential = TwilioCredential()
        default: break
        }
    }

    private static func add(_ keys: [NewKey], to p: inout Profile, replace: Bool) throws -> [CredentialRef] {
        let before = Set(p.configuredCredentials())
        var exists: [String] = []
        func bad(_ why: String) -> Refusal { Refusal(status: 400, message: why) }
        /// Whether to write it: there's none (nil or empty), or it's to be replaced.
        func takes(_ old: String?, _ new: String, _ title: String) -> Bool {
            guard let old, !old.isEmpty else { return true }
            if old == new { return false }
            if !replace { exists.append(title) }
            return replace
        }
        for k in keys {
            let secret = k.secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !secret.isEmpty else { throw bad(NSLocalizedString("The key is empty.", comment: "keys panel")) }
            // One line, printable: it goes into a request header.
            if k.kind != "kubernetes", secret.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
                throw bad(NSLocalizedString("That doesn’t look like a key.", comment: "keys panel"))
            }
            switch k.kind {
            case "git":
                let host = try host(k.host)
                let i = p.gitHTTPSCredentials.firstIndex { TeleportReadiness.host($0.host) == host }
                guard takes(i.map { p.gitHTTPSCredentials[$0].token }, secret, Profile.forgeName(host)) else { continue }
                if let i {
                    p.gitHTTPSCredentials[i].token = secret
                    if let u = k.username, !u.isEmpty { p.gitHTTPSCredentials[i].username = u }
                } else { p.gitHTTPSCredentials.append(.init(host: host, username: k.username ?? "", token: secret)) }
            case "docker":
                let host = try host(k.host)
                guard let user = k.username, !user.isEmpty else { throw bad("username required") }
                let i = p.dockerRegistries.firstIndex { TeleportReadiness.host($0.host) == host && ($0.username == user || $0.username.isEmpty) }
                guard takes(i.map { p.dockerRegistries[$0].password }, secret, host) else { continue }
                if let i { p.dockerRegistries[i].username = user; p.dockerRegistries[i].password = secret }
                else { p.dockerRegistries.append(.init(host: host, username: user, password: secret)) }
            case "linear":
                if takes(p.linearToken, secret, p.keyTitle(.linear)) { p.linearToken = secret }
            case "digitalOcean":
                if takes(p.digitalOceanToken, secret, p.keyTitle(.digitalOcean)) { p.digitalOceanToken = secret }
            case "aws":
                guard let id = k.id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { throw bad("id required") }
                let old = p.awsCredentials
                guard takes(old.isUsable ? "\(old.accessKeyID)\n\(old.secretAccessKey)\n\(old.sessionToken)" : nil,
                            "\(id)\n\(secret)\n\(k.session ?? "")", p.keyTitle(.aws)) else { continue }
                p.awsCredentials = AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: k.session ?? "",
                                                  region: old.region, requireApproval: old.requireApproval)
            case "twilio":
                guard let id = k.id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { throw bad("id required") }
                let old = p.twilioCredential
                guard takes(old.isUsable ? "\(old.sid)\n\(old.secret)" : nil, "\(id)\n\(secret)", p.keyTitle(.twilio)) else { continue }
                p.twilioCredential.sid = id
                p.twilioCredential.secret = secret
            case "manual":
                let variable = (k.variable ?? "").trimmingCharacters(in: .whitespaces)
                guard EnvironmentVariable.isValidName(variable) else {
                    throw bad(NSLocalizedString("A variable’s name has only letters, digits and underscores.", comment: "keys panel"))
                }
                // Without one it would go out to any site.
                let hosts = try (k.hosts ?? []).map(host)
                guard !hosts.isEmpty else { throw bad(NSLocalizedString("Say which website the key is for.", comment: "keys panel")) }
                guard !p.environmentVariables.contains(where: { $0.name == variable }),
                      !p.httpDatabases.contains(where: { $0.envVars.contains(variable) }) else {
                    throw bad(String(format: NSLocalizedString("“%@” is already a variable of this workspace. Change it in All Settings.", comment: "keys panel"), variable))
                }
                let i = p.manualTokens.firstIndex { $0.envVarName == variable || $0.envVarAliases.contains(variable) }
                guard takes(i.map { p.manualTokens[$0].realValue }, secret, variable) else { continue }
                if let i {
                    p.manualTokens[i].realValue = secret
                    p.manualTokens[i].hostFilters = hosts
                } else {
                    let name = (k.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    p.manualTokens.append(.init(name: name.isEmpty ? variable : name, realValue: secret, envVarName: variable, hostFilters: hosts))
                }
            case "kubernetes":
                for c in try contexts(secret) {
                    let i = p.kubeconfigs.firstIndex { $0.name == c.name }
                    if let i, p.kubeconfigs[i].isUsable {
                        let old = p.kubeconfigs[i]
                        if old.serverURL == c.serverURL, old.auth == c.auth, old.caCertPEM == c.caCertPEM, old.namespace == c.namespace { continue }
                        guard replace else { exists.append(c.name); continue }
                        p.kubeconfigs[i].serverURL = c.serverURL
                        p.kubeconfigs[i].auth = c.auth
                        p.kubeconfigs[i].caCertPEM = c.caCertPEM
                        p.kubeconfigs[i].namespace = c.namespace
                    } else {
                        if let i { p.kubeconfigs.remove(at: i) }
                        p.kubeconfigs.append(c)
                    }
                }
            default: throw bad("unknown kind")
            }
        }
        guard exists.isEmpty else {
            throw Refusal(status: 409, message: NSLocalizedString("This workspace already has one with another value.", comment: "keys panel"), exists: exists)
        }
        return p.configuredCredentials().filter { !before.contains($0) }
    }

    /// A pasted kubeconfig may neither run a program on this host nor name
    /// one of its files: both are for the settings, where they're seen.
    private static func contexts(_ yaml: String) throws -> [KubeconfigEntry] {
        guard yaml.utf8.count <= 1 << 20 else { throw Refusal(status: 400, message: "too large") }
        let elsewhere = Refusal(status: 400, message: NSLocalizedString("This kubeconfig runs a program or points to files. Import it in All Settings.", comment: "keys panel"))
        let list: [KubeconfigEntry]
        do { list = try KubeconfigImport.parse(yaml, files: false) } catch KubeconfigImport.ImportError.namesFiles { throw elsewhere } catch { list = [] }
        guard !list.contains(where: { if case .execPlugin = $0.auth { return true } else { return false } }) else { throw elsewhere }
        let good = list.filter { $0.isUsable && !$0.auth.isBlank }
        guard !good.isEmpty else {
            throw Refusal(status: 400, message: NSLocalizedString("No cluster with a key in this kubeconfig.", comment: "keys panel"))
        }
        return good
    }

    /// A website as someone writes it, down to its name.
    static func host(_ raw: String?) throws -> String {
        var h = TeleportReadiness.host(raw ?? "")
        if let r = h.range(of: "://") { h = String(h[r.upperBound...]) }
        h = String(h.prefix { !"/?#".contains($0) })
        if let at = h.lastIndex(of: "@") { h = String(h[h.index(after: at)...]) }
        if h.hasPrefix("*.") { h.removeFirst(2) }
        if let colon = h.firstIndex(of: ":"), h[h.index(after: colon)...].allSatisfy(\.isNumber) { h = String(h[..<colon]) }
        let labels = h.split(separator: ".", omittingEmptySubsequences: false)
        let fine = labels.allSatisfy { l in
            !l.isEmpty && l.utf8.count <= 63 && l.first != "-" && l.last != "-"
                && l.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
        }
        // "com" would be every .com; one of the user's own is "localhost".
        guard fine, h.utf8.count <= 253, labels.count > 1 || h == "localhost" else {
            throw Refusal(status: 400, message: NSLocalizedString("That isn’t a website’s name, like api.example.com.", comment: "keys panel"))
        }
        return h
    }
}

extension Profile {
    static func forgeName(_ host: String) -> String {
        switch host {
        case "github.com": return "GitHub"
        case "gitlab.com": return "GitLab"
        case "bitbucket.org": return "Bitbucket"
        default: return host
        }
    }

    /// Short: the panel's row says the host under it.
    func keyTitle(_ ref: CredentialRef) -> String {
        switch ref {
        case .git(let id):
            guard let c = gitHTTPSCredentials.first(where: { $0.id == id }) else { return credentialTitle(ref) }
            let name = Self.forgeName(TeleportReadiness.host(c.host))
            return c.username.isEmpty || c.username == "x-access-token" ? name : name + " · " + c.username
        case .aws: return "AWS"
        case .digitalOcean: return "DigitalOcean"
        case .linear: return "Linear"
        case .twilio: return "Twilio"
        default: return credentialTitle(ref)
        }
    }

    /// The same key in two workspaces, for one offer.
    fileprivate func offerKey(_ ref: CredentialRef) -> String {
        "\(ref.editorType.rawValue) \(keyTitle(ref).lowercased()) \(credentialHosts(ref).map(TeleportReadiness.host).sorted())"
    }

    func credentialAsksFirst(_ ref: CredentialRef) -> Bool {
        switch ref {
        case .primaryToolKey: return apiKeyRequiresApproval
        case .additionalTool: return apiKeyRequiresApproval
        case .git(let id): return gitHTTPSCredentials.first { $0.id == id }?.requireApproval ?? false
        case .manual(let id): return manualTokens.first { $0.id == id }?.requireApproval ?? false
        case .docker(let id): return dockerRegistries.first { $0.id == id }?.requireApproval ?? false
        case .database(let id): return httpDatabases.first { $0.id == id }?.requireApproval ?? false
        case .kube(let id): return kubeconfigs.first { $0.id == id }?.requireApproval ?? false
        case .aws: return awsCredentials.requireApproval
        case .digitalOcean: return digitalOceanTokenRequiresApproval
        case .linear: return linearTokenRequiresApproval
        case .twilio: return twilioCredential.requireApproval
        case .managedSSHKey: return sshKeyRequiresApproval
        case .importedSSHKey(let id): return importedSSHKeys.first { $0.id == id }?.requireApproval ?? false
        }
    }

    /// `booted`'s VM lacks a key of this one that's only read at boot.
    func keysNeedRestart(booted: Profile) -> Bool {
        kubeconfigs != booted.kubeconfigs || awsCredentials != booted.awsCredentials
            || importedSSHKeys.map(\.id) != booted.importedSSHKeys.map(\.id) || sshPublicKey != booted.sshPublicKey
    }
}

extension ProfileEditHost {
    /// GET (`body` nil) and POST /profiles/{id}/keys. `up`: whether the VM is
    /// on, and the workspace as it was when it booted.
    @MainActor
    func sessionKeysRoute(_ key: String, body: [String: Any]?, others: [Profile],
                          up: (Profile.ID) -> (running: Bool, booted: Profile?)) -> (status: Int, body: [String: Any]) {
        guard let old = profileByNameOrID(key) else { return (404, ["ok": false, "error": "Profile not found"]) }
        func answer(_ p: Profile) -> [String: Any] {
            let u = up(p.id)
            return SessionKeysHost.state(p, others: others, running: u.running, restart: u.booted.map(p.keysNeedRestart(booted:)) ?? false)
        }
        guard let body else { return (200, answer(old)) }
        var new = old
        do {
            let added = try SessionKeysHost.apply(body, to: &new, others: others)
            if new != old {
                try persistEditedProfile(&new, editing: old, generateSSH: false, policySource: "keys")
                applyLiveEditToRunningSession(new)
            }
            var out = answer(profileByNameOrID(old.id.uuidString) ?? new)
            out["added"] = added.map(\.id)
            return (200, out)
        } catch let r as SessionKeysHost.Refusal {
            var out: [String: Any] = ["ok": false, "error": r.message]
            if !r.exists.isEmpty { out["exists"] = r.exists }
            return (r.status, out)
        } catch { return (500, ["ok": false, "error": error.localizedDescription]) }
    }
}
