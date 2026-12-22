import Foundation
import NIOConcurrencyHelpers

/// `vm run` (POST /vms) as macOS runs it: a workspace named or minted on the
/// fly, `-v` mounts as its shared folders, `--rm` workspaces deleted when
/// they stop; and the workspaces' shared folders as virtiofs shares.
extension Daemon {
    /// `POST /vms`: boot the workspace `profile` names (id, short id or
    /// name), or one minted from the template with `name`, `tool`, `auth`,
    /// `apiKey`, `memoryGB`; `mounts` (host paths) join its shared folders,
    /// up to the image's 8 slots; `rm` deletes it when it stops. The VM
    /// knobs (`machine`, `cpus`, `memoryGB`, `homeGB`) size a new one. 201
    /// `{id, shortId, name, tool, detached}`; a workspace id no workspace
    /// has is a 404 (deleted).
    // partial: no local-model download check (no MLX engine on Linux); always detached (a server has no pane)
    // @port ACAppDelegate.automationCreateVM(spec: [String:Any]) h=f93b4a5719e34c51 @7ee2cf483
    // @port ACAutomationServer.route(fd: Int32, method: String, path: String, bodyJSON: [String:Any], acceptGzip: Bool, stateDelta: Bool, testLoginUser: String?) / case ("POST", "/vms"): h=7a7b62405e4c0dbe @f127f8ab
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onCreateVM h=9d29b3b793c7eee4 @d3ebbda2
    func createVMRoute(_ body: JSONValue) async -> ControlResponse {
        let saved: Profile, existing: VMRecord?, minted: Bool
        switch vmRunWorkspace(body) {
        case .failure(let refusal): return refusal.response
        case .success(let w): (saved, existing, minted) = w
        }
        let store = profileStore

        // 4. Boot: a new workspace's VM, or the existing one's (a running one
        //    is already detached: nothing to do).
        let id = saved.id.uuidString.lowercased()
        var r: ControlResponse
        if let rec = existing {
            r = live[rec.id] != nil ? ControlResponse(200, ["status": "running"]) : await startUnlessHeld(rec, saved)
        } else {
            var vm: [String: JSONValue] = ["name": .string(saved.name)]
            for k in ["machine", "cpus", "memoryGB", "homeGB"] { vm[k] = body[k] }
            r = await createVM(.object(vm), id: id)
            // A new workspace whose VM didn't come about goes with it.
            if r.status >= 300, minted, body["rm"] != .bool(true) { try? store.delete(saved) }
        }
        guard r.status < 300 else {
            // A `--rm` workspace that never booted is over.
            await dropAbandonedEphemeral(saved.id)
            return r
        }
        return ControlResponse(201, ["id": .string(Self.wireID(id)), "shortId": .string(String(id.prefix(8))),
                                     "name": .string(saved.name), "tool": .string(saved.tool.rawValue),
                                     "detached": true])
    }

    /// `vm run`'s start of an existing workspace. A question holding the
    /// boot (a base-image upgrade, a compromise wipe) waits for its answer
    /// on every surface, as long as it takes: said at once (a 409), while
    /// the start goes on and boots once it's answered.
    // @port-skip linux-only: automationCreateVM's step 5 (see createVMRoute), the start raced against its question
    func startUnlessHeld(_ rec: VMRecord, _ profile: Profile) async -> ControlResponse {
        let outcome = NIOLockedValueBox<ControlResponse?>(nil)
        Task { let r = await self.start(rec); outcome.withLockedValue { $0 = r } }
        while true {
            if let r = outcome.withLockedValue({ $0 }) { return r }
            if launchQuestions.isUp(profile.id) {
                return .error(409, Self.startHeldByQuestion(profile.name), ["heldByQuestion": .bool(true)])
            }
            // A request gone (its client hung up): the start goes on without it.
            guard (try? await Task.sleep(nanoseconds: 50_000_000)) != nil else {
                return .error(503, "'\(profile.name)' is starting; the request was cancelled")
            }
        }
    }

