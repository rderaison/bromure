#if os(macOS)
import AppKit
import SwiftUI

// MARK: - Room stage
//
// Clicking a room shows its sessions as a grid of live chats, with the
// room's Switchboard docked underneath. One cell has the focus (the Files
// pane follows it); clicking a cell's title zooms it to the whole stage —
// a spring morph with a Metal shockwave (shaders/RoomEffects.metal) — and
// "← Room" goes back. Each cell is a full beautified chat pinned to its
// session's tmux window, independent of what the workspace pane shows.

/// A beautified chat's data source pinned to one tmux window of a workspace
/// — the pane's own provider follows whatever tab is active; a room cell
/// must keep showing its session.
@MainActor
final class PinnedTranscriptProvider: BeautifiedTranscriptProvider {
    let accent: Color
    private weak var pane: SessionPane?
    private let window: Int

    init(pane: SessionPane, window: Int) {
        self.pane = pane
        self.window = window
        self.accent = Color(hex: pane.profile.color.hexInUI)
    }

    func activeTabIndex() -> Int? { window }

    func execGuest(_ command: String, timeout: Int) async -> String? {
        guard let pane, let delegate = pane.acDelegate else { return nil }
        return try? await delegate.guestExec(profileID: pane.profile.id, command: command, timeout: timeout)
    }

    func execGuestResult(_ command: String, timeout: Int) async -> Result<String, Error> {
        guard let pane, let delegate = pane.acDelegate else { return .failure(NoAnswer()) }
        do { return .success(try await delegate.guestExec(profileID: pane.profile.id, command: command, timeout: timeout)) }
        catch { return .failure(error) }
    }

    func guestFileOp(_ op: [String: Any]) async -> [String: Any]? { try? await fileOp(op) }
    func fileOp(_ op: [String: Any]) async throws -> [String: Any] {
        guard let pane, let delegate = pane.acDelegate else { throw GuestExecError.vmOff }
        return try await delegate.guestFileOp(profileID: pane.profile.id, op: op, timeout: FolderUpload.seconds(for: op))
    }

    func isWorking() -> Bool {
        pane?.model.tabs.first { $0.index == window }?.agentStatus == .working
    }

    func isWorking(window: Int) -> Bool? { pane?.chatIsWorking(window: window) }

    func transcriptPin(window: Int) -> TranscriptPin {
        pane?.chatTranscriptPin(window: window) ?? TranscriptPin()
    }

    func paneTarget(window: Int) -> PaneTarget {
        pane?.chatPaneTarget(window: window) ?? .index(window)
    }
}

/// Where a room stage's data lives: this Mac (the app delegate) or a
/// remote server's mirror (a fat-client window).
@MainActor
protocol RoomStageBackend: AnyObject {
    var roomStore: AgentRoomStore { get }
    var roomSessions: [AgentSession] { get }
    /// What identifies the session's live chat right now (its machine +
    /// tmux window); nil while it isn't live. A change rebuilds the cell.
    func chatKey(for s: AgentSession) -> String?
    /// A chat model for the session's live window (not started).
    func makeChat(for s: AgentSession) -> BeautifiedSessionModel?
    func startSwitchboard(_ room: AgentRoom)
    func setLayout(_ room: UUID, _ layout: String)
    /// A session that isn't running: resume it with this message.
    func wake(_ s: AgentSession, with text: String)
    /// A stopped session's conversation as last saved (raw transcript), so
    /// its cell still shows what happened. `ended`: the agent is gone for
    /// good, so reading the live file can't wake anything.
    func restingTranscript(for s: AgentSession, ended: Bool) async -> Data?
    /// Who `s` can be told to ask ("@…"), for a composer with no live chat
    /// behind it (the target is asleep) — the same list its chat offers.
    func peerMentions(for s: AgentSession) -> [PeerMention]
    func assignNickname(_ id: UUID, _ nick: String)
    /// The nickname sheet's pair: is the name free, and take it.
    func checkNickname(_ id: UUID, _ nick: String) -> AgentSessionStore.NicknameVerdict
    func setNickname(_ id: UUID, _ nick: String, reclaim: Bool) -> String?
}

/// This Mac's rooms: the delegate's stores, chats pinned to the local panes.
@MainActor
final class LocalRoomBackend: RoomStageBackend {
    private weak var delegate: ACAppDelegate?
    init(_ delegate: ACAppDelegate) { self.delegate = delegate }

    var roomStore: AgentRoomStore { delegate?.agentRoomStore ?? AgentRoomStore(mirror: true) }
    var roomSessions: [AgentSession] { delegate?.agentSessionStore.sessions ?? [] }

    func chatKey(for s: AgentSession) -> String? {
        guard let w = s.windowIndex, !s.hasEnded, s.agentAlive != false,
              delegate?.pane(for: s.profileID) != nil else { return nil }
        return "\(s.profileID.uuidString)#\(w)"
    }

    func makeChat(for s: AgentSession) -> BeautifiedSessionModel? {
        guard let w = s.windowIndex, let pane = delegate?.pane(for: s.profileID) else { return nil }
        // The session's own agent names the chat ("Kimi is ready"), not the
        // workspace's default one — the tab's label may not say it yet.
        pane.agentHints[w] = s.tool.rawValue
        // This cell's transcript is this session's — not whatever session
        // last held the window index (its cached copy is what the resting
        // cell reads back).
        if let cache = delegate?.agentSessionEngine.transcripts {
            let sid = s.id
            pane.transcriptSinks[w] = { data in cache.save(sid, data) }
        }
        return pane.makeBeautifiedModel(windowIndex: w, provider: PinnedTranscriptProvider(pane: pane, window: w))
    }

    func startSwitchboard(_ room: AgentRoom) {
        _ = delegate?.switchboardEngine.ensureSwitchboard(room: room)
    }

    func setLayout(_ room: UUID, _ layout: String) {
        // "" (or junk) = Auto: sized to fit the room.
        delegate?.agentRoomStore.setLayout(room, RoomLayout(layout)?.string)
    }

    func wake(_ s: AgentSession, with text: String) {
        delegate?.agentSessionEngine.resume(s.id, message: text)
    }

    func restingTranscript(for s: AgentSession, ended: Bool) async -> Data? {
        guard let d = delegate else { return nil }
        if let cached = d.agentSessionEngine.transcripts.load(s.id), !cached.isEmpty { return cached }
        guard ended else { return nil }
        return await d.fetchSessionTranscript(s).map { Data($0.utf8) }
    }

    func peerMentions(for s: AgentSession) -> [PeerMention] {
        delegate?.peerMentions(forWorkspace: s.profileID, excluding: s.id) ?? []
    }

    func assignNickname(_ id: UUID, _ nick: String) {
        delegate?.agentSessionStore.setNickname(id, nick)
    }

    func checkNickname(_ id: UUID, _ nick: String) -> AgentSessionStore.NicknameVerdict {
        delegate?.agentSessionStore.checkNickname(id, nick) ?? .ok
    }

    func setNickname(_ id: UUID, _ nick: String, reclaim: Bool) -> String? {
        delegate?.agentSessionStore.setNickname(id, nick, reclaim: reclaim)
    }
}

extension RoomStageBackend {
    func checkNickname(_ id: UUID, _ nick: String) -> AgentSessionStore.NicknameVerdict { .ok }
    func setNickname(_ id: UUID, _ nick: String, reclaim: Bool) -> String? {
        assignNickname(id, nick)
        return nil
    }
}

/// What the room stage shows and does: one chat model per live member
/// (rebuilt when its tab changes), the Switchboard's, focus and zoom.
@MainActor
@Observable
final class RoomStageController {
    let roomID: UUID
    @ObservationIgnored let backend: RoomStageBackend
    @ObservationIgnored let listModel: SessionListModel

