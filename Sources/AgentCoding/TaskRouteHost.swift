#if os(macOS) || BROMURE_LINUX
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Where the repair proxy sends a task's requests: known by the key the
/// task's agent was started with, so the workspace's other agents keep their
/// own route.
struct TaskRouteTarget: Equatable, Sendable {
    /// nil: the on-device engine.
    var engine: ExternalEngine.Config?
    /// The only model the key gets.
    var model: String
    /// Whose key it is; its requests are its budget's when they cost money.
    var task: UUID? = nil
    var paid = false
    var spendKey: String? { paid ? task.map(CodingTask.spendKey) : nil }
}

extension TaskRoute {
    /// What names it in an agent's own settings.
    var id: String { Self.digest(text) }

    /// What a task's key says of it: the proxy knows the task by it too,
    /// whatever its agent tells of its conversation.
    func id(for task: UUID) -> String { Self.digest(text + "\n" + task.uuidString) }

    private static func digest(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Where it leads with these settings; nil: that source isn't set up.
    func target(_ s: ModelSettings, profileID: UUID, awsRegion: String = "", task: UUID? = nil) -> TaskRouteTarget? {
        guard var t = source(s, profileID: profileID, awsRegion: awsRegion) else { return nil }
        t.task = task
        t.paid = !isFree
        return t
    }

    private func source(_ s: ModelSettings, profileID: UUID, awsRegion: String) -> TaskRouteTarget? {
        func key(_ k: String?) -> String? {
            let k = (k ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return k.isEmpty || ModelSettings.isRedactedSecret(k) ? nil : k
        }
        switch place {
        case Self.server:
            guard let ls = s.localServer, let base = Profile.normalizedEngineBase(ls.baseURL) else { return nil }
            return TaskRouteTarget(engine: .init(base: base, apiKey: key(ls.apiKey)), model: model)
        case Self.device:
            #if os(macOS)
            guard CatalogStore.shared.isInstalled(repo: model) else { return nil }
            return TaskRouteTarget(engine: nil, model: model)
            #else
            return nil
            #endif
        default:
            guard let p = ModelProvider(rawValue: place), let cred = s.credential(p), cred.isUsable else { return nil }
            if p == .bedrock {
                let region = Bedrock.region(credential: cred, workspaceRegion: awsRegion)
                guard let base = URL(string: Bedrock.openAIBase(region: region)) else { return nil }
                var c = ExternalEngine.Config(base: base, apiKey: key(cred.apiKey))
                if c.apiKey == nil { c.auth = .sigV4(profileID: profileID, region: region) }
                return TaskRouteTarget(engine: c, model: model)
            }
            // A subscription powers its own agent only.
            guard let base = p.openAICompatibleBase.flatMap(URL.init(string:)), let k = key(cred.apiKey) else { return nil }
            return TaskRouteTarget(engine: .init(base: base, apiKey: k), model: model)
        }
    }

    /// The sources a workspace with these settings has, and their models.
    static func groups(_ s: ModelSettings) -> [TaskModelGroup] {
        let picked = Array(s.tiers.values) + s.agentTiers.values.flatMap { Array($0.values) }
        func models(_ known: [String], _ source: ModelRef.Source) -> [String] {
            var seen = Set<String>()
            return (picked.filter { $0.source == source }.map(\.modelID) + known)
                .filter { TaskRoute.isName($0) && seen.insert($0).inserted }.prefix(60).map { $0 }
        }
        var out: [TaskModelGroup] = []
        if let ls = s.localServer, let base = Profile.normalizedEngineBase(ls.baseURL) {
            let key = ModelSettings.isRedactedSecret(ls.apiKey) ? nil : ls.apiKey
            out.append(.init(place: server, name: NSLocalizedString("Custom server", comment: "task model source"),
                             models: models(ServedModels.shared.models(base, apiKey: key), .localServer)))
        }
        #if os(macOS)
        let installed = CatalogStore.shared.effective().models.map(\.repo).filter { CatalogStore.shared.isInstalled(repo: $0) }
        if !installed.isEmpty {
            out.append(.init(place: device, name: NSLocalizedString("On-device", comment: "task model source"),
                             models: installed.filter(TaskRoute.isName)))
        }
        #endif
        for p in ModelProvider.allCases {
            guard let r = TaskRoute(place: p.rawValue, model: "x"), r.target(s, profileID: UUID()) != nil else { continue }
            out.append(.init(place: p.rawValue, name: p.displayName,
                             models: models(ProviderModels.allSuggestions(for: p), .provider(p))))
        }
        return out
    }

    /// What the guest needs to start an agent on it (`_task_model` in
    /// bromure-agentd.py).
    func launchArgument(profileID: UUID, task: UUID, context: Int?) -> String {
        var o: [String: Any] = ["model": model, "id": id,
                                "key": EngineKey.forRoute(profileID: profileID, route: id(for: task)),
                                "base": "https://\(InferenceService.localMitmHost)"]
        // Unknown: what a workspace's local model gets too.
        o["context"] = context.flatMap { $0 > 0 ? $0 : nil } ?? 128_000
        let data = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// A workspace's VM started before this version can't: it needs the
    /// daemon of this one.
    static let guestCheck = "grep -qs 'def _task_model' /mnt/bromure-meta/bromure-agentd.py && echo yes || echo no"

    /// Tell the proxy where the tasks of a workspace go. Again whenever its
    /// Models settings or its tasks' models change.
    static func register(_ tasks: [CodingTask], for p: Profile, settings: ModelSettings) {
        var targets: [String: TaskRouteTarget] = [:]
        for t in tasks where t.profileID == p.id && t.stage != .done {
            // The one it runs on now, and the one it's about to.
            for r in t.routes(p.models) {
                targets[r.id(for: t.id)] = r.target(settings, profileID: p.id, awsRegion: p.awsCredentials.region, task: t.id)
            }
        }
        InferenceRepairProxy.shared.setTaskRoutes(p.id, targets)
        if !targets.isEmpty { InferenceRepairProxy.shared.startIfNeeded() }
    }
}

extension CodingTask {
    /// What the ledger counts its requests to another source's model under.
    static func spendKey(_ id: UUID) -> String { "task-" + id.uuidString.lowercased() }

    /// Every other source's model the task uses or is about to.
    func routes(_ models: TaskModels) -> [TaskRoute] {
        [launchedModel, chosenModel(models), lead?.chosenModel(models)].compactMap { TaskRoute($0) }
    }
}

/// The models the user's own server says it has. Asked in the background, at
/// most every five minutes; what's known meanwhile.
final class ServedModels: @unchecked Sendable {
    static let shared = ServedModels()
    private let lock = NSLock()
    private var known: [URL: (models: [String], asked: Date)] = [:]

    func models(_ base: URL, apiKey: String?) -> [String] {
        lock.lock()
        let have = known[base]
        let stale = have.map { Date().timeIntervalSince($0.asked) > 300 } ?? true
        if stale { known[base] = (have?.models ?? [], Date()) }
        lock.unlock()
        if stale {
            Task.detached(priority: .utility) {
                guard let got = try? await ExternalEngine.listModels(base: base, apiKey: apiKey) else { return }
                self.set(base, got)
            }
        }
        return have?.models ?? []
    }

    func set(_ base: URL, _ models: [String]) {
        lock.lock(); known[base] = (models, Date()); lock.unlock()
    }
}
#endif
