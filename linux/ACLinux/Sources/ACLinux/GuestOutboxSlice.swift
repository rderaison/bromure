import Foundation

/// What one tick of the outbox poll looks at in a running guest's outbox:
/// names only, a bounded number of them whatever the guest put there.
struct GuestOutboxSlice {
    /// `<outbox>/`.
    let outbox: String
    /// Names in the outbox itself.
    var names: [String] = []
    /// `url-*.txt` in the relay folder.
    var relay: [String] = []
    /// The hooks' status and tool-call files in their folder.
    var hooks: [String] = []

    // @port-skip linux-only: see GuestOutboxSlice
    var hookFolder: String { outbox + SessionDisk.outboxAgentFolder + "/" }
    /// The hooks' files, in the outbox and in their own folder.
    // @port-skip linux-only: see GuestOutboxSlice
    var hookFiles: [(dir: String, name: String)] {
        names.filter(AgentToolLog.isAgentHookFile).map { (outbox, $0) } + hooks.map { (hookFolder, $0) }
    }
    /// The URL requests, in the outbox and in the relay, by name.
    // @port-skip linux-only: see GuestOutboxSlice
    var urlFiles: [String] {
        let dir = outbox + SessionDisk.outboxURLRelayFolder + "/"
        return (names.filter(Self.isURLFile).map { (name: $0, path: outbox + $0) }
            + relay.map { (name: $0, path: dir + $0) }).sorted { $0.name < $1.name }.map(\.path)
    }
    // @port-skip linux-only: see GuestOutboxSlice
    static func isURLFile(_ name: String) -> Bool { name.hasPrefix("url-") && name.hasSuffix(".txt") }
}

/// A guest's outbox, its URL relay and its hooks' folder, each read where the
/// last tick stopped (macOS: OutboxScanner's three cursors).
final class GuestOutboxCursors {
    private let outbox = OutboxDirCursor(), relay = OutboxDirCursor(), hooks = OutboxDirCursor()

    /// The next slice. The folders only while real ones (never through a
    /// symlink the guest left).
    // @port-skip linux-only: the listing half of OutboxScanner.scan
    func next(_ dir: String) -> GuestOutboxSlice {
        var slice = GuestOutboxSlice(outbox: dir)
        slice.names = outbox.next(URL(fileURLWithPath: dir), examine: OutboxDirCursor.maxOutboxEntriesPerTick,
                                  keep: OutboxDirCursor.maxOutboxEntriesPerTick) ?? []
        slice.relay = Self.folder(dir, SessionDisk.outboxURLRelayFolder, relay, GuestOutboxSlice.isURLFile)
        slice.hooks = Self.folder(dir, SessionDisk.outboxAgentFolder, hooks, AgentToolLog.isAgentHookFile)
        return slice
    }

    // @port-skip linux-only: see next
    private static func folder(_ outbox: String, _ name: String, _ cursor: OutboxDirCursor,
                               _ match: (String) -> Bool) -> [String] {
        guard let path = HomeSeed.outboxFolders(outbox, name).dropFirst().first else {
            cursor.reset()
            return []
        }
        return cursor.next(URL(fileURLWithPath: path), examine: OutboxDirCursor.maxRelayNamesPerTick,
                           keep: OutboxDirCursor.maxRelayEntriesPerTick, match: match) ?? []
    }
}

extension LinuxSessionHost {
    /// The next slice of each running guest's outbox: one per tick, which
    /// its readers share.
    // @port-skip linux-only: the listing half of OutboxScanner.scan
    func outboxSlices() -> [UUID: GuestOutboxSlice] {
        let running = Self.running.withLockedValue { $0 }
        outboxCursors = outboxCursors.filter { running.contains($0.key) }
        var out: [UUID: GuestOutboxSlice] = [:]
        for id in running {
            let cursors = outboxCursors[id] ?? GuestOutboxCursors()
            outboxCursors[id] = cursors
            out[id] = cursors.next(stateDir + "/vms/" + id.uuidString.lowercased() + "/outbox/")
        }
        return out
    }

    /// One tick over every running guest's outbox.
    // @port-skip linux-only: the heavy tick of OutboxScanner.scan
    func readGuestOutboxes() {
        let slices = outboxSlices()
        readAgentStatus(slices)
        readAgentToolCalls(slices)
        readGuestURLs(slices)
        readGuestErrors(slices)
    }
}
