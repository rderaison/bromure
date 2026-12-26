import Foundation
import Testing
@testable import bromure_ac

struct TeleportPlanTests {
    @Test func readyOnesOnlyBestFirst() {
        func at(_ running: Bool, _ busy: Int, _ ram: Int, issue: String? = nil, missing: Bool = false) -> TeleportPlan.Destination {
            .init(id: UUID(), name: "VM", memoryGB: ram, running: running, busy: busy, open: busy, issue: issue,
                  missing: missing ? [.init(id: "linear", title: "Linear", copies: true)] : [])
        }
        let busy = at(true, 2, 8), cold = at(false, 0, 8), warm = at(true, 0, 8)
        let list = [busy, cold, warm, at(true, 0, 32, issue: "no model"), at(true, 0, 32, missing: true)]
        #expect(TeleportPlan.ranked(list).map(\.id) == [warm.id, cold.id, busy.id])
        #expect(TeleportPlan.ranked([]).isEmpty)
    }
}

/// Opt in with two freshly booted, disposable "vm run --rm" guests.
/// Set BROMURE_TEST_TELEPORT_PAIR to their comma-separated names and
/// BROMURE_TEST_TELEPORT_SOCKET to the running app’s local control socket.
/// The checkouts are intentionally left for inspection until shutdown.
@MainActor
struct TeleportVMTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BROMURE_TEST_TELEPORT_PAIR"] != nil))
    func transferBetweenGuests() async throws {
        let env = ProcessInfo.processInfo.environment
        let pair = try #require(env["BROMURE_TEST_TELEPORT_PAIR"])
        let names = pair.split(separator: ",").map(String.init)
        try #require(names.count == 2 && names[0] != names[1] && names.allSatisfy { $0.hasPrefix("teleport-") })
        let source = UUID(), target = UUID()
        let socket = try #require(env["BROMURE_TEST_TELEPORT_SOCKET"])
        let client = ControlClient(socketPath: socket)
        func name(_ id: UUID) -> String { ControlClient.encodeSegment(id == source ? names[0] : names[1]) }
        let relay = TeleportRelay(exec: { id, command, timeout in
            let response = try client.request("POST", "/vms/\(name(id))/exec",
                                              body: ["command": command, "timeout": timeout], recvTimeoutSeconds: timeout + 5)
            guard response.status == 200, response.json["exitCode"] as? Int == 0,
                  let out = response.json["stdout"] as? String else {
                throw NSError(domain: "TeleportVMTests", code: response.status,
                              userInfo: [NSLocalizedDescriptionKey: response.json["stderr"] as? String ?? "Guest exec failed"])
            }
            return out
        }, file: { id, op in
            let response = try client.request("POST", "/vms/\(name(id))/file", body: op, recvTimeoutSeconds: 65)
            guard response.status == 200 else {
                throw NSError(domain: "TeleportVMTests", code: response.status,
                              userInfo: [NSLocalizedDescriptionKey: response.json["error"] as? String ?? "Guest file op failed"])
            }
            return response.json
        })
        let boot = "cat /proc/sys/kernel/random/boot_id"
        let first = try await relay.exec(source, boot, 10)
        let second = try await relay.exec(target, boot, 10)
        try #require(!first.isEmpty && !second.isEmpty && first != second)
        let cwd = "~/transfer-" + UUID().uuidString
        _ = try await relay.exec(source, """
            set -e
            mkdir \(cwd)
            cd \(cwd)
            git init -qb topic/transfer
            echo .env >.gitignore
            echo ignored >.env
            echo base >file
            git add .
            git -c user.name=Test -c user.email=test@example.org commit -qm initial
            git remote add origin https://example.invalid/test.git
            echo staged >file
            git add file
            echo unstaged >>file
            head -c 262144 /dev/urandom >binary
            ln -s file link
            """, 30)
        let inspect = """
            git rev-parse HEAD
            git branch --show-current
            git status --porcelain
            git show :file
            sha256sum file binary
            readlink link
            """
        let storage = "cd " + cwd + " && git count-objects -v && sha256sum .git/index"
        let before = try await relay.exec(source, "set -e; cd \(cwd); " + inspect, 10)
        let storageBefore = try await relay.exec(source, storage, 10)
        let listTemporary = "find /tmp -maxdepth 1 -type f -name 'teleport-*' | sort"
        let sourceFiles = try await relay.exec(source, listTemporary, 10)
        let targetFiles = try await relay.exec(target, listTemporary, 10)
        var updates = [Int]()
        let folder = try await relay.transfer(from: source, cwd: cwd, to: target,
                                              check: {}, progress: { updates.append($0) })
        #expect(updates.count > 1 && updates.last == 100)
        let sourceAfter = try await relay.exec(source, listTemporary, 10)
        let targetAfter = try await relay.exec(target, listTemporary, 10)
        #expect(sourceFiles == sourceAfter)
        #expect(targetFiles == targetAfter)
        let copy = try await relay.exec(target, "set -e; cd \(folder); test ! -e .env; test -z \"$(git remote)\"; " + inspect, 10)
        let storageAfter = try await relay.exec(source, storage, 10)
        #expect(storageAfter == storageBefore)
        let after = try await relay.exec(source, "set -e; cd \(cwd); test -f .env; " + inspect, 10)
        #expect(before == after)
        #expect(copy == before)
    }
}

