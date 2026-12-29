import Foundation
import Observation

/// One file (or folder) on its way into a machine. Observable on its own, so
/// a tick of its progress redraws its row, not the list around it.
@MainActor
@Observable
final class UploadItem: Identifiable {
    enum State { case queued, running }
    let id = UUID()
    let name: String
    let isDirectory: Bool
    /// Where it goes: the machine, and the path in it.
    let profileID: UUID
    let path: String
    /// Into a workspace that was off when it was dropped.
    var wakes = false
    fileprivate(set) var state: State = .queued
    fileprivate(set) var progress = FolderUpload.Progress(phase: .copying)
    @ObservationIgnored fileprivate var work: ((UploadItem) async throws -> Void)?
    @ObservationIgnored fileprivate var task: Task<Void, Never>?
    @ObservationIgnored fileprivate var finished: (@MainActor (String?) -> Void)?
    @ObservationIgnored fileprivate var began: (at: Date, done: Int64)?

    fileprivate init(name: String, isDirectory: Bool, profileID: UUID, path: String,
                     work: @escaping (UploadItem) async throws -> Void) {
        self.name = name; self.isDirectory = isDirectory
        self.profileID = profileID; self.path = path; self.work = work
    }

    func report(_ p: FolderUpload.Progress) {
        if began == nil, p.phase == .copying { began = (Date(), p.done) }
        progress = p
    }

    /// 0…1 for the bar; nil while there's nothing to measure.
    var fraction: Double? { state == .running ? progress.fraction : nil }

    /// "1.2 GB of 20 GB · 3 min left", "Waiting its turn"…
    var detail: String {
        switch state {
        case .queued: return NSLocalizedString("Waiting its turn", comment: "file upload: queued behind others")
        case .running: break
        }
        switch progress.phase {
        case .packing: return String(format: NSLocalizedString("Packing %@…", comment: "a dropped folder is being archived"), name)
        case .unpacking: return String(format: NSLocalizedString("Unpacking %@…", comment: "a dropped folder is being unpacked in the VM"), name)
        case .waiting: return NSLocalizedString("Connection lost: it goes on when the link is back", comment: "file upload")
        case .copying:
            if wakes, progress.done == 0 {
                return NSLocalizedString("Starting the workspace…", comment: "file upload: into a workspace that was off")
            }
        }
        func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        let line = String(format: NSLocalizedString("%@ of %@", comment: "file upload: bytes copied, bytes in all"),
                          size(progress.done), size(progress.total))
        guard let left = Self.secondsLeft(done: progress.done, total: progress.total, since: began),
              let time = Self.timeFormatter.string(from: left) else { return line }
        return line + " · " + String(format: NSLocalizedString("%@ left", comment: "file upload: time left, like 3 min"), time)
    }

    /// nil until there's enough to go by.
    static func secondsLeft(done: Int64, total: Int64, since began: (at: Date, done: Int64)?, now: Date = Date()) -> TimeInterval? {
        guard let began else { return nil }
        let took = now.timeIntervalSince(began.at), moved = done - began.done
        guard took >= 3, moved > 0, total > done else { return nil }
        return Double(total - done) / (Double(moved) / took)
    }
    private static let timeFormatter: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 1
        f.allowedUnits = [.day, .hour, .minute, .second]
        return f
    }()
}

/// The app's uploads into machines, from every window: `atOnce` at a time,
/// the rest in the order they were dropped. Thirty files dropped together
/// don't fight for one uplink.
@MainActor
@Observable
final class UploadQueue {
    static let shared = UploadQueue()
    static let atOnce = 2

    /// Waiting and running, in order. A finished one leaves.
    private(set) var items: [UploadItem] = []
    #if os(macOS)
    @ObservationIgnored private var awake: NSObjectProtocol?
    #endif

    /// `work` runs when its turn comes; `done` after it ended, however: nil,
    /// or why it failed ("" when it was stopped).
    @discardableResult
    func add(name: String, isDirectory: Bool, profileID: UUID, path: String,
             work: @escaping (UploadItem) async throws -> Void,
             done: @escaping @MainActor (String?) -> Void) -> UploadItem {
        let item = UploadItem(name: name, isDirectory: isDirectory, profileID: profileID, path: path, work: work)
        item.finished = done
        items.append(item)
        pump()
        return item
    }

    /// Stop one: what it had copied is removed from the machine.
    func cancel(_ item: UploadItem) {
        if let task = item.task { task.cancel(); return }
        end(item, "")
    }

    private func pump() {
        while items.filter({ $0.state == .running }).count < Self.atOnce,
              let next = items.first(where: { $0.state == .queued }), let work = next.work {
            next.state = .running
            next.task = Task { @MainActor [weak self] in
                var why: String?
                do { try await work(next) }
                catch is CancellationError { why = "" }
                catch { why = Task.isCancelled ? "" : error.localizedDescription }
                self?.end(next, why)
            }
        }
        stayAwake(!items.isEmpty)
    }

    private func end(_ item: UploadItem, _ why: String?) {
        guard let i = items.firstIndex(where: { $0 === item }) else { return }
        items.remove(at: i)
        item.work = nil
        item.task = nil
        let done = item.finished
        item.finished = nil
        pump()
        done?(why)
    }

    /// The computer doesn't go to sleep in the middle of a copy.
    private func stayAwake(_ on: Bool) {
        #if os(macOS)
        if on, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .idleSystemSleepDisabled],
                                                          reason: "Copying files into a workspace")
        } else if !on, let a = awake {
            ProcessInfo.processInfo.endActivity(a)
            awake = nil
        }
        #endif
    }
}