    /// `vm run`'s answer for a start held by a question (`launchQuestions`).
    // partial: "this host" for "this Mac"
    // @port ACAppDelegate.static startHeldByQuestion(_: String) h=f779645cfae998f8 @7ee2cf483
    nonisolated static func startHeldByQuestion(_ name: String) -> String {
        "“\(name)” is waiting for an answer before it boots (a question in Bromure on this host or a "
            + "connected client: a newer base image, or a compromised disk). It starts once that's answered."
    }

    /// POST /vms's refusal before anything boots.
    struct VMRunRefusal: Error { let response: ControlResponse }

    /// POST /vms's workspace, saved (steps 1-3 of automationCreateVM): the
    /// one `profile` names, or one minted; its mounts added; a `--rm` one
    /// marked this daemon's. Its VM record when it has one already, and
    /// whether it was minted here.
    // @port-skip linux-only: automationCreateVM's steps before the boot (see createVMRoute), testable without booting
    func vmRunWorkspace(_ body: JSONValue) -> Result<(Profile, VMRecord?, Bool), VMRunRefusal> {
        let store = profileStore
        let ref = body["profile"]?.stringValue
        // 1. Resolve an existing workspace, or mint one on the fly.
        var profile: Profile
        var existing: VMRecord?
        var minted = false
        // A sign-in VM (its throwaway profile), a disk repair's rescue
        // machine: not workspaces to run, answered as unknown, before
        // anything is resolved (or saved) for them.
        if let ref, let rec = registry.findExact(ref), rec.registration == true || rec.rescueFor != nil {
            return .failure(VMRunRefusal(response: .error(404, "No workspace '\(ref)'", ["notFound": .bool(true)])))
        }
        if let ref, let (p, rec) = workspace(ref) {
            profile = p
            existing = rec
        } else if let ref, let p = Self.workspace(ref) {
            profile = p                    // a workspace whose VM record is gone: a new VM for it
        } else if let refusal = Self.unknownWorkspaceRefusal(ref) {
            return .failure(VMRunRefusal(response: refusal))
        } else {
            let fallback = "cli-" + String(UUID().uuidString.prefix(8)).lowercased()
            let name = body["name"]?.stringValue ?? ref ?? fallback
            // `find` matches id, short id and name: a name equal to any of
            // them would make lookups ambiguous.
            if registry.records.contains(where: { $0.name == name || $0.id == name || $0.shortId == name }) {
                return .failure(VMRunRefusal(response: .error(409, "'\(name)' is already a VM's name or id")))
            }
            let tool = body["tool"]?.stringValue.flatMap { Profile.Tool(rawValue: $0) }
            let auth = body["auth"]?.stringValue.flatMap { Profile.AuthMode(rawValue: $0) }
            var p = store.newProfileFromTemplate(name: name, tool: tool, authMode: auth)
            if let key = body["apiKey"]?.stringValue, !key.isEmpty { p.apiKey = key }
            if let mem = body["memoryGB"]?.numberValue, mem > 0, mem == mem.rounded() { p.memoryGB = Int(mem) }
            profile = p
            minted = true
        }

        // 2. `-v` mounts (host paths → ~/<basename> in the guest), capped at
        //    the base image's 8 fstab slots.
        var added: [String] = []
        if case .array(let mounts) = body["mounts"] ?? .null, !mounts.isEmpty {
            for m in mounts.compactMap(\.stringValue) {
                let host = (m as NSString).expandingTildeInPath
                // Hidden from a shared server's daemon: said, not skipped.
                if let why = Self.hiddenFolderRefusal(host, multiUser: config.multiUser, stateDir: config.stateDir) {
                    return .failure(VMRunRefusal(response: .error(400, why, ["hiddenFolder": .string(host)])))
                }
                guard FileManager.default.fileExists(atPath: host) else {
                    FileHandle.standardError.write(Data("[vm run] mount not found, skipping: \(host)\n".utf8))
                    continue
                }
                if !added.contains(host) { added.append(host) }
            }
        }
        func mount(_ p: inout Profile) -> Bool {
            // No -v: nothing to save (an existing list is left as it is).
            guard !added.isEmpty else { return false }
            var paths = p.folderPaths
            for host in added where !paths.contains(host) { paths.append(host) }
            let capped = Array(paths.prefix(8))
            guard capped != p.folderPaths else { return false }
            p.folderPaths = capped
            return true
        }

        // 3. Persist: a minted workspace whole; an existing one only its
        //    mounts, onto the stored copy as it is now (ProfileWrites).
        let saved: Profile
        do {
            if minted {
                _ = mount(&profile)
                let p = profile
                saved = try ProfileWrites.write { try store.save(p) }
            } else {
                guard let s = try ProfileWrites.edit(profile.id, store: store, mount) else {
                    return .failure(VMRunRefusal(response: .error(404, "No workspace '\(ref ?? profile.name)'", ["notFound": .bool(true)])))
                }
                saved = s
            }
        } catch {
            FileHandle.standardError.write(Data("[vm run] couldn't save profile: \(error)\n".utf8))
            return .failure(VMRunRefusal(response: .error(500, "Failed to create VM: couldn't save its workspace: \(error)")))
        }
        if body["rm"] == .bool(true) {
            // Another live process's --rm workspace isn't ours to boot.
            guard store.claimEphemeral(saved) else {
                return .failure(VMRunRefusal(response: .error(500, "Failed to create VM: '\(saved.name)' belongs to another Bromure process")))
            }
        }
        return .success((saved, existing, minted))
    }