@MainActor
struct TeleportReadinessTests {
    private func workspace(_ name: String = "source") -> Profile {
        Profile(name: name, tool: .claude, authMode: .token)
    }

    @Test func inheritedOmpWithoutSavedTool() {
        let p = workspace()
        var s = ModelSettings()
        s.providers = [ProviderCredential(provider: .openai, apiKey: "fixture")]
        s.agentTiers[.omp] = [.medium: ModelRef(source: .provider(.openai), modelID: "test-model")]
        #expect(!p.allToolSpecs.contains { $0.tool == .omp })
        #expect(TeleportReadiness.modelIssue(.omp, launch: p.overlaidWithGlobalModels(s), subscriptions: []) == nil)
        #expect(TeleportReadiness.modelIssue(.omp, launch: p.overlaidWithGlobalModels(ModelSettings()), subscriptions: []) != nil)
    }

    @Test func customAndLocalModels() {
        var p = Profile(name: "target", tool: .omp, authMode: .token)
        p.ompProvider = .custom
        p.ompBaseURL = "https://inference.example.test/v1"
        #expect(TeleportReadiness.modelIssue(.omp, launch: p, subscriptions: []) != nil)
        p.ompModel = "chosen"
        #expect(TeleportReadiness.modelIssue(.omp, launch: p, subscriptions: []) == nil)
        p.ompBaseURL = nil
        #expect(TeleportReadiness.modelIssue(.omp, launch: p, subscriptions: []) != nil)
        p.authMode = .local
        p.ompModel = nil
        #expect(TeleportReadiness.modelIssue(.omp, launch: p, subscriptions: []) != nil)
        p.activeModelID = "engine-model"
        #expect(TeleportReadiness.modelIssue(.omp, launch: p, subscriptions: []) == nil)
    }

    @Test func signInRequired() {
        let p = Profile(name: "target", tool: .claude, authMode: .subscription)
        #expect(TeleportReadiness.modelIssue(.claude, launch: p, subscriptions: []) != nil)
        #expect(TeleportReadiness.modelIssue(.claude, launch: p, subscriptions: [.anthropic]) == nil)
    }

    @Test func onlyRequestedGitCredentialIsAdded() throws {
        var a = workspace(), b = workspace("destination")
        let git = GitHTTPSCredential(host: "GitHub.com", username: "user", token: "fixture", requireApproval: true)
        a.gitHTTPSCredentials = [git, .init(host: "gitlab.com", token: "unrelated")]
        a.apiKey = "unrelated"
        let ref = CredentialRef.git(git.id)
        #expect(TeleportReadiness.suggested(in: a, hosts: ["github.com"]) == [ref])
        #expect(TeleportReadiness.suggested(in: a, hosts: ["github.com.invalid"]).isEmpty)
        #expect(b.teleportStatus(ref, from: a) == .missing)
        let added = b.addTeleportCredential(ref, from: a)
        #expect(added)
        let copy = try #require(b.gitHTTPSCredentials.first)
        #expect(copy.id != git.id && copy.requireApproval && copy.username == git.username && copy.token == git.token)
        #expect(b.apiKey == nil && b.gitHTTPSCredentials.count == 1)
        #expect(b.teleportStatus(ref, from: a) == .present)
        let duplicate = b.addTeleportCredential(ref, from: a)
        #expect(!duplicate)
        let agentKey = b.addTeleportCredential(.primaryToolKey, from: a)
        #expect(!agentKey)
        let sshKey = b.addTeleportCredential(.managedSSHKey, from: a)
        #expect(!sshKey)
    }

    @Test func existingAndPartialCredentialsAreNeverReplaced() {
        var a = workspace(), b = workspace("destination")
        let git = GitHTTPSCredential(token: "fixture")
        a.gitHTTPSCredentials = [git]
        b.gitHTTPSCredentials = [.init(host: "GITHUB.COM", token: "existing")]
        let existing = b.addTeleportCredential(.git(git.id), from: a)
        #expect(!existing)
        #expect(b.gitHTTPSCredentials.first?.token == "existing")
        b.gitHTTPSCredentials[0].token = ""
        #expect(b.teleportStatus(.git(git.id), from: a) == .conflict)
        let partial = b.addTeleportCredential(.git(git.id), from: a)
        #expect(!partial)
    }

