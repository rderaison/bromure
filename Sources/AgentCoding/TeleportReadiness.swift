#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Inspect the launch profile, including inherited Models and workspace overrides.
/// Installation and permission to use a provider are different questions.
enum TeleportReadiness {
    static func chooseModel(_ agent: String) -> String {
        String(format: NSLocalizedString("Choose a model for %@", comment: "teleport: agent"), agent)
    }

    static func modelIssue(_ tool: Profile.Tool, launch: Profile, subscriptions: Set<ModelProvider>) -> String? {
        let missing = chooseModel(tool.displayName)
        guard let spec = launch.allToolSpecs.first(where: { $0.tool == tool }) else { return missing }
        if tool.switchesProvider && !launch.hasModel(for: spec) {
            guard tool == .omp, spec.authMode != .local,
                  spec.resolvedOmpModel(localFallback: nil) != nil else { return missing }
        }
        let provider = Profile.nativeProvider(tool: tool, ompProvider: spec.ompProvider)
        switch spec.authMode {
        case .local:
            guard !(spec.localModelID ?? launch.activeModelID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return missing }
            if launch.usesBedrockRoute && ModelSettings.isRedactedSecret(launch.localEngineAPIKey)
                && !launch.awsCredentials.isUsable { return NSLocalizedString("Configure AWS for Bedrock", comment: "teleport") }
        case .subscription:
            if tool == .omp { return String(format: NSLocalizedString("Configure a model provider for %@", comment: "teleport: agent"), tool.displayName) }
            guard subscriptions.contains(tool == .hermes ? .nous : provider) else { return String(format: NSLocalizedString("Sign in for %@", comment: "teleport: agent"), tool.displayName) }
        case .token:
            if tool.switchesProvider && spec.effectiveOmpProvider.needsBaseURL {
                guard let base = spec.ompBaseURL, let url = URL(string: base),
                      ["https", "http"].contains(url.scheme), url.host != nil else { return String(format: NSLocalizedString("Set a model server for %@", comment: "teleport: agent"), tool.displayName) }
            } else if ModelSettings.isRedactedSecret(spec.apiKey) {
                return String(format: NSLocalizedString("Configure a model provider for %@", comment: "teleport: agent"), tool.displayName)
            }
        case .bedrock:
            if ModelSettings.isRedactedSecret(spec.apiKey) && !launch.awsCredentials.isUsable {
                return NSLocalizedString("Configure AWS for Bedrock", comment: "teleport")
            }
        }
        return nil
    }