    /// A `profile` that is a workspace id no workspace has: deleted, not a
    /// name to mint a workspace under. The /vms route answers 404.
    // @port ACAppDelegate.static unknownWorkspaceRefusal(_: Any?) h=78a4481151ddef9d @2134fc7a
    static func unknownWorkspaceRefusal(_ ref: String?) -> ControlResponse? {
        guard let ref, UUID(uuidString: ref) != nil else { return nil }
        return .error(404, "No workspace with id \(ref) — it was deleted.", ["notFound": .bool(true)])
    }

    /// `p` is a `vm run --rm` workspace (marked on disk): its stop deletes
    /// it. Memory saver leaves it alone.
    // partial: the mark alone, no in-memory one (a marker that could not be written leaves a workspace its stop keeps too)
    // @port ACAppDelegate.isEphemeralWorkspace(_: Profile) h=947f6fbfe5a3b659 @7e10c5200
    func isEphemeralWorkspace(_ p: Profile) -> Bool {
        profileStore.isEphemeral(p)
    }

    /// `p` is a `vm run --rm` workspace this daemon may delete: its on-disk
    /// mark is ours, or its owner is gone, never a live other process's.
    // partial: the mark alone (macOS also keeps an in-memory one for a marker it couldn't write)
    // @port ACAppDelegate.takeEphemeral(_: Profile) h=b17be2c5a39e789b @2134fc7a
    nonisolated static func takeEphemeral(_ p: Profile, store: ProfileStore) -> Bool {
        store.isEphemeral(p) && store.mayTakeEphemeral(p)
    }

    /// A `--rm` workspace whose VM stopped (or suspended, or was shut down
    /// suspended), or never booted, goes: its profile, VM record, images
    /// and saved state (deleteWorkspace). Not while it runs, starts or
    /// reboots (a reboot boots it again), nor a sign-in or rescue VM's.
    // @port ACAppDelegate.dropAbandonedEphemeral(_: Profile.ID) h=c41ef1fe55c485af @2134fc7a
    func dropAbandonedEphemeral(_ pid: Profile.ID) async {
        let key = pid.uuidString.lowercased()
        let store = profileStore
        if let rec = registry.find(key), rec.registration == true || rec.rescueFor != nil || rec.managed { return }
        // A launch question up (the drift offer) has a start waiting on it.
        guard live[key] == nil, !starting.contains(key), !rebooting.contains(key), !launchQuestions.isUp(pid),
              let p = store.loadAll().first(where: { $0.id == pid }), Self.takeEphemeral(p, store: store) else { return }
        let r = await deleteWorkspace(key)
        if r["ok"] as? Bool != true {
            FileHandle.standardError.write(Data("bromure-ac daemon: '\(p.name)' (--rm): not deleted: \(r["error"] ?? "")\n".utf8))
        }
    }