    @Test func manualScopesAndAliases() throws {
        var a = workspace(), b = workspace("destination")
        let item = ManualToken(name: "sample", realValue: "fixture", envVarName: "SAMPLE_TOKEN",
                               hostFilters: ["example.test"], requireApproval: true, pathFilters: ["/v1/**"],
                               envVarAliases: ["SAMPLE_ALIAS"])
        a.manualTokens = [item]
        b.manualTokens = [.init(name: "different", realValue: "other", envVarName: "SAMPLE_ALIAS")]
        let collision = b.addTeleportCredential(.manual(item.id), from: a)
        #expect(!collision)
        b.manualTokens = []
        let added = b.addTeleportCredential(.manual(item.id), from: a)
        #expect(added)
        var copy = try #require(b.manualTokens.first)
        #expect(copy.id != item.id)
        copy.id = item.id
        #expect(copy == item)
    }
}

extension TeleportReadinessTests {
    @Test func hostCheckOnlyReturnsHTTPSHosts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("git's root " + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.currentDirectoryURL = dir
        process.arguments = ["-ec", """
            git init -q
            git remote add origin https://sample:dummy@GitHub.com/org/project
            git remote add backup git@forge.test:owner/project
            git remote set-url --push origin https://push.test/org/project
            \(TeleportReadiness.hostCommand(dir.path))
            """]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let result = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0)
        #expect(Set(result.split(separator: "\n")) == ["github.com", "push.test"])
    }

    @Test func persistedCopyUsesWorkspaceVault() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProfileStore(rootDir: dir)
        var a = workspace(), b = workspace("test destination")
        let git = GitHTTPSCredential(token: "fixture-" + UUID().uuidString, requireApproval: true)
        a.gitHTTPSCredentials = [git]
        let copied = b.addTeleportCredential(.git(git.id), from: a)
        #expect(copied)
        _ = try store.save(b)
        let root = store.profileDirectory(for: b)
        for file in ["profile.json", "secrets.enc"] {
            let data = try Data(contentsOf: root.appendingPathComponent(file))
            #expect(data.range(of: Data(git.token.utf8)) == nil)
        }
        let loaded = try #require(store.loadAll().first)
        #expect(loaded.gitHTTPSCredentials == b.gitHTTPSCredentials)
    }
}

/// Two workspaces that are folders here: what the guests would run runs in
/// the workspace's own folder.
@MainActor
private final class FolderHost: TeleportHost {
    let root = testTemp.appendingPathComponent("teleport-\(UUID().uuidString)")
    let store: ProfileStore
    let agentRoomStore = AgentRoomStore(mirror: true)
    var teleportSessions: AgentSessionEngine?
    var up: [UUID: Bool] = [:]
    var signedIn: Set<ModelProvider> = [.anthropic]
    var status: AgentStatus = .done
    var commands = 0
    var applied: [UUID] = []
    /// Seconds an install takes on top.
    var slow = 0

    init() { store = ProfileStore(rootDir: root.appendingPathComponent("profiles")) }