    static func host(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func gitHost(_ raw: String?) -> String? {
        guard let raw, let url = URL(string: raw), url.scheme?.lowercased() == "https",
              let name = url.host else { return nil }
        return host(name)
    }

    // Only the hostnames leave the source VM. Never send a remote URL (which
    // can contain credentials), invoke a credential helper or contact a forge.
    static func hostCommand(_ cwd: String) -> String {
        let script = #"""
        import subprocess, sys, urllib.parse
        result = subprocess.run(["git","config","--local","--null","--get-regexp",r"^remote\..*\.(url|pushurl)$"],
                                cwd=sys.argv[1], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if result.returncode not in (0,1): sys.exit(1)
        for entry in result.stdout.split(b"\0"):
            try:
                url = urllib.parse.urlsplit(entry.partition(b"\n")[2].decode())
                if url.scheme == "https" and url.hostname: print(url.hostname)
            except ValueError: pass
        """#
        return "python3 -c " + BranchMergeCommands.q(script) + " " + BranchMergeCommands.q(SessionHome.guestPath(cwd))
    }

    /// `hostCommand` for an attached Mac or PC, which may have no Python.
    static func machineHostCommand(_ cwd: String) -> String {
        "cd " + BranchMergeCommands.q(SessionHome.guestPath(cwd)) + " && git rev-parse --git-dir >/dev/null && "
            + #"{ git config --local --get-regexp '^remote\..*\.(url|pushurl)$' || true; } "#
            + #"| sed -nE 's#^[^ ]+ https://([^/@]*@)?([A-Za-z0-9.-]+)(:[0-9]+)?(/.*)?$#\2#p'"#
    }

    /// An attached machine as a source. Its own credentials are its own (its
    /// keychain, its sign-ins): what a workspace needs in their place is one
    /// for each host its repository is on.
    static func machine(named name: String, hosts: Set<String>) -> Profile {
        var p = Profile(name: name, tool: .claude, authMode: .token)
        p.gitHTTPSCredentials = hosts.sorted().map {
            GitHTTPSCredential(id: stableID($0), host: $0, username: "", token: TeleportNeed.placeholder)
        }
        return p
    }

    /// The same id for the same host each time it's asked.
    private static func stableID(_ host: String) -> UUID {
        let b = Array(SHA256.hash(data: Data(host.utf8)))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    static func suggested(in source: Profile, hosts: Set<String>) -> Set<CredentialRef> {
        var result = Set<CredentialRef>()
        for item in source.gitHTTPSCredentials where item.isUsable && hosts.contains(host(item.host)) {
            result.insert(.git(item.id))
        }
        return result
    }
}

extension Profile {
    /// Only transferable, host-managed entries. Never offer interactive logins,
    /// private keys, executable kube configs or an agent's provider secrets.
    var teleportOptions: [CredentialRef] {
        configuredCredentials().filter {
            switch $0 {
            case .git, .docker, .manual, .linear, .digitalOcean, .twilio, .database: return true
            case .aws: return awsCredentials.authMode == .staticKeys
            default: return false
            }
        }
    }

    func teleportTitle(_ ref: CredentialRef) -> String {
        if case .git(let id) = ref, let git = gitHTTPSCredentials.first(where: { $0.id == id }) {
            let name = TeleportReadiness.host(git.host) == "github.com" ? "GitHub" : git.host
            return git.username.isEmpty ? name : name + " · " + git.username
        }
        return credentialTitle(ref)
    }

    enum AccessStatus { case present, missing, conflict }
    func teleportStatus(_ ref: CredentialRef, from source: Profile) -> AccessStatus {
        let host = TeleportReadiness.host
        switch ref {
        case .git(let id):
            guard let item = source.gitHTTPSCredentials.first(where: { $0.id == id && $0.isUsable }) else { return .conflict }
            let same = gitHTTPSCredentials.filter { host($0.host) == host(item.host) }
            if same.contains(where: { $0.isUsable }) { return .present }
            return same.isEmpty ? .missing : .conflict
        case .docker(let id):
            guard let item = source.dockerRegistries.first(where: { $0.id == id && $0.isUsable }) else { return .conflict }
            let same = dockerRegistries.filter { host($0.host) == host(item.host) }
            if same.contains(where: { $0.isUsable }) { return .present }
            return same.isEmpty ? .missing : .conflict
        case .manual(let id):
            guard let item = source.manualTokens.first(where: { $0.id == id && $0.isUsable }) else { return .conflict }
            func names(_ t: ManualToken) -> Set<String> { Set(([t.envVarName] + t.envVarAliases).filter { !$0.isEmpty }) }
            let requested = names(item)
            if environmentVariables.contains(where: { requested.contains($0.name) }) ||
                httpDatabases.contains(where: { !requested.isDisjoint(with: $0.envVars) }) { return .conflict }
            for t in manualTokens where !names(t).isDisjoint(with: names(item)) || (names(item).isEmpty && item.name == t.name) {
                if t.isUsable && names(item).isSubset(of: names(t)) && Set(item.hostFilters.map(host)) == Set(t.hostFilters.map(host))
                    && Set(item.pathFilters) == Set(t.pathFilters) { return .present }
                return .conflict
            }
            return .missing
        case .database(let id):
            guard let db = source.httpDatabases.first(where: { $0.id == id && $0.isUsable }) else { return .conflict }
            let env = Set(db.envVars.filter { !$0.isEmpty })
            if environmentVariables.contains(where: { env.contains($0.name) }) ||
                manualTokens.contains(where: { !env.isDisjoint(with: [$0.envVarName] + $0.envVarAliases) }) { return .conflict }
            for d in httpDatabases where d.name == db.name || host(d.host) == host(db.host) || !env.isDisjoint(with: d.envVars) {
                return d.isUsable && d.name == db.name && host(d.host) == host(db.host) &&
                    d.port == db.port && d.engine == db.engine && env.isSubset(of: d.envVars) ? .present : .conflict
            }
            return .missing
        case .aws:
            if awsCredentials.isUsable { return .present }
            return awsCredentials == AWSCredentials() ? .missing : .conflict
        case .twilio:
            if twilioCredential.isUsable { return .present }
            return twilioCredential == TwilioCredential() ? .missing : .conflict
        case .linear, .digitalOcean:
            return configuredCredentials().contains(ref) ? .present : .missing
        default: return .conflict
        }
    }

    /// Called only by the explicit Copy button. Give each copy its own identity
    /// so it can't inherit consent decisions from another workspace.
    mutating func addTeleportCredential(_ ref: CredentialRef, from source: Profile) -> Bool {
        guard id != source.id, source.teleportOptions.contains(ref),
              teleportStatus(ref, from: source) == .missing else { return false }
        switch ref {
        case .git(let id):
            guard var item = source.gitHTTPSCredentials.first(where: { $0.id == id }) else { return false }
            item.id = UUID()
            gitHTTPSCredentials.append(item)
        case .docker(let id):
            guard var item = source.dockerRegistries.first(where: { $0.id == id }) else { return false }
            item.id = UUID()
            dockerRegistries.append(item)
        case .manual(let id):
            guard var item = source.manualTokens.first(where: { $0.id == id }) else { return false }
            item.id = UUID()
            manualTokens.append(item)
        case .database(let id):
            guard var item = source.httpDatabases.first(where: { $0.id == id }) else { return false }
            item.id = UUID()
            httpDatabases.append(item)
        case .linear:
            linearToken = source.linearToken
            linearTokenRequiresApproval = linearTokenRequiresApproval || source.linearTokenRequiresApproval
        case .digitalOcean:
            digitalOceanToken = source.digitalOceanToken
            digitalOceanTokenRequiresApproval = digitalOceanTokenRequiresApproval || source.digitalOceanTokenRequiresApproval
        case .twilio: twilioCredential = source.twilioCredential
        case .aws: awsCredentials = source.awsCredentials
        default: return false
        }
        return true
    }
}

extension TeleportNeed {
    /// Where a secret would be: only that there is one matters.
    static let placeholder = "-"

    init?(_ ref: CredentialRef, in p: Profile) {
        switch ref {
        case .git(let id):
            guard let c = p.gitHTTPSCredentials.first(where: { $0.id == id }) else { return nil }
            self.init(kind: .git, host: c.host)
        case .docker(let id):
            guard let c = p.dockerRegistries.first(where: { $0.id == id }) else { return nil }
            self.init(kind: .docker, host: c.host)
        case .manual(let id):
            guard let c = p.manualTokens.first(where: { $0.id == id }) else { return nil }
            self.init(kind: .manual, name: c.name, variables: ([c.envVarName] + c.envVarAliases).filter { !$0.isEmpty },
                      hosts: c.hostFilters, paths: c.pathFilters)
        case .database(let id):
            guard let c = p.httpDatabases.first(where: { $0.id == id }) else { return nil }
            self.init(kind: .database, host: c.host, name: c.name, variables: c.envVars, engine: c.engine.rawValue, port: c.port)
        case .aws: self.init(kind: .aws)
        case .twilio: self.init(kind: .twilio)
        case .linear: self.init(kind: .linear)
        case .digitalOcean: self.init(kind: .digitalOcean)
        default: return nil
        }
    }

    /// Stand it in for the other server's workspace, which this one is
    /// compared with (`teleportStatus`).
    func add(to p: inout Profile) -> CredentialRef? {
        let id = UUID(), some = Self.placeholder
        switch kind {
        case .git:
            p.gitHTTPSCredentials.append(.init(id: id, host: host ?? "", username: "", token: some))
            return .git(id)
        case .docker:
            p.dockerRegistries.append(.init(id: id, host: host ?? "", username: some, password: some))
            return .docker(id)
        case .manual:
            let names = variables ?? []
            p.manualTokens.append(.init(id: id, name: name ?? "", realValue: some, envVarName: names.first ?? "",
                                        hostFilters: hosts ?? [], pathFilters: paths ?? [],
                                        envVarAliases: Array(names.dropFirst())))
            return .manual(id)
        case .database:
            guard let engine = engine.flatMap(HTTPDatabaseEndpoint.Engine.init(rawValue:)) else { return nil }
            p.httpDatabases.append(.init(id: id, name: name ?? "", engine: engine, host: host ?? "", username: some,
                                         secret: some, envVars: variables ?? [], port: port))
            return .database(id)
        case .aws:
            p.awsCredentials = .init(accessKeyID: some, secretAccessKey: some)
            return .aws
        case .twilio:
            p.twilioCredential = .init(sid: some, secret: some)
            return .twilio
        case .linear:
            p.linearToken = some
            return .linear
        case .digitalOcean:
            p.digitalOceanToken = some
            return .digitalOcean
        }
    }
}