    /// At start: delete the `--rm` workspaces whose owning daemon is gone
    /// and whose VM isn't running (it quit uncleanly, or crashed). Another
    /// live process's are never touched; a running one's stop deletes it.
    // partial: at start only (a daemon's stop leaves its VMs running under the fd store; each one's stop deletes it)
    // @port ACAppDelegate.sweepStoppedEphemeral(atLaunch: Bool) h=a03cb51c4cb044f4 @2134fc7a
    func sweepStoppedEphemeral() async {
        let store = profileStore
        for p in store.loadAll() where store.ephemeralSweepable(p, mine: false) {
            let key = p.id.uuidString.lowercased()
            guard live[key] == nil, !starting.contains(key) else { continue }
            _ = await deleteWorkspace(key)
        }
    }

    /// The host folders `rec`'s VM shares, in their share-<N> slots: a
    /// managed machine's own, else its workspace's shared folders
    /// (SessionDisk.sharedFolders: up to 8, as macOS attaches them).
    // @port SessionDisk.var sharedFolders h=29e2521c159adc1f @cdbf1d3f0
    func shareFolders(_ rec: VMRecord) -> [String] {
        if let folders = rec.folders { return Array(folders.prefix(8)) }
        guard !rec.managed, rec.registration != true, rec.kube == nil, let p = existingProfile(for: rec) else { return [] }
        return SessionDisk.sharedFolders(p.folderPaths).map(\.url.path)
    }

    /// The host folders of `shareFolders(rec)` the workspace shares
    /// read-only (virtiofsd --readonly: the guest, root included, can't
    /// write them). A managed machine's folders are always writable.
    // @port-skip linux-only: the read-only half of SessionDisk.sharedFolders, for virtiofsd
    func readOnlyShares(_ rec: VMRecord) -> Set<String> {
        guard rec.folders == nil, !rec.managed, rec.registration != true, rec.kube == nil,
              let p = existingProfile(for: rec) else { return [] }
        let ro = Set(p.readOnlyFolderPaths.map(Profile.folderKey))
        return Set(SessionDisk.sharedFolders(p.folderPaths, readOnly: ro).filter(\.readOnly).map(\.url.path))
    }

    /// The shares as a snapshot records them: each folder with its
    /// read-only flag, so a switch to or from read-only cold-boots like a
    /// folder change (macOS: folderShareSignature).
    // @port-skip linux-only: see readOnlyShares
    static func shareSlots(_ folders: [String], readOnly: Set<String>) -> [Daemon.ShareSlot] {
        folders.map { Daemon.ShareSlot(path: $0, readOnly: readOnly.contains($0)) }
    }

    /// The workspace's shares.txt in its meta share ("<slot> <basename>"
    /// per share), which agentd turns into ~/<basename> links, as macOS's
    /// session disk writes it. Managed machines' folders are theirs alone.
    // @port-skip linux-only: the shares.txt step of SessionDisk's meta staging, into the Linux meta share
    func writeSharesFile(_ rec: VMRecord, meta: String) throws {
        guard rec.folders == nil, !rec.managed, rec.registration != true, rec.kube == nil,
              let p = existingProfile(for: rec) else { return }
        let lines = SessionDisk.sharedFolders(p.folderPaths).enumerated().map { "\($0.offset + 1) \($0.element.mountName)" }
        try (lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n")
            .write(toFile: meta + "/shares.txt", atomically: true, encoding: .utf8)
    }
}

/// `vm run --api-key`: the key from the flag (as macOS takes it), from
/// stdin with `--api-key -`, else from BROMURE_AC_API_KEY. A key on the
/// command line is in /proc/<pid>/cmdline, which other users of a shared
/// server can read: the CLI warns then.
// @port-skip linux-only: a shared server's other users see argv (macOS's CLI takes the flag only)
public enum VMRunAPIKey {
    public static let environmentVariable = "BROMURE_AC_API_KEY"
    public static let argvWarning = "warning: an --api-key on the command line is visible to other users of this server "
        + "(ps, /proc); pass --api-key - (stdin) or \(environmentVariable) instead"

