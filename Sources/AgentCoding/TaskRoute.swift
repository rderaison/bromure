import Foundation

/// A task's model on another source than its agent's own: "@server:qwen3:32b"
/// (the custom server), "@device:<repo>" (on-device), "@openrouter:<id>" (a
/// provider of the Models settings). The task keeps it as that text, in the
/// same places a plain model name goes; a host from before it reads one as
/// no model.
struct TaskRoute: Hashable, Sendable {
    /// "server", "device", or a `ModelProvider`'s raw value.
    var place: String
    var model: String

    static let server = "server", device = "device"

    init?(_ text: String?) {
        guard let text, text.hasPrefix("@"), let colon = text.firstIndex(of: ":") else { return nil }
        self.init(place: String(text[text.index(after: text.startIndex)..<colon]),
                  model: String(text[text.index(after: colon)...]))
    }

    init?(place: String, model: String) {
        guard !place.isEmpty, place.count <= 20, place.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) }),
              Self.isName(model) else { return nil }
        self.place = place
        self.model = model
    }

    var text: String { "@\(place):\(model)" }

    /// Nothing is paid for it: the user's own server, or this machine.
    var isFree: Bool { place == Self.server || place == Self.device }

    /// It becomes a word of the agent's command line, unquoted: a name,
    /// never an option, a pattern or two words.
    static func isName(_ s: String) -> Bool {
        func plain(_ c: Unicode.Scalar) -> Bool {
            ("a"..."z").contains(c) || ("A"..."Z").contains(c) || ("0"..."9").contains(c)
        }
        guard let first = s.unicodeScalars.first, s.count <= 200 else { return false }
        return plain(first) && s.unicodeScalars.allSatisfy { plain($0) || "._:/@+-".unicodeScalars.contains($0) }
    }

    /// A task's model as people read it: without where it runs.
    static func name(_ model: String) -> String { TaskRoute(model)?.model ?? model }
}

/// The other models a workspace's tasks can run on, from one source, as the
/// task editor lists them and `/state` sends them (`taskModelOptions`).
struct TaskModelGroup: Equatable, Sendable {
    var place: String
    var name: String
    var models: [String]

    /// Any other model of it can be typed in (an on-device one has to be
    /// installed).
    var takesAny: Bool { place != TaskRoute.device }
    var isFree: Bool { place == TaskRoute.server || place == TaskRoute.device }

    var row: [String: Any] { ["place": place, "name": name, "models": models] }

    init(place: String, name: String, models: [String]) {
        self.place = place; self.name = name; self.models = models
    }

    init?(row: [String: Any]) {
        guard let place = row["place"] as? String, let name = row["name"] as? String,
              let models = row["models"] as? [String] else { return nil }
        self.init(place: place, name: name, models: models.filter(TaskRoute.isName))
    }
}

extension CodingTask {
    /// Its model costs nothing, so no dollar budget holds it. Under way, the
    /// one its agent is on counts too: a new pick takes hold only once the
    /// agent is started on it.
    func runsFree(_ models: TaskModels) -> Bool {
        if stage == .inProgress || stage == .testing, TaskRoute(launchedModel)?.isFree != true { return false }
        // Being planned, it's its lead that spends.
        let model = stage == .backlog && lead != nil ? lead?.chosenModel(models) : chosenModel(models)
        return TaskRoute(model)?.isFree == true
    }

    /// The model its agent is to run on: its own pick, else its size's.
    /// nil: the agent's.
    func chosenModel(_ models: TaskModels) -> String? { TaskModels.chosen(tool, size, model, models) }
}

extension TaskModels {
    /// The agents that can run on another source's model. Of these, the ones
    /// in `tools` also start on a name of their own.
    static let routed: [Profile.Tool] = tools + [.omp]

    static func chosen(_ tool: Profile.Tool, _ size: TaskSize?, _ model: String?, _ models: TaskModels) -> String? {
        if routed.contains(tool), let model, TaskRoute(model) != nil { return model }
        return tools.contains(tool) ? size.flatMap { models.model(tool, $0) } : nil
    }
}