    var profiles: [Profile] { get { store.loadAll() } set {} }
    var terminalDefaults: TerminalAppDefaults { .fallback }
    var fakeTokenSalt: Data? { nil }
    func home(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString) }

    func guestExec(profileID: UUID, command: String, timeout: Int) async throws -> String {
        guard up[profileID] == true else { throw CocoaError(.fileReadUnknown) }
        commands += 1
        let home = home(profileID).path
        if slow > 0, command.contains(" install /tmp/") { try await Task.sleep(nanoseconds: UInt64(slow) * 1_000_000_000) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.environment = ["HOME": home, "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                         "GIT_CONFIG_GLOBAL": "/dev/null"]
        p.arguments = ["-c", command.replacingOccurrences(of: "/tmp/teleport-", with: home + "/teleport-")
            .replacingOccurrences(of: "/home/ubuntu", with: home).replacingOccurrences(of: "base64 -w0", with: "base64")]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return String(decoding: data, as: UTF8.self)
    }

    /// The one that is an attached Mac.
    var machine: UUID?
    func teleportMachine(_ id: UUID) -> TeleportMachine? { id == machine ? .init(name: "MacBook", connected: up[id] == true) : nil }
    func teleportUp(_ id: UUID) -> Bool? { id == machine ? nil : up[id] }
    func subscribedProviders(for profile: Profile) -> Set<ModelProvider> { signedIn }
    func tabAgentStatus(profileID: UUID, window: Int) -> AgentStatus? { status }
    func applyLiveEditToRunningSession(_ new: Profile) { applied.append(new.id) }

    func guestFileOp(profileID: UUID, op: [String: Any], timeout: Int) async throws -> [String: Any] {
        guard up[profileID] == true else { throw CocoaError(.fileReadUnknown) }
        let home = home(profileID).path
        let path = try #require(op["path"] as? String).replacingOccurrences(of: "/tmp/teleport-", with: home + "/teleport-")
            .replacingOccurrences(of: "/home/ubuntu", with: home)
        switch op["op"] as? String {
        case "remove": try FileManager.default.removeItem(atPath: path); return ["ok": true]
        case "read":
            let f = try FileHandle(forReadingFrom: URL(fileURLWithPath: path)); defer { try? f.close() }
            let offset = try #require(op["offset"] as? Int), length = try #require(op["length"] as? Int)
            try f.seek(toOffset: UInt64(offset))
            return ["data": (try f.read(upToCount: length) ?? Data()).base64EncodedString()]
        default:
            let f = try FileHandle(forWritingTo: URL(fileURLWithPath: path)); defer { try? f.close() }
            try f.seekToEnd()
            let text = try #require(op["data"] as? String)
            try f.write(contentsOf: try #require(Data(base64Encoded: text)))
            return ["ok": true]
        }
    }
    func fetchSessionTranscript(_ s: AgentSession) async -> String? { nil }
    func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool { false }
    func pushCodexAuth(profileID: UUID) async -> Bool { true }
    func pushClaudeStandIn(profileID: UUID) async -> Bool { true }
    func profile(for id: UUID) -> Profile? { profiles.first { $0.id == id } }
    func startProfile(_ id: UUID) { up[id] = true }
    func startProfileQuietly(_ id: UUID) { up[id] = true }
    func startProfileRemotely(_ id: UUID) { up[id] = true }
    func unattendedLaunchRefusal(_ id: UUID) -> String? { nil }
    func tabsModel(for id: UUID) -> TabsModel? { nil }
    func chatIsWorking(profileID: UUID, window: Int) -> Bool? { nil }
    func requestCloseTab(index: Int, profileID: UUID) {}
    func isAttachedMachine(_ id: UUID) -> Bool { id == machine }
    func sessionRecord(_ id: UUID) -> AgentSession? { teleportSessions?.store.session(id) }
    func attachedMachineExec(sessionID id: UUID, command: String, timeout: Int) async throws -> String? { nil }
    func codingTaskOwnsLiveTab(profileID: UUID, branch: String) -> Bool { false }
    func followSucceededSession(old: UUID, new: UUID) {}
    func typeOnMachine(profileID: UUID, target: PaneTarget, text: String) async -> RemoteTypeResult { .unsupported }
    func typeIntoPane(profileID: UUID, target: PaneTarget, text: String, timeout: Int) async -> String? { nil }
    func profileByNameOrID(_ key: String) -> Profile? { profiles.first { $0.id.uuidString == key || $0.name == key } }
    func sessionTokenPlan(for profile: Profile, salt: Data) -> SessionTokenPlan {
        profile.makeTokenPlan(salt: salt, claudeSubscriptionAvailable: false)
    }
    func makeSSHKey(in dir: URL) throws -> String { "" }
    func automationProfileDescribe(_ key: String) -> [String: Any]? { nil }
    func profilesDidChange(saved: Profile?, editing: Profile?) {}
    func fusionEffectiveProfile(_ profile: Profile) -> Profile { profile }
}

@MainActor
@Suite("Teleport for clients", .serialized)
struct TeleportEngineTests {
    private struct Setup { let host: FolderHost; let engine: TeleportEngine; let a: Profile; let b: Profile; let session: AgentSession }

    /// A session at a repository with a commit, a staged edit and a new file.
    private func setup() throws -> Setup {
        let host = FolderHost()
        var a = Profile(name: "API", tool: .claude, authMode: .subscription)
        a.gitHTTPSCredentials = [GitHTTPSCredential(username: "octocat", token: "fixture-secret")]
        let b = Profile(name: "Staging", tool: .claude, authMode: .subscription)
        for p in [a, b] {
            try host.store.save(p)
            try FileManager.default.createDirectory(at: host.home(p.id), withIntermediateDirectories: true)
            host.up[p.id] = true
        }
        let sessions = AgentSessionStore(fileURL: host.root.appendingPathComponent("sessions.json"))
        var s = AgentSession(profileID: a.id, tool: .claude, title: "Retries", cwd: "~/repo", windowIndex: 1)
        s.agentAlive = true
        sessions.upsert(s)
        host.teleportSessions = AgentSessionEngine(store: sessions, delegate: host)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/bin/sh")
        git.arguments = ["-ec", """
            mkdir "$0/repo"; cd "$0/repo"; git init -q -b main; echo one > a.txt; git add .
            git -c user.name=t -c user.email=t@example.test commit -qm first
            echo two >> a.txt; git add a.txt; echo new > b.txt
            git remote add origin https://octocat:pasted-secret@github.com/o/r
            git remote add fork git@github.com:me/r.git
            git remote add keyed 'https://example.test/r?token=pasted-secret'
            git remote add disk /srv/r.git
            git remote add runs 'ext::sh -c true'
            chmod 755 a.txt; git add a.txt
            """, host.home(a.id).path]
        try git.run(); git.waitUntilExit()
        try #require(git.terminationStatus == 0)
        return Setup(host: host, engine: TeleportEngine(host: host), a: a, b: b, session: s)
    }

    private func plan(_ x: Setup, _ body: [String: Any] = [:]) async throws -> TeleportPlan {
        let r = await x.engine.command(x.session.id, body.merging(["op": "plan"]) { a, _ in a }, remotely: true)
        return try #require(TeleportWire.read(TeleportPlan.self, r), "\(r)")
    }

    private func finish(_ x: Setup, _ body: [String: Any]) async throws -> TeleportStatus {
        let run = UUID()
        var r = await x.engine.command(x.session.id, body.merging(["op": "start", "run": run.uuidString]) { a, _ in a }, remotely: true)
        for _ in 0..<600 {
            let s = try #require(TeleportWire.read(TeleportStatus.self, r), "\(r)")
            if s.over { return s }
            try await Task.sleep(nanoseconds: 50_000_000)
            r = await x.engine.command(x.session.id, ["op": "status", "run": run.uuidString], remotely: true)
        }
        throw CocoaError(.userCancelled)
    }

    @Test("a client plans, copies a credential, and the branch lands with its edits")
    func whole() async throws {
        let x = try setup()
        defer { try? FileManager.default.removeItem(at: x.host.root) }
        let git = CredentialRef.git(x.a.gitHTTPSCredentials[0].id)
        var p = try await plan(x)
        #expect(p.checked && p.required == [git.id] && p.from == "API")
        let missing = try #require(p.destinations.first?.missing.first)
        #expect(p.destinations.map(\.id) == [x.b.id] && missing.copies && missing.title == "GitHub · octocat")
        // Nothing a client is sent holds the secret.
        #expect(!String(decoding: try JSONEncoder().encode(p), as: UTF8.self).contains("fixture-secret"))

        // Not under names the user never saw.
        var copy: [String: Any] = ["op": "copy", "to": x.b.id.uuidString, "item": git.id, "from": "API",
                                   "name": "Elsewhere", "title": missing.title]
        #expect(await x.engine.command(x.session.id, copy, remotely: true)["error"] != nil)
        #expect(x.host.profile(for: x.b.id)?.gitHTTPSCredentials.isEmpty == true)
        copy["name"] = "Staging"
        #expect(await x.engine.command(x.session.id, copy, remotely: true)["ok"] as? Bool == true)
        #expect(x.host.applied == [x.b.id])
        p = try await plan(x, ["required": p.required])
        #expect(p.destinations.first?.ready == true)

        let done = try await finish(x, ["to": x.b.id.uuidString, "required": p.required, "checked": true, "message": "Go on"])
        #expect(done.phase == .done, "\(done)")
        let new = try #require(done.session.flatMap { x.host.teleportSessions?.store.session($0) })
        #expect(new.profileID == x.b.id && new.title == "Retries · Teleport" && new.tool == .claude)
        let there = x.host.home(x.b.id).appendingPathComponent(String(new.cwd.dropFirst(2)))
        #expect(try String(contentsOf: there.appendingPathComponent("a.txt"), encoding: .utf8) == "one\ntwo\n")
        #expect(try String(contentsOf: there.appendingPathComponent("b.txt"), encoding: .utf8) == "new\n")
        // Its remotes come along, no secret and nothing that runs a command.
        let remotes = try await x.host.guestExec(profileID: x.b.id, command: "cd '\(there.path)' && git remote -v && ls -ld . a.txt b.txt", timeout: 5)
        #expect(remotes.contains("https://github.com/o/r (push)") && remotes.contains("git@github.com:me/r.git (fetch)"))
        #expect(!remotes.contains("pasted-secret") && !remotes.contains("ext::") && !remotes.contains("/srv/r.git"))
        // Files others may read, as in any checkout.
        #expect(remotes.components(separatedBy: "-rwxr-xr-x").count == 2 && remotes.contains("-rw-r--r--") && remotes.contains("drwxr-xr-x"), "\(remotes)")
        #expect(FileManager.default.fileExists(atPath: x.host.home(x.a.id).appendingPathComponent("repo/b.txt").path))
    }

    @Test("a sleeping source's needs are found once it's up, before anything is copied")
    func foundLate() async throws {
        let x = try setup()
        defer { try? FileManager.default.removeItem(at: x.host.root) }
        x.host.up[x.a.id] = false
        let p = try await plan(x)
        #expect(!p.checked && p.required.isEmpty)
        let r = try await finish(x, ["to": x.b.id.uuidString, "required": [String](), "checked": false])
        #expect(r.phase == .failed && r.required == [CredentialRef.git(x.a.gitHTTPSCredentials[0].id).id])
        #expect(try FileManager.default.contentsOfDirectory(atPath: x.host.home(x.b.id).path).isEmpty)
        // Knowing that, the user can still go without.
        #expect(try await finish(x, ["to": x.b.id.uuidString, "required": [String](), "checked": true]).phase == .done)
    }

    @Test("a busy agent, a destination that can't run it, and itself are turned away")
    func refused() async throws {
        let x = try setup()
        defer { try? FileManager.default.removeItem(at: x.host.root) }
        let to: [String: Any] = ["to": x.b.id.uuidString, "required": [String](), "checked": true]
        x.host.status = .working
        #expect(try await finish(x, to).phase == .failed)
        x.host.status = .done
        x.host.signedIn = []
        #expect(try await plan(x).destinations.first?.issue != nil)
        #expect(try await finish(x, to).phase == .failed)
        x.host.signedIn = [.anthropic]
        #expect(try await finish(x, to.merging(["to": x.a.id.uuidString]) { $1 }).phase == .failed)
        #expect(await x.engine.command(UUID(), ["op": "plan"], remotely: true)["error"] != nil)
        #expect(await x.engine.command(x.session.id, ["op": "status", "run": UUID().uuidString], remotely: true)["error"] as? String == "unknown run")
    }

    @Test("a start sent twice is one transfer")
    func once() async throws {
        let x = try setup()
        defer { try? FileManager.default.removeItem(at: x.host.root) }
        let body: [String: Any] = ["op": "start", "to": x.b.id.uuidString, "required": [String](), "checked": true, "run": UUID().uuidString]
        let a = await x.engine.command(x.session.id, body, remotely: true)
        let b = await x.engine.command(x.session.id, body, remotely: true)
        let c = await x.engine.command(x.session.id, body.merging(["run": UUID().uuidString]) { $1 }, remotely: true)
        #expect(a["run"] as? String == b["run"] as? String && a["run"] as? String == c["run"] as? String)
        #expect(x.engine.runs.count == 1)
        // The window opened again shows it.
        #expect(try await plan(x).going?.run.uuidString == a["run"] as? String)
    }

    // MARK: Attached machines, and other servers

    /// What a session left behind: only its own files.
    private func leftovers(_ h: FolderHost, _ id: UUID) -> [String] {
        var isDir: ObjCBool = false
        return ["", ".bromure"].flatMap { dir in
            ((try? FileManager.default.contentsOfDirectory(atPath: h.home(id).appendingPathComponent(dir).path)) ?? [])
                .filter { $0.hasPrefix("teleport-") }
                .filter { FileManager.default.fileExists(atPath: h.home(id).appendingPathComponent(dir).appendingPathComponent($0).path, isDirectory: &isDir) && !isDir.boolValue }
        }
    }

    @Test("a session on an attached Mac is a source, never a destination, and nothing of it is copied but its files")
    func fromAMachine() async throws {
        let x = try setup()
        defer { try? FileManager.default.removeItem(at: x.host.root) }
        x.host.machine = x.a.id
        let p = try await plan(x)
        #expect(p.checked && p.from == "MacBook" && p.required.count == 2, "\(p)")
        #expect(p.destinations.map(\.id) == [x.b.id])
        #expect(p.destinations.first?.missing.allSatisfy { !$0.copies && $0.none == true } == true)
        #expect(!String(decoding: try JSONEncoder().encode(p), as: UTF8.self).contains("secret"))
        let item = try #require(p.required.first)
        #expect(await x.engine.command(x.session.id, ["op": "copy", "to": x.b.id.uuidString, "item": item, "from": "MacBook", "name": "Staging",
                                                      "title": "GitHub"], remotely: true)["error"] != nil)
        #expect(try await finish(x, ["to": x.b.id.uuidString, "required": p.required, "checked": true]).phase == .failed)

        let done = try await finish(x, ["to": x.b.id.uuidString, "required": [String](), "checked": true])
        #expect(done.phase == .done, "\(done)")
        let new = try #require(done.session.flatMap { x.host.teleportSessions?.store.session($0) })
        let there = x.host.home(x.b.id).appendingPathComponent(String(new.cwd.dropFirst(2)))
        #expect(try String(contentsOf: there.appendingPathComponent("a.txt"), encoding: .utf8) == "one\ntwo\n")
        #expect(try String(contentsOf: there.appendingPathComponent("b.txt"), encoding: .utf8) == "new\n")
        #expect(leftovers(x.host, x.a.id).isEmpty && leftovers(x.host, x.b.id).isEmpty)
        x.host.up[x.a.id] = false
        #expect(await x.engine.command(x.session.id, ["op": "plan"], remotely: true)["error"] != nil, "it isn't connected")
    }

    /// A link to `engine`: what goes over it is JSON, and `lose` says which
    /// asks get done with their answer lost.
    private func link(_ engine: TeleportEngine, _ id: UUID? = nil, asked: @escaping (String) -> Void = { _ in },
                      lose: @escaping (String) -> Bool = { _ in false }) -> (UUID, [String: Any]) async -> [String: Any]? {
        { run, body in
            func wire(_ v: [String: Any]) -> [String: Any] {
                (try? JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: v))) as? [String: Any] ?? [:]
            }
            let op = body["op"] as? String ?? ""
            asked(op)
            let r = wire(await engine.command(id ?? run, wire(body), remotely: true))
            return lose(op) ? nil : r
        }
    }

    private func over(_ c: TeleportCrossing) async throws -> TeleportStatus {
        for _ in 0..<600 where !c.status.over { try await Task.sleep(nanoseconds: 50_000_000) }
        return c.status
    }

    @Test("a session crosses to another server, every answer lost once on the way", arguments: [false, true])
    func across(machine: Bool) async throws {
        let x = try setup(), y = try setup()
        defer { for z in [x, y] { try? FileManager.default.removeItem(at: z.host.root) } }
        if machine { x.host.machine = x.a.id }
        // More than one block.
        let big = Data((0..<2_500_000).map { _ in UInt8.random(in: 0...255) })
        try big.write(to: x.host.home(x.a.id).appendingPathComponent("repo/big"))
        let p = try await plan(x)
        let needs = p.options.filter { p.required.contains($0.id) }
        #expect(!needs.isEmpty && needs.allSatisfy { $0.need != nil })
        #expect(!String(decoding: try JSONEncoder().encode(needs), as: UTF8.self).contains("secret"))

        // Its own workspaces there: one has the credential, one doesn't; none is copied.
        let list = await y.engine.command(UUID(), ["op": "destinations", "tool": "claude", "needs": needs.map(TeleportWire.json)], remotely: true)
        let found = try #require(TeleportWire.read([TeleportPlan.Destination].self, list["destinations"]), "\(list)")
        #expect(Set(found.map(\.id)) == [y.a.id, y.b.id])
        let bare = try #require(found.first { $0.id == y.b.id })
        #expect(!bare.ready && bare.missing.allSatisfy { !$0.copies })
        if !machine { #expect(found.first { $0.id == y.a.id }?.ready == true) }

        var lost = Set<String>(), puts = 0
        let once: (String) -> Bool = { $0 != "drop" && lost.insert($0).inserted }
        let there = link(y.engine, asked: { if $0 == "put" { puts += 1 } }, lose: { once("there " + $0) })
        let here = link(x.engine, x.session.id, lose: { once("here " + $0) })
        let to = machine ? bare : try #require(found.first { $0.id == y.a.id })
        let server = UUID(), mine = x.session.id
        let c = TeleportCrossing.start(x.session.id, from: { await here(x.session.id, $0) },
                                       to: TeleportServer(id: server, name: "Other", request: there, open: { _ in }, settings: { _, _ in }),
                                       to, tool: "claude", needs: machine ? [] : needs, required: machine ? [] : p.required, checked: true,
                                       title: "Retries", message: "Go on", patience: 20)
        // Both ends are kept awake meanwhile (a cloud environment).
        #expect(TeleportCrossing.involves(server) { _ in false } && TeleportCrossing.involves(UUID()) { $0 == mine })
        #expect(!TeleportCrossing.involves(UUID()) { _ in false })
        let done = try await over(c)
        #expect(done.phase == .done, "\(done)")
        #expect(!TeleportCrossing.involves(server) { $0 == mine })
        #expect(puts >= 4 && lost.count >= 6, "\(puts) \(lost)")
        let new = try #require(done.session.flatMap { y.host.teleportSessions?.store.session($0) })
        #expect(new.profileID == to.id && new.title == "Retries · Teleport")
        #expect(y.host.teleportSessions?.store.sessions.filter { $0.title == new.title }.count == 1)
        let folder = y.host.home(to.id).appendingPathComponent(String(new.cwd.dropFirst(2)))
        #expect(try Data(contentsOf: folder.appendingPathComponent("big")) == big)
        #expect(try String(contentsOf: folder.appendingPathComponent("a.txt"), encoding: .utf8) == "one\ntwo\n")
        for (h, id) in [(x.host, x.a.id), (y.host, to.id)] { #expect(leftovers(h, id).isEmpty) }
        TeleportCrossing.forget(x.session.id)
    }

    @Test("a crossing that can't be made says why, and leaves nothing on either side")
    func notAcross() async throws {
        let x = try setup(), y = try setup()
        defer { for z in [x, y] { try? FileManager.default.removeItem(at: z.host.root) } }
        let p = try await plan(x)
        let needs = p.options.filter { p.required.contains($0.id) }
        func cross(_ to: UUID, there: ((UUID, [String: Any]) async -> [String: Any]?)? = nil) async throws -> TeleportStatus {
            let here = link(x.engine, x.session.id)
            let d = TeleportPlan.Destination(id: to, name: "There", memoryGB: 2, running: true, busy: 0, open: 0, issue: nil, missing: [])
            let c = TeleportCrossing.start(x.session.id, from: { await here(x.session.id, $0) },
                                           to: TeleportServer(id: UUID(), name: "Other", request: there ?? link(y.engine), open: { _ in }, settings: { _, _ in }),
                                           d, tool: "claude", needs: needs, required: p.required, checked: true, title: "T", message: "", patience: 1)
            defer { TeleportCrossing.forget(x.session.id) }
            let s = try await over(c)
            #expect(s.phase == .failed && s.why?.isEmpty == false && s.session == nil, "\(s)")
            return s
        }
        #expect(try await cross(y.b.id).why?.contains("GitHub") == true, "it lacks the credential")
        _ = try await cross(UUID())
        x.host.status = .working
        _ = try await cross(y.a.id)
        x.host.status = .done
        // The link goes down for good partway.
        let up = link(y.engine)
        _ = try await cross(y.a.id, there: { $1["op"] as? String == "put" ? nil : await up($0, $1) })
        // A package that isn't what was sent.
        _ = try await cross(y.a.id, there: { run, body in
            var body = body
            if body["op"] as? String == "install" { body["sha256"] = String(repeating: "0", count: 64) }
            return await up(run, body)
        })
        // An older server doesn't know these.
        _ = try await cross(y.a.id, there: { _, _ in ["error": "unknown op"] })
        try await Task.sleep(nanoseconds: 300_000_000)
        for (h, id) in [(x.host, x.a.id), (y.host, y.a.id), (y.host, y.b.id)] { #expect(leftovers(h, id).isEmpty) }
        #expect(y.host.teleportSessions?.store.sessions.count == 1 && y.engine.runs.allSatisfy(\.over))
    }

    @Test("given up while it's being installed: no session, one it's told of, or a warning; never a silent second one")
    func givenUp() async throws {
        let x = try setup(), y = try setup()
        defer { for z in [x, y] { try? FileManager.default.removeItem(at: z.host.root) } }
        let up = link(y.engine), here = link(x.engine, x.session.id)
        func cross(_ there: @escaping (UUID, [String: Any]) async -> [String: Any]?) async throws -> TeleportStatus {
            let d = TeleportPlan.Destination(id: y.b.id, name: "There", memoryGB: 2, running: true, busy: 0, open: 0, issue: nil, missing: [])
            let c = TeleportCrossing.start(x.session.id, from: { await here(x.session.id, $0) },
                                           to: TeleportServer(id: UUID(), name: "Other", request: there, open: { _ in }, settings: { _, _ in }),
                                           d, tool: "claude", needs: [], required: [], checked: true, title: "T", message: "", patience: 1)
            defer { TeleportCrossing.forget(x.session.id) }
            return try await over(c)
        }
        func sessions() -> Int { (y.host.teleportSessions?.store.sessions.count ?? 0) - 1 }
        func folders() -> Int {
            ((try? FileManager.default.contentsOfDirectory(atPath: y.host.home(y.b.id).path)) ?? []).filter { $0.hasPrefix("teleport-") }.count
        }
        // The link drops as the install begins, and is back for the last word,
        // while it's still going on there.
        y.host.slow = 3
        var gone = false
        var s = try await cross { run, body in
            let op = body["op"] as? String
            if op == "install" { _ = await up(run, body); gone = true; return nil }
            return gone && op != "drop" ? nil : await up(run, body)
        }
        #expect(s.phase == .failed, "\(s)")
        for _ in 0..<200 where !y.engine.runs.allSatisfy(\.over) { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(y.engine.runs.allSatisfy(\.over) && sessions() == 0 && folders() == 0)
        // It got done meanwhile: that's how it went.
        y.host.slow = 0; gone = false
        s = try await cross { run, body in
            let op = body["op"] as? String
            if op == "install" { _ = await up(run, body); gone = true; return nil }
            return gone && op != "drop" ? nil : await up(run, body)
        }
        #expect(s.phase == .done && s.session != nil && sessions() == 1, "\(s)")
        // Not a word: it says so.
        gone = false
        s = try await cross { run, body in
            if gone { return nil }
            if body["op"] as? String == "install" { gone = true }
            return gone ? nil : await up(run, body)
        }
        #expect(s.phase == .failed && s.why?.contains("Other") == true, "\(s)")
    }

    @Test("what a server is handed is checked: order, size, sums, and who it's for")
    func handed() async throws {
        let y = try setup()
        defer { try? FileManager.default.removeItem(at: y.host.root) }
        let run = UUID()
        func ask(_ b: [String: Any]) async -> [String: Any] {
            await y.engine.command(UUID(), b.merging(["run": run.uuidString]) { a, _ in a }, remotely: true)
        }
        #expect(await ask(["op": "arrive", "to": y.b.id.uuidString, "tool": "nope", "needs": [Any]()])["error"] != nil)
        #expect(await ask(["op": "put", "offset": 0, "data": "QQ=="])["error"] as? String == "unknown run")
        #expect(await ask(["op": "arrive", "to": y.b.id.uuidString, "tool": "claude", "needs": [Any]()])["error"] == nil)
        for _ in 0..<100 where TeleportWire.read(TeleportStatus.self, await ask(["op": "status"]))?.phase != .copying {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(await ask(["op": "put", "offset": 5, "data": "QQ=="])["received"] as? Int == 0)
        #expect(await ask(["op": "put", "offset": 0, "data": "not base64!"])["error"] != nil)
        #expect(await ask(["op": "put", "offset": 0, "data": Data(count: TeleportRelay.block + 1).base64EncodedString()])["error"] != nil)
        #expect(await ask(["op": "put", "offset": 0, "data": "QQ=="])["received"] as? Int == 1)
        #expect(await ask(["op": "install", "sha256": "$(id)"])["error"] != nil)
        #expect(await ask(["op": "drop"])["ok"] as? Bool == true)
        #expect(TeleportWire.read(TeleportStatus.self, await ask(["op": "status"]))?.phase == .failed)
        #expect(leftovers(y.host, y.b.id).isEmpty)
    }
}