    /// The key, and whether it came on the command line (warn).
    // @port-skip linux-only: see VMRunAPIKey
    public static func resolve(flag: String?, environment: [String: String],
                               stdin: () -> String?) -> (key: String?, onCommandLine: Bool) {
        if flag == "-" {
            let key = stdin()?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (key?.isEmpty == false ? key : nil, false)
        }
        if let flag { return (flag, true) }
        let env = environment[environmentVariable]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (env?.isEmpty == false ? env : nil, false)
    }
}

/// A workspace folder a shared server's daemon can't see.
// @port-skip linux-only: the multi-user unit's sandbox (ProtectHome, PrivateTmp)
struct SharedFolderHidden: Error, CustomStringConvertible {
    let folders: [String]
    let reason: String
    // @port-skip linux-only: the multi-user unit's sandbox
    var description: String { reason }
}

extension Daemon {
    /// Why a shared server's daemon can't share `path` (nil: it can). Its
    /// sandbox (bromure-ac@.service: ProtectHome, PrivateTmp, and
    /// ProtectSystem=strict) hides /home, /root, /run/user, /tmp and
    /// /var/tmp; the rest of the system it sees read-only, and it writes
    /// only its own state directory.
    // @port-skip linux-only: the multi-user unit's sandbox
    nonisolated static func hiddenFolderRefusal(_ path: String, multiUser: Bool, stateDir: String) -> String? {
        guard multiUser else { return nil }
        let p = (path as NSString).standardizingPath
        guard let hidden = ["/home", "/root", "/run/user", "/tmp", "/var/tmp"].first(where: { p == $0 || p.hasPrefix($0 + "/") }) else {
            return nil
        }
        return "This shared server's daemon can't see \(path): its sandbox hides \(hidden) (and /home, /root, /run/user, /tmp, /var/tmp). "
            + "It can share folders elsewhere on the server (e.g. /srv, /opt, /mnt, read-only), and writes only under \(stateDir)."
    }

    /// `rec`'s workspace folders the daemon can't see (a shared server's),
    /// as the launch's refusal; nil when there's none.
    // @port-skip linux-only: the multi-user unit's sandbox
    func hiddenSharedFolders(_ rec: VMRecord) -> SharedFolderHidden? {
        let hidden = shareFolders(rec).compactMap { f in
            Self.hiddenFolderRefusal(f, multiUser: config.multiUser, stateDir: config.stateDir).map { (f, $0) }
        }
        guard let first = hidden.first else { return nil }
        return SharedFolderHidden(folders: hidden.map(\.0), reason: first.1)
    }

    /// launchRefusalResponse, and first: no base image at all (a start
    /// otherwise fails on its first missing file, in Foundation's words).
    // @port-skip linux-only: Linux image layout
    func launchRefusal(_ error: Error) -> ControlResponse? {
        if let r = Self.launchRefusalResponse(error) { return r }
        guard Self.isFileMissing(error), !FileManager.default.fileExists(atPath: config.imageDir + "/base.img") else { return nil }
        return .error(409, config.multiUser
            ? "No base image on this server yet: an administrator installs it with `sudo bromure-image-install`."
            : "No base image yet: install it with `bromure-ac image install`.")
    }

    /// A file that isn't there (Foundation's or the system's ENOENT).
    // @port-skip linux-only: see launchRefusal
    static func isFileMissing(_ error: Error) -> Bool {
        if let c = error as? CocoaError, [.fileNoSuchFile, .fileReadNoSuchFile].contains(c.code) { return true }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOENT) { return true }
        if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError, u.domain == NSPOSIXErrorDomain, u.code == Int(ENOENT) { return true }
        return false
    }

    /// A launch refused for a reason the caller is told (409), not a bare
    /// "Start failed": a protection this server can't enforce, a folder it
    /// can't see.
    // @port-skip linux-only: the Linux launch's refusals
    static func launchRefusalResponse(_ error: Error) -> ControlResponse? {
        if let r = error as? SandboxUnavailable { return .error(409, r.description, ["unavailable": .array(r.missing.map(JSONValue.string))]) }
        if let r = error as? SharedFolderHidden { return .error(409, r.description, ["hiddenFolders": .array(r.folders.map(JSONValue.string))]) }
        return nil
    }
}