    var focusedID: UUID?
    var zoomedID: UUID? { didSet { if zoomedID != oldValue { shownChanged() } } }
    /// The tab on show (a page of `layout.size` sessions).
    var page = 0 { didSet { if page != oldValue { shownChanged() } } }
    /// Told when the sessions on screen change (a page, a zoom): what's on
    /// show is read.
    @ObservationIgnored var onShownChanged: (() -> Void)?
    @ObservationIgnored private var lastShown: [UUID] = []

    /// What's on show changed (a page, a zoom, the dock, the 1×1 tab).
    private func shownChanged() {
        lastShown = onScreenIDs
        applyReadPriority()
        onShownChanged?()
    }

    /// Tell the owner when the chats on show changed without a page or zoom
    /// change: a member joining or leaving the page on show, the auto layout
    /// growing (a fifth session turns 2×2 into 3×2 on the same page), a new
    /// layout, ended members shown or hidden, a tail loaded (Finding CWE-670,
    /// "A room page that gains a session is not marked read").
    func noteShown() {
        applyReadPriority()
        let shown = onScreenIDs
        guard shown != lastShown else { return }
        lastShown = shown
        onShownChanged?()
    }

    /// The Switchboard's chat is on show (the dock open, or its own tab at
    /// 1×1) -- kept by the view, which owns the dock.
    var switchboardOnScreen = false { didSet { if switchboardOnScreen != oldValue { shownChanged() } } }
    /// At 1×1 the Switchboard's tab is up: the page's cell isn't on show.
    var cellsHidden = false { didSet { if cellsHidden != oldValue { shownChanged() } } }

    /// The sessions whose chats are on screen: the zoomed one, else the page
    /// -- and the Switchboard when its chat shows (not while it sleeps).
    var onScreenIDs: [UUID] {
        var ids: [UUID]
        if let z = zoomedID {
            ids = [z]
        } else {
            let p = pages
            ids = cellsHidden || !p.indices.contains(page) ? [] : p[page].map(\.id)
        }
        // Only cells that show the conversation: a live chat, or an asleep
        // member's transcript tail -- not the placeholder an unloaded one
        // shows (CWE-670, "iOS room marks asleep sessions read without
        // showing the replies": the same here).
        ids = ids.filter { models[$0] != nil || !(resting[$0] ?? []).isEmpty }
        if switchboardOnScreen, let sb = switchboard, models[sb.id] != nil { ids.append(sb.id) }
        return ids
    }
    /// +1 / −1: which way the last page change went (the slide's direction).
    var pageDirection = 1
    /// Who the one composer under the grid talks to: the room's
    /// Switchboard, or the focused session. Clicking a cell aims it there.
    enum Target { case switchboard, focused }
    var target: Target = .switchboard
    /// Where the last zoom started (stage coordinates), for the shockwave.
    var zoomOrigin: CGPoint = .zero
    private(set) var models: [UUID: BeautifiedSessionModel] = [:]
    /// Stopped members' last messages (the tail), for their resting cells.
    private(set) var resting: [UUID: [TranscriptItem]] = [:]
    @ObservationIgnored private var restingLoading: Set<UUID> = []
    /// Members whose last read came back empty (a fat client's fetch failed:
    /// tunnel reconnecting, the workspace still waking, a slow server), with
    /// when to try again. Without a retry one failed read pinned the cell
    /// to its opening message for as long as the room stayed on screen.
    @ObservationIgnored private var restingRetry: [UUID: (attempts: Int, at: Date)] = [:]
    /// Back-off between failed resting reads (attempt n waits n× this).
    @ObservationIgnored var restingRetryDelay: TimeInterval = 3
    static let restingMaxAttempts = 6
    @ObservationIgnored private var modelKeys: [UUID: String] = [:]
    @ObservationIgnored private var timer: Timer?

    /// Stage actions the window supplies.
    @ObservationIgnored var onNewSession: () -> Void = {}
    @ObservationIgnored var onOpenSession: (UUID) -> Void = { _ in }
    @ObservationIgnored var onRemoveFromRoom: (UUID) -> Void = { _ in }
    @ObservationIgnored var onResume: (UUID) -> Void = { _ in }
    @ObservationIgnored var onRename: (String) -> Void = { _ in }
    @ObservationIgnored var onUnarchive: () -> Void = {}
    /// Room-wide: resume every member that isn't running / end every one
    /// that is.
    @ObservationIgnored var onResumeAll: ([UUID]) -> Void = { _ in }
    @ObservationIgnored var onEndAll: ([UUID]) -> Void = { _ in }

    /// Ended sessions leave the grid and the tabs (per room, remembered).
    var hideEnded: Bool {
        didSet {
            UserDefaults.standard.set(hideEnded, forKey: Self.hideEndedKey(roomID))
            noteShown()
        }
    }
    private static func hideEndedKey(_ id: UUID) -> String { "room.hideEnded.\(id.uuidString)" }

