import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Rooms of sessions, here and on attached machines.

extension ACAppDelegate {
    // MARK: Rooms — one implementation for the window and remote clients

    /// A new room (named, made unique), with these sessions moved in.
    @discardableResult
    func roomCreate(name: String, sessions: [UUID] = []) -> AgentRoom {
        let r = agentRoomStore.create(name: name)
        for id in sessions { roomMove(id, to: r.id) }
        return r
    }

    /// Into a room, or out of any (nil). A Switchboard never moves. An
    /// attached machine's session too: its room is kept here, not on the
    /// machine (see machineSessionRooms).
    func roomMove(_ sid: UUID, to room: UUID?) {
        guard let s = sessionRecord(sid), !s.isSwitchboard,
              room == nil || agentRoomStore.room(room) != nil else { return }
        setRoom(sid, room)
    }

    /// One session dropped on another: into the other's room, or a new room
    /// (named after it) holding both. The room's id.
    func roomGroup(dragged: UUID, onto: UUID) -> UUID? {
        guard let target = sessionRecord(onto), let moved = sessionRecord(dragged),
              !target.isSwitchboard, !moved.isSwitchboard, dragged != onto else { return nil }
        if let rid = target.roomID, agentRoomStore.room(rid) != nil {
            roomMove(dragged, to: rid)
            return rid
        }
        let base = target.nickname.map { "@" + $0 } ?? target.title
        let name = base.count > 32 ? String(base.prefix(31)) + "…" : base
        return roomCreate(name: name, sessions: [onto, dragged]).id
    }

    /// The room goes; its sessions stay (back in the list), its Switchboard
    /// is archived.
    func roomUngroup(_ id: UUID) {
        for s in allSessionRecords where s.roomID == id {
            if s.isSwitchboard { agentSessionEngine.archive(s.id) }
            setRoom(s.id, nil)
        }
        agentRoomStore.remove(id)
    }

    /// Put the room away with every session in it (and its Switchboard),
    /// like archiving a session: agents end, conversations stay readable.
    func roomArchive(_ id: UUID) {
        for s in allSessionRecords where s.roomID == id && !s.isDeleted && !s.isArchived {
            sessionAction(s.id, "archive")
        }
        agentRoomStore.setArchived(id, true)
    }

    /// Bring an archived room back, with its sessions.
    func roomUnarchive(_ id: UUID) {
        for s in allSessionRecords where s.roomID == id && s.isArchived && !s.isDeleted {
            sessionAction(s.id, "unarchive")
        }
        agentRoomStore.setArchived(id, false)
    }

    /// Delete the room and every session in it (its Switchboard too).
    func roomDelete(_ id: UUID) {
        for s in allSessionRecords where s.roomID == id && !s.isDeleted {
            sessionAction(s.id, "delete")
            if machine(forSession: s.id) != nil { setRoom(s.id, nil) }
        }
        agentRoomStore.remove(id)
    }

    /// A session's room, wherever the session lives.
    private func setRoom(_ sid: UUID, _ room: UUID?) {
        if let m = machine(forSession: sid) {
            machineSessionRooms[sid] = room
            saveMachineSessionRooms()
            m.sessionStore.mutate(sid) { $0.roomID = room }   // at once; the next poll agrees
            refreshHomeSessions()
            ACAutomationServer.noteMutation()
            return
        }
        agentSessionStore.mutate(sid) { $0.roomID = room }
    }

    /// A session just started on an attached machine, into `room` (the
    /// room's "Add to Room"): recorded here at once — the machine's mirror
    /// may not list the session yet; the next poll stamps it.
    func assignMachineRoom(_ sid: UUID, _ room: UUID?) {
        guard let room, agentRoomStore.room(room) != nil else { return }
        machineSessionRooms[sid] = room
        saveMachineSessionRooms()
        for m in attachedMachines.values where m.sessionStore.session(sid) != nil {
            m.sessionStore.mutate(sid) { $0.roomID = room }
        }
        refreshHomeSessions()
        ACAutomationServer.noteMutation()
    }