    init(roomID: UUID, backend: RoomStageBackend, listModel: SessionListModel) {
        self.roomID = roomID
        self.backend = backend
        self.hideEnded = UserDefaults.standard.bool(forKey: Self.hideEndedKey(roomID))
        self.listModel = listModel
        // What the stage opens on, until its view says otherwise: at 1×1 the
        // Switchboard's tab (the composer aims there first), else the grid
        // with the Switchboard docked open. A read before the view settles --
        // the window becoming key as the room opens -- then can't mark the
        // cell behind the tab, or miss the Switchboard (Finding CWE-670,
        // "Room read-state marks the hidden 1×1 session and skips the
        // Switchboard").
        let single = layout.size == 1
        cellsHidden = single && target == .switchboard
        switchboardOnScreen = single ? target == .switchboard : true
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    var room: AgentRoom? { backend.roomStore.room(roomID) }

    /// Refreshes the focused / zoomed member has been missing from the room.
    @ObservationIgnored private var missingFocus = 0
    @ObservationIgnored private var missingZoom = 0
    private static let missingRefreshesToMove = 3

    var members: [AgentSession] {
        guard let room else { return [] }
        let all = RoomTally.members(room, in: backend.roomSessions).sorted { $0.createdAt < $1.createdAt }
        guard hideEnded else { return all }
        // The focused and zoomed members stay put even when they read ended —
        // a flicker (a restart, a tab missing from one snapshot) must not
        // pull the chat the user is typing in out of the grid.
        return all.filter {
            $0.id == focusedID || $0.id == zoomedID || SessionHome.bucket(for: $0, in: listModel) != .ended
        }
    }

    /// Every member, ended ones included (the room-wide actions).
    var allMembers: [AgentSession] {
        guard let room else { return [] }
        return RoomTally.members(room, in: backend.roomSessions)
    }

    var layout: RoomLayout {
        room?.layout.flatMap(RoomLayout.init) ?? .fitting(members.count)
    }

    var pages: [[AgentSession]] { layout.pages(members) }

    func setLayout(_ l: RoomLayout) {
        backend.setLayout(roomID, l.string)
        // Keep the focused session on screen.
        if let f = focusedID, let i = members.firstIndex(where: { $0.id == f }) {
            page = i / l.size
        } else {
            page = 0
        }
        noteShown()   // same page, different cells
    }

    /// Auto: the grid sized to fit the room's sessions.
    var isAutoLayout: Bool { room?.layout.flatMap(RoomLayout.init) == nil }

    func setAutoLayout() {
        backend.setLayout(roomID, "")
        page = 0
        noteShown()   // same page, different cells
    }

    func show(page p: Int) {
        let n = pages.count
        guard n > 0 else { return }
        let target = (p % n + n) % n
        guard target != page else { return }
        pageDirection = target > page ? 1 : -1
        page = target
        // Focus follows onto the page when it was elsewhere.
        if let f = focusedID, pages[target].contains(where: { $0.id == f }) { return }
        focus(pages[target].first?.id)
    }

    /// The page holding a session (it becomes the tab on show).
    func reveal(_ id: UUID) {
        if let i = members.firstIndex(where: { $0.id == id }) { show(page: i / layout.size) }
    }

    var switchboard: AgentSession? {
        guard let room else { return nil }
        return RoomTally.switchboard(of: room, in: backend.roomSessions)
    }

    /// Keep one running chat model per live member (and the Switchboard);
    /// drop the ones whose session left or whose tab changed.
    func refresh() {
        var wanted: [UUID: (AgentSession, String)] = [:]
        for s in members + [switchboard].compactMap({ $0 }) {
            if let key = backend.chatKey(for: s) { wanted[s.id] = (s, key) }
        }
        for (id, m) in models where wanted[id]?.1 != modelKeys[id] {
            m.stop()
            models[id] = nil
            modelKeys[id] = nil
        }
        // The Switchboard's chat first: a cell made before it in the same
        // pass would find no Switchboard to wait for.
        let sbID = switchboard?.id
        let fresh = wanted.filter { models[$0.key] == nil }
            .sorted { ($0.key == sbID ? 0 : 1) < ($1.key == sbID ? 0 : 1) }
        for (id, (s, key)) in fresh {
            guard let m = backend.makeChat(for: s) else { continue }
            if id == sbID { switchboardModelSince = Date() }
            // Its priority before its first read goes out.
            models[id] = m
            modelKeys[id] = key
            applyReadPriority(id, m)
            m.start()
        }
        // Focus and zoom move only once their member has really left the
        // room (deleted, archived, moved out) — for a few refreshes running,
        // not one snapshot's absence.
        let present = Set(allMembers.map(\.id))
        if let f = focusedID, !present.contains(f) { missingFocus += 1 } else { missingFocus = 0 }
        if focusedID == nil || missingFocus >= Self.missingRefreshesToMove {
            missingFocus = 0
            focus(members.first?.id)
        }
        if let z = zoomedID, !present.contains(z) { missingZoom += 1 } else { missingZoom = 0 }
        if missingZoom >= Self.missingRefreshesToMove { missingZoom = 0; zoomedID = nil }
        page = min(page, max(0, pages.count - 1))
        // A member joined the page on show, or the Switchboard woke under an
        // open dock: what's on screen changed, so it's read.
        noteShown()
        // A member that went live will have more to show when it stops again.
        for id in models.keys where resting[id] != nil { resting[id] = nil }
        // Failed resting reads, due again.
        let now = Date()
        for s in members where models[s.id] == nil && resting[s.id] == nil {
            if let r = restingRetry[s.id], r.at <= now { loadResting(s) }
        }
    }

    // MARK: Read priority
    //
    // Over a fat client every chat in the room reads on the one bulk SSH
    // connection: the Switchboard and every live member, those on other
    // pages too, each a 1.5 MB window and then a backfill of up to 12 MB,
    // all at the user's priority. On a high-RTT link the Switchboard's
    // conversation came in last, long after any chat opened on its own.
    // Now only what's on screen reads at the user's priority, the
    // Switchboard ahead of the cells, and only the Switchboard and a
    // zoomed cell backfill.

    /// When the Switchboard's chat was made: the cells wait for its first
    /// read for at most `switchboardHeadStart`.
    @ObservationIgnored private var switchboardModelSince = Date.distantPast
    nonisolated static let switchboardHeadStart: TimeInterval = 15

    /// The members whose cells are on screen (a chat or not).
    private var visibleMemberIDs: Set<UUID> {
        if let z = zoomedID { return [z] }
        let p = pages
        return cellsHidden || !p.indices.contains(page) ? [] : Set(p[page].map(\.id))
    }

    /// Whether a chat reads at the user's priority: the Switchboard while
    /// it shows, a cell on show once the Switchboard has its conversation
    /// (or took too long). Everything else is kept warm in the background.
    func readsInForeground(_ id: UUID) -> Bool {
        let sb = switchboard?.id
        if id == sb { return switchboardOnScreen }
        guard visibleMemberIDs.contains(id) else { return false }
        if switchboardOnScreen, let sb, models[sb]?.loading == true,
           Date().timeIntervalSince(switchboardModelSince) < Self.switchboardHeadStart {
            return false
        }
        return true
    }

    private func applyReadPriority(_ id: UUID, _ m: BeautifiedSessionModel) {
        m.continuityBackfill = id == switchboard?.id || id == zoomedID
        m.setBackground(!readsInForeground(id))
    }

    private func applyReadPriority() {
        for (id, m) in models { applyReadPriority(id, m) }
    }

    /// Read a stopped member's conversation once (cached copy first).
    func loadResting(_ s: AgentSession) {
        guard resting[s.id] == nil else { return }
        // Kept across visits (a room's controller is rebuilt each time it's
        // shown): a stopped conversation only changes when the session moves,
        // and over a fat client each read is the whole transcript.
        let stamp = Self.restingStamp(s)
        if let hit = Self.restingCache[s.id], hit.stamp == stamp {
            resting[s.id] = hit.items
            noteShown()   // its cell shows the conversation now
            return
        }
        guard restingLoading.insert(s.id).inserted else { return }
        let ended = SessionHome.bucket(for: s, in: listModel) == .ended
        let agent = s.tool.rawValue
        Task { @MainActor in
            let data = await backend.restingTranscript(for: s, ended: ended)
            let items = await Task.detached(priority: .userInitiated) {
                data.map { AgentTranscript.parse($0, agent: agent) } ?? []
            }.value
            restingLoading.remove(s.id)
            guard data != nil else {
                // Nothing came back: keep the opening-message placeholder
                // (resting stays nil) and try again — `refresh` re-asks when due.
                let attempts = (restingRetry[s.id]?.attempts ?? 0) + 1
                if attempts < Self.restingMaxAttempts {
                    restingRetry[s.id] = (attempts, Date().addingTimeInterval(restingRetryDelay * Double(attempts)))
                } else {
                    restingRetry[s.id] = nil
                    resting[s.id] = []   // give up: the placeholder for good
                }
                return
            }
            restingRetry[s.id] = nil
            let tail = Array(items.suffix(40))
            resting[s.id] = tail
            noteShown()
            Self.restingCache[s.id] = (stamp, tail)
        }
    }

    /// Debug read-back: what each resting member holds (-1 = not read yet).
    var restingDebugState: [String: Int] {
        var out: [String: Int] = [:]
        for s in members where models[s.id] == nil {
            out[s.id.uuidString] = resting[s.id]?.count ?? -1
        }
        return out
    }

    /// Stopped sessions' tails by session, with what they were read at.
    private static var restingCache: [UUID: (stamp: String, items: [TranscriptItem])] = [:]
    private static func restingStamp(_ s: AgentSession) -> String {
        [s.lastSeenAt, s.agentSeenAt, s.endedAt, s.resumedAt]
            .map { $0.map { String($0.timeIntervalSince1970) } ?? "-" }.joined(separator: "|")
    }

    /// The chat the composer sends to right now (nil: nothing live there).
    var targetModel: BeautifiedSessionModel? {
        switch target {
        case .switchboard: return switchboard.flatMap { models[$0.id] }
        case .focused: return focusedID.flatMap { models[$0] }
        }
    }

    func focus(_ id: UUID?) {
        focusedID = id
        let s = id.flatMap { id in backend.roomSessions.first { $0.id == id } }
        listModel.roomFocusProfileID = s?.profileID
        listModel.roomFocusCwd = s?.cwd
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        for m in models.values { m.stop() }
        models = [:]
        modelKeys = [:]
    }

    /// Start the room's Switchboard (it greets with the room's status).
    func startSwitchboard() {
        guard let room else { return }
        backend.startSwitchboard(room)
    }
}

// MARK: - The Metal shockwave

enum RoomEffects {
    /// RoomEffects.metallib next to the app's resources, when build.sh
    /// could compile it.
    static let library: ShaderLibrary? = {
        guard let url = Bundle.main.url(forResource: "RoomEffects", withExtension: "metallib") else { return nil }
        return ShaderLibrary(url: url)
    }()
}

/// A ring of light sweeping across a zooming cell. Animatable, so a
/// withAnimation on `progress` drives the shader frame by frame.
private struct Shockwave: ViewModifier, Animatable {
    var progress: Double
    let origin: CGPoint
    let tint: Color

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.overlay {
            if let lib = RoomEffects.library, progress > 0, progress < 1 {
                GeometryReader { geo in
                    Rectangle()
                        .fill(Color.white)
                        .colorEffect(lib.roomShockwave(
                            .float2(geo.size), .float2(origin),
                            .float(progress), .color(tint)))
                        .blendMode(.plusLighter)
                }
                .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Views

struct RoomStageView: View {
    let controller: RoomStageController
    @Namespace private var zoom
    @State private var wave: Double = 1
    @State private var dockHeight: CGFloat = 220
    /// At 1×1 the Switchboard is a tab of its own (no dock under a lone
    /// cell): whether that tab is the one on show. Starts where the
    /// controller does (its target), so the first report of what's on show
    /// doesn't flip the cell on for a moment before `syncSingleTab`.
    @State private var switchboardTab: Bool

    init(controller: RoomStageController) {
        self.controller = controller
        _switchboardTab = State(initialValue: controller.target == .switchboard)
    }
    /// The member whose nickname sheet is up (from its cell's ⋯ menu).
    @State private var nicknameFor: AgentSession?
    private var singleLayout: Bool { controller.layout.size == 1 && controller.zoomedID == nil }
    @State private var dockOpen = true
    /// While one session is zoomed the Switchboard folds away; the chevron
    /// peeks at it without changing the grid's preference.
    @State private var dockPeek = false
    private var dockShown: Bool { controller.zoomedID == nil ? dockOpen : dockPeek }
    /// Whether the Switchboard's chat is on show: its tab at 1×1, else the dock.
    private var switchboardShown: Bool { singleLayout ? switchboardTab : dockShown }
    @State private var renaming = false
    @State private var draftName = ""
    @State private var pickingTarget = false
    /// The cell a zoom is moving (in or out), until the spring settles: it
    /// draws a placeholder meanwhile, and the Switchboard strip folding
    /// under it stays empty — laying a whole transcript out on every
    /// animation frame is what made zooming crawl (worst over a fat
    /// client's tunnel). The live chat mounts once, at the end.
    @State private var zoomMoving: UUID?
    /// What's typed for a session that isn't running (sending wakes it).
    @State private var wakeDraft = ""
    /// Keyboard highlight in the asleep composer's "@" palette.
    @State private var wakeMentionIndex = 0

    private var accent: Color { Color(hex: controller.room?.colorHex ?? "#6366F1") }

    /// A change with every animation off (layout, page): the cells hold
    /// live chats, far too heavy to animate.
    static func instantly(_ change: () -> Void) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t, change)
    }

    var body: some View {
        stage
            // What's on show is what gets read (`onScreenIDs`).
            .onChange(of: switchboardShown, initial: true) { _, v in controller.switchboardOnScreen = v }
            .onChange(of: singleLayout && switchboardTab, initial: true) { _, v in controller.cellsHidden = v }
            // The first read waits for the view: before it, the 1×1 tab and
            // the dock aren't known (the owner marks a turn later, see showRoom).
            .onAppear { controller.onShownChanged?() }
    }

    private var stage: some View {
        VStack(spacing: 0) {
            header
            if controller.zoomedID == nil, controller.pages.count > 1 || controller.layout.size == 1 {
                tabBar
            }
            ZStack {
                if let z = controller.zoomedID, let s = controller.members.first(where: { $0.id == z }) {
                    zoomed(s)
                        .transition(.opacity)
                } else if singleLayout, switchboardTab {
                    switchboardPane
                } else {
                    grid
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: "roomStage")
            // Over the whole stage, in the same space the click was measured in.
            .modifier(Shockwave(progress: wave, origin: controller.zoomOrigin, tint: accent))
            .background(Color.platformWindowBackground)
            dock
        }
        .background(pageKeys)
        .sheet(item: $nicknameFor) { s in
            let backend = controller.backend
            NicknameSheet(session: s, check: { backend.checkNickname(s.id, $0) }) {
                backend.setNickname(s.id, $0, reclaim: $1)
            }
        }
        // At 1×1 the tab on show and the composer's target agree: the
        // Switchboard's tab when the composer talks to it, else the session's.
        .onAppear { syncSingleTab() }
        .onChange(of: singleLayout) { _, _ in syncSingleTab() }
        // Opaque: the fat client's stage underneath is black.
        .background(Color.platformWindowBackground)
    }

    private func syncSingleTab() {
        guard singleLayout else { return }
        switchboardTab = controller.target == .switchboard
        let pages = controller.pages
        if !switchboardTab, pages.indices.contains(controller.page), let first = pages[controller.page].first {
            controller.focus(first.id)
        }
    }

    /// ⌃Tab / ⌃⇧Tab walk the tabs.
    private var pageKeys: some View {
        ZStack {
            Button("") { RoomStageView.instantly { controller.show(page: controller.page + 1) } }
                .keyboardShortcut(.tab, modifiers: .control)
            Button("") { RoomStageView.instantly { controller.show(page: controller.page - 1) } }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
        }
        .opacity(0)
        .allowsHitTesting(false)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            if controller.zoomedID != nil {
                Button {
                    setZoom(nil)
                } label: {
                    Label(NSLocalizedString("Room", comment: "room stage back"), systemImage: "chevron.left")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.escape, modifiers: [])
                .help(NSLocalizedString("Back to the whole room (Esc)", comment: "room stage"))
            }
            RoundedRectangle(cornerRadius: 6)
                .fill(accent.gradient)
                .frame(width: 22, height: 22)
                .overlay(Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 10, weight: .bold)).foregroundStyle(.white))
            if renaming {
                TextField("", text: $draftName, onCommit: {
                    controller.onRename(draftName)
                    renaming = false
                })
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 240)
            } else {
                Text(controller.room?.name ?? "")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .layoutPriority(1)   // the name outlasts the count and the pickers
                    .onTapGesture(count: 2) {
                        draftName = controller.room?.name ?? ""
                        renaming = true
                    }
                    .help(NSLocalizedString("Double-click to rename", comment: "room stage"))
            }
            // A narrow stage gives the count up first (truncated, never wrapped).
            Text(tally).font(.system(size: 12)).foregroundStyle(.secondary)
                .lineLimit(1).layoutPriority(-1)
            if controller.room?.isArchived == true {
                // Put away: say so, and one click brings it all back.
                Label(NSLocalizedString("Archived", comment: "sidebar section"), systemImage: "archivebox")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                    .foregroundStyle(.secondary)
                Button(NSLocalizedString("Unarchive Room", comment: "room menu"), action: controller.onUnarchive)
                    .controlSize(.small)
            }
            Spacer()
            if controller.zoomedID == nil, !controller.members.isEmpty { layoutPicker }
            // Where the room's time went: one lane per session.
            Button {
                let c = controller
                TimelineWindows.open(title: String(format: NSLocalizedString("%@ — timeline", comment: "room timeline window"),
                                                   c.room?.name ?? ""),
                                     RoomTimelineWindow(controller: c))
            } label: {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(NSLocalizedString("Room timeline: who worked when, and on what", comment: "room stage"))
            roomMenu
            Button(action: controller.onNewSession) {
                // The label when it fits, else just the "+" — never wrapped.
                ViewThatFits(in: .horizontal) {
                    Label(NSLocalizedString("Add to Room", comment: "room stage"), systemImage: "plus")
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 12)
                    Image(systemName: "plus")
                        .padding(.horizontal, 8)
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.vertical, 6)
                .background(Capsule().fill(accent.gradient))
                .shadow(color: accent.opacity(0.3), radius: 5, y: 2)
            }
            .buttonStyle(.plain)
            .help(NSLocalizedString("Start a session in this room", comment: "room stage"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    /// Room-wide actions.
    private var roomMenu: some View {
        let all = controller.allMembers
        let asleep = all.filter { controller.models[$0.id] == nil && !$0.isLaunching }
        let live = all.filter { controller.models[$0.id] != nil }
        return Menu {
            Button {
                controller.onResumeAll(asleep.map(\.id))
            } label: {
                Label(NSLocalizedString("Resume All", comment: "room menu"), systemImage: "play.fill")
            }
            .disabled(asleep.isEmpty)
            Button {
                controller.onEndAll(live.map(\.id))
            } label: {
                Label(NSLocalizedString("End All", comment: "room menu"), systemImage: "stop.fill")
            }
            .disabled(live.isEmpty)
            Divider()
            Toggle(isOn: Binding(get: { controller.hideEnded }, set: { v in
                RoomStageView.instantly { controller.hideEnded = v }
            })) {
                Label(NSLocalizedString("Hide Ended Sessions", comment: "room menu"), systemImage: "eye.slash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 28, height: 26)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(NSLocalizedString("Room actions", comment: "room menu"))
    }

    private var tally: String {
        let n = controller.members.count
        return n == 1 ? NSLocalizedString("1 session", comment: "room row")
                      : String(format: NSLocalizedString("%d sessions", comment: "room row"), n)
    }

    /// Auto and the two grids used most, one click each; the rest in a menu.
    private var layoutPicker: some View {
        let current = controller.layout
        let auto = controller.isAutoLayout
        let quick = [RoomLayout(cols: 2, rows: 2), RoomLayout(cols: 3, rows: 3)]
        let others = RoomLayout.all.filter { !quick.contains($0) }
        func chip<L: View>(_ on: Bool, _ help: String, _ action: @escaping () -> Void, @ViewBuilder _ label: () -> L) -> some View {
            Button {
                // No animation: a spring re-laid every chat out on every
                // frame (both layouts at once) — seconds in a fat client.
                RoomStageView.instantly(action)
            } label: {
                label()
                    .frame(height: 20)
                    .padding(.horizontal, 6)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(on ? Color(nsColor: .controlBackgroundColor) : .clear)
                        .shadow(color: .black.opacity(on ? 0.12 : 0), radius: 1.5, y: 0.5))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
        }
        return HStack(spacing: 2) {
            chip(auto, NSLocalizedString("Sized to fit the room", comment: "room layout"), { controller.setAutoLayout() }) {
                Text(NSLocalizedString("Auto", comment: "room layout"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(auto ? accent : .secondary)
            }
            ForEach(quick, id: \.self) { l in
                chip(!auto && l == current,
                     String(format: NSLocalizedString("%d × %d grid", comment: "room layout"), l.cols, l.rows),
                     { controller.setLayout(l) }) {
                    GridGlyph(cols: l.cols, rows: l.rows, on: !auto && l == current, accent: accent)
                        .frame(width: 16, height: 14)
                }
            }
            Menu {
                ForEach(others, id: \.self) { l in
                    Button {
                        RoomStageView.instantly { controller.setLayout(l) }
                    } label: {
                        Text(String(format: NSLocalizedString("%d × %d grid", comment: "room layout"), l.cols, l.rows))
                    }
                }
            } label: {
                let custom = !auto && others.contains(current)
                Text(custom ? "\(current.cols)×\(current.rows)" : "⋯")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(custom ? accent : .secondary)
                    .frame(minWidth: 20, minHeight: 20)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(custom ? Color(nsColor: .controlBackgroundColor) : .clear))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(NSLocalizedString("Other layouts", comment: "room layout"))
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
    }

    // MARK: Tabs

    /// One tab per page: at 1×1 each session is a tab; bigger grids group
    /// them (4×4 with 20 sessions = two tabs).
    private var tabBar: some View {
        let pages = controller.pages
        let single = controller.layout.size == 1
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    if single {
                        SwitchboardTab(selected: switchboardTab,
                                       dot: controller.switchboard.flatMap { SessionHome.dot(for: $0, in: controller.listModel) },
                                       accent: accent) {
                            RoomStageView.instantly {
                                switchboardTab = true
                                controller.target = .switchboard
                            }
                        }
                    }
                    ForEach(Array(pages.enumerated()), id: \.offset) { i, page in
                        RoomTab(page: page, index: i, single: single,
                                selected: i == controller.page && !(single && switchboardTab),
                                model: controller.listModel, accent: accent) {
                            RoomStageView.instantly {
                                controller.show(page: i)
                                if single {
                                    switchboardTab = false
                                    controller.focus(page.first?.id)
                                    controller.target = .focused
                                }
                            }
                        }
                        .id(i)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .onChange(of: controller.page) { _, p in withAnimation { proxy.scrollTo(p) } }
        }
        .background(Color.primary.opacity(0.025))
        .overlay(alignment: .bottom) { Divider() }
    }

    // MARK: Grid

    private var grid: some View {
        let pages = controller.pages
        let layout = controller.layout
        return GeometryReader { geo in
            if pages.isEmpty {
                emptyRoom.frame(width: geo.size.width, height: geo.size.height)
            } else {
                let page = pages[min(controller.page, pages.count - 1)]
                let spacing: CGFloat = 12
                // Rows as filled as the page needs, the last one stretched:
                // three sessions in 2×2 is two over one, not a hole.
                let cols = max(1, layout.cols)
                let rows = stride(from: 0, to: page.count, by: cols).map { Array(page[$0..<min($0 + cols, page.count)]) }
                let rowCount = max(1, rows.count)
                let h = (geo.size.height - spacing * CGFloat(rowCount + 1)) / CGFloat(rowCount)
                VStack(spacing: spacing) {
                    ForEach(rows.indices, id: \.self) { r in
                        HStack(spacing: spacing) {
                            ForEach(rows[r]) { s in
                                cell(s, zoomed: false)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: max(80, h))
                                    .matchedGeometryEffect(id: s.id, in: zoom)
                            }
                        }
                    }
                }
                .padding(spacing)
                .id(controller.page)
            }
        }
        .clipped()
    }

    private var emptyRoom: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text(NSLocalizedString("This room is empty", comment: "room stage"))
                .font(.system(size: 15, weight: .semibold))
            Text(NSLocalizedString("Drag sessions onto the room in the sidebar, or start one here.", comment: "room stage"))
                .foregroundStyle(.secondary)
            Button(NSLocalizedString("New Session", comment: "room stage"), action: controller.onNewSession)
                .buttonStyle(.borderedProminent)
        }
    }

    // MARK: Zoom

    private func zoomed(_ s: AgentSession) -> some View {
        cell(s, zoomed: true)
            .matchedGeometryEffect(id: s.id, in: zoom)
            .padding(10)
    }

    /// Zoom a cell in (or back out with nil), keeping its chat out of the
    /// animation (see `zoomMoving`).
    private func setZoom(_ id: UUID?) {
        guard id != controller.zoomedID else { return }
        let moving = id ?? controller.zoomedID
        zoomMoving = moving
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86), completionCriteria: .logicallyComplete) {
            controller.zoomedID = id
        } completion: {
            if zoomMoving == moving { zoomMoving = nil }
        }
    }

    private func toggleZoom(_ s: AgentSession, at point: CGPoint) {
        controller.focus(s.id)
        controller.target = .focused
        let zoomingIn = controller.zoomedID != s.id
        controller.zoomOrigin = point
        wave = 0
        setZoom(zoomingIn ? s.id : nil)
        if zoomingIn {
            withAnimation(.easeOut(duration: 0.9)) { wave = 1 }
        } else {
            wave = 1
        }
    }

    // MARK: Cell

    private func cell(_ s: AgentSession, zoomed: Bool) -> some View {
        let focused = controller.focusedID == s.id
        let addressed = focused && controller.target == .focused
        return VStack(spacing: 0) {
            cellTitle(s, zoomed: zoomed)
            Divider()
            Group {
                if zoomMoving == s.id {
                    movingPlaceholder(s)
                } else if let m = controller.models[s.id] {
                    // Delegations only where a cell has the room for them.
                    BeautifiedSessionView(model: m, parts: .transcript,
                                          delegations: zoomed || controller.layout.size == 1)
                        // B53: a cell's transcript scrolls under its title
                        // bar; the line cut at the edge read as broken text.
                        // Fade the top few points instead of a hard cut.
                        .overlay(alignment: .top) {
                            LinearGradient(colors: [Color.platformWindowBackground,
                                                    Color.platformWindowBackground.opacity(0)],
                                           startPoint: .top, endPoint: .bottom)
                                .frame(height: 16)
                                .allowsHitTesting(false)
                        }
                } else {
                    restingCell(s)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(focused ? accent.opacity(addressed ? 0.9 : 0.4) : Color.primary.opacity(0.07),
                          lineWidth: focused ? 1.5 : 1))
        .shadow(color: (addressed ? accent : .black).opacity(addressed ? 0.22 : 0.06),
                radius: addressed ? 14 : 5, y: addressed ? 4 : 2)
        .simultaneousGesture(TapGesture().onEnded {
            controller.focus(s.id)
            controller.target = .focused
        })
    }

    private func cellTitle(_ s: AgentSession, zoomed: Bool) -> some View {
        let model = controller.listModel
        return HStack(spacing: 8) {
            AgentAvatar(tool: s.tool, size: 18, status: SessionHome.dot(for: s, in: model))
            Text(SessionHome.distinctTitle(s, among: controller.members, in: model))
                .font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
            if let nick = s.nickname {
                // Whole, on one line: the title truncates first (it wrapped
                // to "@homebr / idge" in a narrow cell).
                Text("@" + nick).font(.system(size: 11, design: .monospaced)).foregroundStyle(accent)
                    .lineLimit(1)
                    .fixedSize()
            }
            // Live states as a tinted chip; a stopped cell says it in its bar.
            let bucket = SessionHome.bucket(for: s, in: model)
            if controller.models[s.id] != nil, bucket == .working || bucket == .needsYou {
                Text(SessionHome.statusLine(for: s, in: model))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(bucket.tint)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(bucket.tint.opacity(0.14)))
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 4)
            Menu {
                Button(NSLocalizedString("Open as Session", comment: "room cell")) { controller.onOpenSession(s.id) }
                Button(s.nickname == nil ? NSLocalizedString("Nickname…", comment: "room cell")
                                         : String(format: NSLocalizedString("Nickname: @%@…", comment: "room cell"), s.nickname!)) {
                    nicknameFor = s
                }
                Button(NSLocalizedString("Remove from Room", comment: "room cell")) { controller.onRemoveFromRoom(s.id) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            Image(systemName: zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        // On the bar itself (a handler behind its contents never fires),
        // measured in the stage's space for the shockwave's origin.
        .onTapGesture(coordinateSpace: .named("roomStage")) { location in
            toggleZoom(s, at: location)
        }
        .help(zoomed ? NSLocalizedString("Back to the whole room", comment: "room cell")
                     : NSLocalizedString("Zoom in", comment: "room cell"))
    }

    /// What a cell shows while a zoom moves it: nothing to lay out.
    private func movingPlaceholder(_ s: AgentSession) -> some View {
        ZStack {
            Color(nsColor: .textBackgroundColor)
            AgentAvatar(tool: s.tool, size: 30).opacity(0.25)
        }
    }

    /// A stopped member: its conversation, faded, under a floating bar
    /// that says so and picks it back up.
    @ViewBuilder
    private func restingCell(_ s: AgentSession) -> some View {
        let bucket = SessionHome.bucket(for: s, in: controller.listModel)
        if s.isLaunching {
            VStack(spacing: 10) {
                ProgressView()
                Text(NSLocalizedString("Starting…", comment: "room cell")).foregroundStyle(.secondary)
            }
        } else {
            ZStack(alignment: .bottom) {
                Group {
                    if let items = controller.resting[s.id], !items.isEmpty {
                        // Eager (a tail of 40 at most): the bottom anchor
                        // lands exactly, the last line clear of the bar.
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                TranscriptRowsView(items: items)
                            }
                            .environment(\.changesSessionID, s.id)
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                            .padding(.bottom, 76)
                        }
                        .defaultScrollAnchor(.bottom)
                    } else if let msg = s.openingMessage, !msg.isEmpty {
                        VStack(alignment: .leading) {
                            TranscriptItemView(item: TranscriptItem(id: 0, kind: .userText(msg), timestamp: nil))
                            Spacer(minLength: 0)
                        }
                        .padding(16)
                    } else {
                        AgentAvatar(tool: s.tool, size: 34).opacity(0.18)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .opacity(0.55)
                .saturation(0.3)
                LinearGradient(colors: [Color(nsColor: .textBackgroundColor).opacity(0),
                                        Color(nsColor: .textBackgroundColor)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 70)
                    .allowsHitTesting(false)
                restingBar(s, bucket)
            }
            .onAppear { controller.loadResting(s) }
        }
    }

    private func restingBar(_ s: AgentSession, _ bucket: SessionBucket) -> some View {
        // Whole-row alternatives, widest first: the hint goes before the
        // button's label, the label before the button — a squeezed HStack
        // still wrapped "Resum/e" with per-piece fixedSize/ViewThatFits.
        ViewThatFits(in: .horizontal) {
            restingRow(s, bucket, hint: true, label: true)
            restingRow(s, bucket, hint: false, label: true)
            restingRow(s, bucket, hint: false, label: false)
        }
        .padding(.leading, 12).padding(.trailing, 5).padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .padding(12)
    }

    private func restingRow(_ s: AgentSession, _ bucket: SessionBucket,
                            hint: Bool, label: Bool) -> some View {
        HStack(spacing: 8) {
            // Ended or asleep, both "Paused": a message picks either up.
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Text(bucket.title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
            if hint {
                Text(NSLocalizedString("a message picks it up", comment: "room cell"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Button {
                controller.onResume(s.id)
            } label: {
                Group {
                    if label {
                        Label(NSLocalizedString("Resume", comment: "room cell"), systemImage: "play.fill")
                    } else {
                        Image(systemName: "play.fill")
                    }
                }
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(accent.gradient))
            }
            .buttonStyle(.plain)
            .help(NSLocalizedString("Resume", comment: "room cell"))
            .accessibilityLabel(NSLocalizedString("Resume", comment: "room cell"))
        }
    }

    // MARK: Switchboard dock + the one composer

    /// Under the grid: the Switchboard dock and the composer — at 1×1 only the
    /// composer (the Switchboard is a tab there).
    @ViewBuilder
    private var dock: some View {
        if singleLayout { composerBar } else { dockStack }
    }

    private var dockStack: some View {
        let sb = controller.switchboard
        let paused = sb.map { controller.models[$0.id] == nil && !$0.isLaunching } ?? false
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.rays").foregroundStyle(accent)
                Text(NSLocalizedString("Switchboard", comment: "room dock"))
                    .font(.system(size: 12, weight: .semibold))
                if paused, let sb {
                    // Paused: said in this one line, no second strip.
                    Text(NSLocalizedString("Paused — your next message picks it up", comment: "room dock"))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Button(NSLocalizedString("Resume", comment: "room cell")) { controller.onResume(sb.id) }
                        .controlSize(.small)
                } else {
                    Text(NSLocalizedString("keeps track of this room's sessions", comment: "room dock"))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if controller.zoomedID == nil { dockOpen.toggle() } else { dockPeek.toggle() }
                    }
                } label: {
                    Image(systemName: dockShown ? "chevron.down" : "chevron.up")
                }
                .buttonStyle(.borderless)
                .help(dockShown ? NSLocalizedString("Fold the Switchboard", comment: "room dock")
                               : NSLocalizedString("Show the Switchboard", comment: "room dock"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04))
            .overlay(alignment: .top) {
                // Drag the dock's edge to resize it.
                Rectangle().fill(Color.clear).frame(height: 6)
                    .contentShape(Rectangle())
                    .gesture(DragGesture().onChanged { v in
                        dockHeight = min(560, max(120, dockHeight - v.translation.height))
                    })
                    .onHover { inside in
                        if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }
            }
            if paused {
                EmptyView()   // the header line says it all
            } else if dockShown {
                Group {
                    if zoomMoving != nil {
                        Color.clear   // folding / unfolding with a zoom: nothing to lay out
                    } else {
                        switchboardBody
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: dockHeight)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            composerBar
        }
        .onChange(of: controller.zoomedID) { _, _ in dockPeek = false }
    }

    /// At 1×1: the Switchboard full-size, as its own tab.
    private var switchboardPane: some View {
        let sb = controller.switchboard
        let paused = sb.map { controller.models[$0.id] == nil && !$0.isLaunching } ?? false
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.rays").foregroundStyle(accent)
                Text(NSLocalizedString("Switchboard", comment: "room dock"))
                    .font(.system(size: 12.5, weight: .semibold))
                Text(NSLocalizedString("keeps track of this room's sessions", comment: "room dock"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            Group {
                if paused, let sb {
                    VStack(spacing: 8) {
                        Image(systemName: "pause.circle").font(.system(size: 22, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text(NSLocalizedString("Paused — your next message picks it up", comment: "room dock"))
                            .foregroundStyle(.secondary)
                        Button(NSLocalizedString("Resume", comment: "room cell")) { controller.onResume(sb.id) }
                    }
                } else {
                    switchboardBody
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(accent.opacity(0.4), lineWidth: 1.5))
        .padding(12)
    }

    /// The Switchboard's chat, or what stands in for it (starting, asleep, none yet).
    @ViewBuilder
    private var switchboardBody: some View {
        let sb = controller.switchboard
                    if let sb, let m = controller.models[sb.id] {
                        BeautifiedSessionView(model: m, parts: .transcript)
                            .simultaneousGesture(TapGesture().onEnded { controller.target = .switchboard })
                    } else if let sb, sb.isLaunching {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(NSLocalizedString("The room's Switchboard is starting…", comment: "room dock"))
                                .foregroundStyle(.secondary)
                        }
                    } else if let sb {
                        // Asleep or ended (its machine went down): wake it.
                        VStack(spacing: 8) {
                            Image(systemName: "pause.circle").font(.system(size: 22, weight: .light))
                                .foregroundStyle(.tertiary)
                            Button(NSLocalizedString("Resume", comment: "room cell")) { controller.onResume(sb.id) }
                        }
                    } else {
                        VStack(spacing: 8) {
                            Text(NSLocalizedString("Ask about everything in this room at once — what's stuck, what's done — or have it answer and start sessions for you.", comment: "room dock"))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 520)
                            Button(NSLocalizedString("Start the Room's Switchboard", comment: "room dock"),
                                   action: controller.startSwitchboard)
                                .buttonStyle(.borderedProminent)
                        }
                    }
    }

    /// The room's one composer, full width, with a "To" token above it:
    /// the target's avatar + name; a click opens a searchable picker.
    private var composerBar: some View {
        let focused = controller.focusedID.flatMap { id in controller.members.first { $0.id == id } }
        let toSwitchboard = controller.target == .switchboard || focused == nil
        let name = toSwitchboard ? NSLocalizedString("Switchboard", comment: "room composer target")
                                 : (focused?.title ?? "")
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(NSLocalizedString("To", comment: "room composer target"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                Button { pickingTarget.toggle() } label: {
                    HStack(spacing: 6) {
                        if toSwitchboard {
                            SwitchboardGlyph(accent: accent, size: 16)
                        } else if let focused {
                            AgentAvatar(tool: focused.tool, size: 16,
                                        status: SessionHome.dot(for: focused, in: controller.listModel))
                        }
                        Text(name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                            .frame(maxWidth: 220, alignment: .leading)
                            .fixedSize(horizontal: true, vertical: false)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 4)
                    .padding(.trailing, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(accent.opacity(pickingTarget ? 0.18 : 0.10)))
                    .overlay(Capsule().strokeBorder(accent.opacity(0.25), lineWidth: 0.5))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $pickingTarget, arrowEdge: .top) {
                    RoomTargetPicker(controller: controller, accent: accent) { pickingTarget = false }
                }
                .help(NSLocalizedString("Who this message goes to — the room's Switchboard, or the session you clicked", comment: "room composer target"))
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            Group {
                if let m = controller.targetModel {
                    BeautifiedSessionView(model: m, parts: .composer, placeholder: String(
                        format: NSLocalizedString("Message %@… (or drop files)", comment: "beautified composer"),
                        toSwitchboard ? NSLocalizedString("the Switchboard", comment: "room composer target") : name))
                        .id(ObjectIdentifier(m))   // a fresh composer per target
                } else if let asleep = toSwitchboard ? controller.switchboard : focused {
                    // Not running: the message wakes it and it carries on.
                    // "@" offers who it can ask, as its live chat would.
                    let rows = wakeMentionRows(for: asleep)
                    if !rows.isEmpty {
                        SlashCommandPalette(
                            commands: rows,
                            agentName: NSLocalizedString("sessions you can ask", comment: "mention palette"),
                            highlighted: min(wakeMentionIndex, rows.count - 1),
                            onPick: { completeWakeMention($0, for: asleep) },
                            onHover: { wakeMentionIndex = $0 },
                            prefix: "@",
                            title: NSLocalizedString("Sessions", comment: "mention palette"))
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                    }
                    ChatComposer(
                        placeholder: String(format: NSLocalizedString("Message %@ — it wakes up and carries on…",
                                                                      comment: "room composer: asleep target"),
                                            toSwitchboard ? NSLocalizedString("the Switchboard", comment: "room composer target") : name),
                        text: $wakeDraft,
                        accent: accent,
                        onKey: { handleWakeMentionKey($0, for: asleep) },
                        onSend: {
                            let text = wakeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            controller.backend.wake(asleep, with: text)
                            wakeDraft = ""
                        })
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                } else {
                    Text(NSLocalizedString("Start the room's Switchboard to ask it about everything here.", comment: "room composer"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 18)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .background(Color.platformWindowBackground)
        .overlay(alignment: .top) { Divider().opacity(0.5) }
        .onAppear { if controller.switchboard == nil { controller.target = .focused } }
        .onChange(of: wakeDraft) { _, _ in wakeMentionIndex = 0 }
    }

    private func wakeMentionRows(for s: AgentSession) -> [SlashCommand] {
        guard let q = PeerMentionCompletion.query(in: wakeDraft) else { return [] }
        return PeerMentionCompletion.paletteRows(q, in: controller.backend.peerMentions(for: s))
    }

    private func completeWakeMention(_ c: SlashCommand, for s: AgentSession) {
        // A session without a nickname gets the proposed one now, so the
        // "@name" typed is one the agent can resolve.
        if let peer = controller.backend.peerMentions(for: s).first(where: { $0.nick == c.name }), !peer.assigned {
            controller.backend.assignNickname(peer.sessionID, peer.nick)
        }
        wakeDraft = PeerMentionCompletion.complete(wakeDraft, with: c.name)
        wakeMentionIndex = 0
    }

    /// The palette's keys, before the field acts on them. False = the field's own.
    private func handleWakeMentionKey(_ key: ComposerKey, for s: AgentSession) -> Bool {
        let rows = wakeMentionRows(for: s)
        guard !rows.isEmpty else { return false }
        switch key {
        case .up: wakeMentionIndex = max(0, wakeMentionIndex - 1)
        case .down: wakeMentionIndex = min(rows.count - 1, wakeMentionIndex + 1)
        case .tab, .enter: completeWakeMention(rows[min(wakeMentionIndex, rows.count - 1)], for: s)
        case .escape: wakeDraft = PeerMentionCompletion.dismiss(wakeDraft); wakeMentionIndex = 0
        }
        return true
    }
}

// MARK: - Pieces

/// A tab: at 1×1 the session itself (avatar, title, status); on bigger
/// grids a page — its sessions' avatars stacked, the first titles.
private struct RoomTab: View {
    let page: [AgentSession]
    let index: Int
    let single: Bool
    let selected: Bool
    let model: SessionListModel
    let accent: Color
    let action: () -> Void
    @State private var hovering = false

    private var label: String {
        if single { return page.first?.title ?? "" }
        let names = page.prefix(2).map { Self.short($0.title) }
        let more = page.count - names.count
        return names.joined(separator: ", ") + (more > 0 ? " +\(more)" : "")
    }

    private static func short(_ t: String) -> String {
        t.count > 18 ? String(t.prefix(17)) + "…" : t
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if single, let s = page.first {
                    AgentAvatar(tool: s.tool, size: 16, status: SessionHome.dot(for: s, in: model))
                } else {
                    // Overlapping avatars, like a group chat's.
                    HStack(spacing: -5) {
                        ForEach(page.prefix(4)) { s in
                            AgentAvatar(tool: s.tool, size: 15, status: SessionHome.dot(for: s, in: model))
                                .overlay(RoundedRectangle(cornerRadius: 4)
                                    .strokeBorder(Color.platformWindowBackground, lineWidth: 1))
                        }
                    }
                }
                Text(label)
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                    .frame(maxWidth: single ? 200 : 260, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? Color(nsColor: .controlBackgroundColor)
                                   : (hovering ? Color.primary.opacity(0.05) : .clear))
                    .shadow(color: .black.opacity(selected ? 0.10 : 0), radius: 2, y: 1)
            }
            .overlay(alignment: .bottom) {
                if selected {
                    Capsule().fill(accent).frame(height: 2).padding(.horizontal, 10).offset(y: 4)
                }
            }
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(page.map(\.title).joined(separator: "\n"))
    }
}

/// The Switchboard's tab at 1×1, in front of the sessions' own.
private struct SwitchboardTab: View {
    let selected: Bool
    let dot: AgentStatus?
    let accent: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: "wand.and.rays")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 16, height: 16)
                    if let dot { AgentStatusDot(status: dot).scaleEffect(0.8).offset(x: 2, y: 2) }
                }
                Text(NSLocalizedString("Switchboard", comment: "room dock"))
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? Color(nsColor: .controlBackgroundColor)
                                   : (hovering ? Color.primary.opacity(0.05) : .clear))
                    .shadow(color: .black.opacity(selected ? 0.10 : 0), radius: 2, y: 1)
            }
            .overlay(alignment: .bottom) {
                if selected {
                    Capsule().fill(accent).frame(height: 2).padding(.horizontal, 10).offset(y: 4)
                }
            }
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(NSLocalizedString("The room's Switchboard", comment: "room tab"))
    }
}

/// A layout's little grid of cells.
private struct GridGlyph: View {
    let cols: Int
    let rows: Int
    let on: Bool
    let accent: Color

    var body: some View {
        VStack(spacing: 1.5) {
            ForEach(0..<rows, id: \.self) { _ in
                HStack(spacing: 1.5) {
                    ForEach(0..<cols, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 1.2)
                            .fill(on ? accent : Color.secondary.opacity(0.55))
                    }
                }
            }
        }
        .frame(width: 14, height: 11)
    }
}

/// The Switchboard's mark: the wand on the room's tint.
private struct SwitchboardGlyph: View {
    let accent: Color
    var size: CGFloat = 26

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28)
            .fill(accent.gradient)
            .frame(width: size, height: size)
            .overlay(Image(systemName: "wand.and.rays")
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundStyle(.white))
    }
}

/// The "To" picker: search, the Switchboard pinned on top, then every
/// session in the room with its avatar, status and folder.
private struct RoomTargetPicker: View {
    let controller: RoomStageController
    let accent: Color
    let done: () -> Void
    @State private var query = ""
    @State private var hovered: String?
    @FocusState private var searching: Bool

    private struct Row: Identifiable {
        let id: String
        let session: AgentSession?
        let title: String
        let subtitle: String
    }

    private var rows: [Row] {
        let model = controller.listModel
        var out = [Row(id: "switchboard", session: nil,
                       title: NSLocalizedString("Switchboard", comment: "room composer target"),
                       subtitle: NSLocalizedString("The whole room at once", comment: "room composer target"))]
        for s in controller.members {
            var sub = SessionHome.statusLine(for: s, in: model)
            if let nick = s.nickname { sub = "@\(nick) · " + sub }
            out.append(Row(id: s.id.uuidString, session: s, title: s.title, subtitle: sub))
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return out }
        return out.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.subtitle.localizedCaseInsensitiveContains(q) }
    }

    private var selectedID: String {
        controller.target == .switchboard ? "switchboard" : (controller.focusedID?.uuidString ?? "switchboard")
    }

    private func pick(_ id: String) {
        if id == "switchboard" {
            controller.target = .switchboard
        } else if let uuid = UUID(uuidString: id) {
            controller.focus(uuid)
            controller.reveal(uuid)
            controller.target = .focused
        }
        done()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(NSLocalizedString("Send to…", comment: "room composer target"), text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onSubmit { if let first = rows.first { pick(first.id) } }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(rows) { r in row(r) }
                    if rows.isEmpty {
                        Text(NSLocalizedString("No match", comment: "room composer target"))
                            .font(.system(size: 12)).foregroundStyle(.secondary).padding(14)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 340)
        }
        .frame(width: 320)
        .onAppear { searching = true }
    }

    private func row(_ r: Row) -> some View {
        let selected = r.id == selectedID
        let live = r.session.map { controller.models[$0.id] != nil } ?? (controller.switchboard != nil)
        return Button { pick(r.id) } label: {
            HStack(spacing: 10) {
                if let s = r.session {
                    AgentAvatar(tool: s.tool, size: 26, status: SessionHome.dot(for: s, in: controller.listModel))
                } else {
                    SwitchboardGlyph(accent: accent, size: 26)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text(r.subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(accent)
                }
            }
            .opacity(live ? 1 : 0.55)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(hovered == r.id ? Color.primary.opacity(0.07)
                                      : (selected ? accent.opacity(0.10) : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? r.id : (hovered == r.id ? nil : hovered) }
    }
}
#endif


/// The room timeline window: one lane per member, from the chats' live
/// timelines (the Switchboard too).
struct RoomTimelineWindow: View {
    let controller: RoomStageController
    var body: some View {
        let store = SessionTimelineStore.shared
        let sessions = controller.allMembers + [controller.switchboard].compactMap { $0 }
        RoomTimelineView(lanes: sessions.map {
            RoomTimelineView.Lane(id: $0.id, title: $0.title, tool: $0.tool,
                                  timeline: store.timeline($0.id) ?? SessionTimeline(turns: []),
                                  nickname: $0.nickname.flatMap { $0.isEmpty ? nil : $0 })
        })
    }
}