    /// A review action on an attached machine's session: sent to the Mac,
    /// and applied to the mirror at once so the window doesn't wait a poll.
    /// False when the session isn't on an attached machine.
    func machineReview(_ id: UUID, _ body: [String: Any], _ mirror: (inout AgentSession) -> Void) -> Bool {
        guard let m = machine(forSession: id) else { return false }
        m.hostSessionCommand(id, "review", body)
        m.sessionStore.mutate(id, mirror)
        refreshHomeSessions()
        return true
    }

    /// archive / unarchive / delete, on this host's engine or the machine's.
    private func sessionAction(_ sid: UUID, _ action: String) {
        if let m = machine(forSession: sid) { m.hostSessionCommand(sid, action, [:]); return }
        switch action {
        case "archive": agentSessionEngine.archive(sid)
        case "unarchive": agentSessionEngine.unarchive(sid)
        case "delete": agentSessionEngine.delete(sid)
        default: break
        }
    }

    // MARK: Rooms of attached machines' sessions

    var machineSessionRoomsURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BromureAC/machine-session-rooms.json")
    }

    private func saveMachineSessionRooms() {
        // Rooms that no longer exist drop out.
        let live = Set(agentRoomStore.rooms.map(\.id))
        machineSessionRooms = machineSessionRooms.filter { live.contains($0.value) }
        let d = Dictionary(uniqueKeysWithValues: machineSessionRooms.map { ($0.key.uuidString, $0.value.uuidString) })
        if let data = try? JSONEncoder().encode(d) { try? data.write(to: machineSessionRoomsURL, options: .atomic) }
    }

    /// The /agent-rooms verbs a remote client drives.
    func roomCommand(_ id: UUID?, _ action: String, _ body: [String: Any]) -> [String: Any] {
        func uuid(_ k: String) -> UUID? { (body[k] as? String).flatMap(UUID.init(uuidString:)) }
        switch (id, action) {
        case (nil, "create"):
            let ids = ((body["sessions"] as? [String]) ?? []).compactMap(UUID.init(uuidString:))
            return ["ok": true, "id": roomCreate(name: (body["name"] as? String) ?? "", sessions: ids).id.uuidString]
        case (nil, "move"):
            guard let sid = uuid("session") else { return ["error": "session required"] }
            roomMove(sid, to: uuid("room"))
            return ["ok": true]
        case (nil, "group"):
            guard let a = uuid("dragged"), let b = uuid("onto"), let rid = roomGroup(dragged: a, onto: b)
            else { return ["error": "those sessions can't share a room"] }
            return ["ok": true, "id": rid.uuidString]
        case (let rid?, _) where agentRoomStore.room(rid) == nil:
            return ["error": "unknown room"]
        case (let rid?, "rename"):
            agentRoomStore.rename(rid, to: (body["name"] as? String) ?? "")
            return ["ok": true]
        case (let rid?, "color"):
            guard let hex = body["hex"] as? String else { return ["error": "hex required"] }
            agentRoomStore.setColor(rid, hex)
            return ["ok": true]
        case (let rid?, "layout"):
            agentRoomStore.setLayout(rid, (body["layout"] as? String).flatMap(RoomLayout.init)?.string)
            return ["ok": true]
        case (let rid?, "delete"):
            roomDelete(rid)
            return ["ok": true]
        case (let rid?, "ungroup"):
            roomUngroup(rid)
            return ["ok": true]
        case (let rid?, "archive"):
            roomArchive(rid)
            return ["ok": true]
        case (let rid?, "unarchive"):
            roomUnarchive(rid)
            return ["ok": true]
        case (let rid?, "switchboard"):
            guard let room = agentRoomStore.room(rid),
                  let sid = switchboardEngine.ensureSwitchboard(room: room, remotely: true)
            else { return ["error": "no workspace to run the Switchboard in"] }
            return ["ok": true, "id": sid.uuidString]
        default:
            return ["error": "unknown room action"]
        }
    }

    /// E2E hooks for rooms (POST /debug/fatclient, no host needed):
    /// room-create {name, sessions:[id]} · room-show {room} ·
    /// room-zoom {session} (nil/absent = back) · room-focus {session} ·
    /// room-delete {room} · room-list.
    func roomDebug(_ action: String, _ p: [String: Any]) -> [String: Any] {
        let w = ensureUnifiedWindow()
        func uuid(_ k: String) -> UUID? { (p[k] as? String).flatMap(UUID.init(uuidString:)) }
        switch action {
        case "policy-drawer":
            // This Mac's window (no host given): pick the workspace, then the shield.
            if let id = uuid("workspace") { w.select(profileID: id) }
            return w.debugPolicyDrawer(p)
        case "room-create":
            let r = roomCreate(name: (p["name"] as? String) ?? "",
                               sessions: ((p["sessions"] as? [String]) ?? []).compactMap(UUID.init(uuidString:)))
            w.showRoom(r.id)
            return ["ok": true, "room": r.id.uuidString, "name": r.name]
        case "room-show":
            guard let id = uuid("room") else { return ["error": "room?"] }
            w.showRoom(id)
            return ["ok": w.listModel.selectedRoomID == id]
        case "room-zoom", "room-focus":
            guard let c = w.debugRoomController else { return ["error": "no room on stage"] }
            let id = uuid("session")
            if action == "room-focus" { c.focus(id) } else {
                if let id { c.focus(id) }
                withAnimation(.spring(response: 0.46, dampingFraction: 0.84)) { c.zoomedID = id }
            }
            return ["ok": true, "focus": c.focusedID?.uuidString ?? "", "zoomed": c.zoomedID?.uuidString ?? "",
                    "models": c.models.count, "members": c.members.count,
                    "filesProfile": w.listModel.roomFocusProfileID?.uuidString ?? ""]
        case "room-layout", "room-page":
            guard let c = w.debugRoomController else { return ["error": "no room on stage"] }
            if action == "room-layout", let l = (p["layout"] as? String).flatMap(RoomLayout.init) { c.setLayout(l) }
            if action == "room-page", let n = p["page"] as? Int { c.show(page: n) }
            return ["ok": true, "layout": c.layout.string, "page": c.page, "pages": c.pages.count]
        case "room-delete":
            guard let id = uuid("room") else { return ["error": "room?"] }
            if w.listModel.selectedRoomID == id { w.clearRoom() }
            roomUngroup(id)   // test cleanup: the sessions stay
            return ["ok": true]
        case "session-surface":
            return w.debugSessionSurface
        case "sidebar-folds":
            // {machines?, native?}: fold/unfold the sidebar's machine sections.
            if let m = p["machines"] as? Bool { w.listModel.machinesExpanded = m }
            if let n = p["native"] as? Bool { w.listModel.nativeExpanded = n }
            return ["ok": true, "machineIDs": w.listModel.machineIDs.map(\.uuidString)]
        case "sidebar-search":
            // Type into the sidebar's search (content matches included).
            w.listModel.sidebarFilter = p["text"] as? String ?? ""
            let q = w.listModel.sidebarFilter
            let hits = TranscriptSearchIndex.shared.matches(q)
            return ["ok": true, "indexed": TranscriptSearchIndex.shared.entries.count,
                    "contentHits": hits.map { ["id": $0.key.uuidString, "snippet": $0.value] }]
        case "select-session":
            guard let id = uuid("session") else { return ["error": "session?"] }
            w.selectSession(id)
            if let q = p["find"] as? String {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    NotificationCenter.default.post(name: .bromureFindInChat, object: q)
                }
            }
            return ["ok": true]
        case "activity-open":
            ActivityGroupView.startOpen = p["open"] as? Bool ?? true
            return ["ok": true]
        // Branch sessions: the sheet, and the steps its buttons take.
        case "branch-sheet":
            guard let id = uuid("session") else { return ["error": "session?"] }
            w.selectSession(id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { w.listModel.newBranchRequest = id }
            return ["ok": true]
        case "branch-start":
            guard let id = uuid("session") else { return ["error": "session?"] }
            let tool = (p["tool"] as? String).flatMap(Profile.Tool.init(rawValue:))
                ?? agentSessionStore.session(id)?.tool ?? .claude
            guard let nid = agentSessionEngine.startWorktree(
                from: id, name: p["name"] as? String ?? "", tool: tool,
                message: p["message"] as? String, initGit: p["initGit"] as? Bool ?? false,
                base: p["base"] as? String)
            else { return ["error": "can't branch that session"] }
            w.selectSession(nid)
            return ["ok": true, "id": nid.uuidString]
        case "branch-merge":
            guard let id = uuid("session") else { return ["error": "session?"] }
            agentSessionEngine.mergeBranch(id, into: p["into"] as? String, squash: p["squash"] as? Bool ?? false,
                                           removeAfter: p["removeAfter"] as? Bool ?? true)
            return ["ok": true]
        case "branch-request":
            // What worktree_merge does.
            guard let id = uuid("session") else { return ["error": "session?"] }
            let engine = agentSessionEngine
            Task { _ = await engine.requestMerge(id, into: nil, squash: false, askedBy: id) }
            return ["ok": true]
        case "branch-archive", "branch-delete", "branch-discard":
            // The window's own handlers — alerts included.
            guard let id = uuid("session") else { return ["error": "session?"] }
            w.debugBranchAction(action, id)
            return ["ok": true]
        case "review-open":
            // {session, files?}: the review window, narrowed like a turn's line.
            guard let id = uuid("session") else { return ["error": "session?"] }
            sessionReviews.open(sessionID: id, files: p["files"] as? [String])
            return ["ok": true]
        case "review-comment":
            guard let id = uuid("session") else { return ["error": "session?"] }
            agentSessionEngine.addReviewComment(id, text: p["text"] as? String ?? "", file: p["file"] as? String,
                                                line: p["line"] as? Int)
            return ["ok": true, "comments": agentSessionStore.session(id)?.reviewComments?.count ?? 0]
        case "branch-state":
            guard let id = uuid("session"), let s = agentSessionStore.session(id) else { return ["error": "session?"] }
            var o: [String: Any] = ["title": s.title, "cwd": s.cwd, "branch": s.worktreeBranch ?? "",
                                    "parent": s.branchParent ?? "", "root": s.branchRoot ?? "",
                                    "archived": s.isArchived, "deleted": s.isDeleted,
                                    "summary": SessionHome.branchSummary(s) ?? "", "error": s.lastError ?? ""]
            if let m = s.branchMerge { o["merge"] = ["phase": m.phase.rawValue, "target": m.target, "detail": m.detail ?? ""] }
            return o
        case "appearance":
            // Screenshot hook: "dark", "light", or anything else = follow the system.
            switch p["mode"] as? String {
            case "dark":  NSApp.appearance = NSAppearance(named: .darkAqua)
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            default:      NSApp.appearance = nil
            }
            return ["ok": true]
        case "command-held":
            w.listModel.commandHeld = p["held"] as? Bool ?? true
            return ["ok": true]
        case "undo-toast":
            // Show the toast as an archive would (without archiving).
            w.debugToast(p["text"] as? String ?? "Archived “Example”")
            return ["ok": true]
        case "room-list":
            return ["rooms": agentRoomStore.rooms.map { r in
                ["id": r.id.uuidString, "name": r.name,
                 "members": RoomTally.members(r, in: agentSessionStore.sessions).map(\.id.uuidString)] as [String: Any]
            }, "sessions": agentSessionStore.sessions.filter { !$0.isDeleted && !$0.isArchived }.map {
                ["id": $0.id.uuidString, "title": $0.title, "room": $0.roomID?.uuidString ?? "",
                 "switchboard": $0.isSwitchboard, "window": $0.windowIndex ?? -1] as [String: Any]
            }]
        default:
            return ["error": "unknown room action"]
        }
    }
}
