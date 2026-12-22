import Foundation

/// The windows on their way, by profile: from the click until the window is
/// up (or the launch failed), a time no session exists to be found yet.
public struct ProfileLaunches {
    private struct Entry {
        var count = 0
        var links: [URL] = []
    }
    private var entries: [UUID: Entry] = [:]

    public init() {}

    /// Record a launch. False when it must not go ahead: the profile takes one
    /// VM at a time (`exclusive`: its disk, or all its windows, belong to one)
    /// and that one is already starting. `link` then waits for its window.
    public mutating func begin(_ profile: UUID, exclusive: Bool, link: URL?) -> Bool {
        if exclusive, entries[profile] != nil {
            if let link { entries[profile]?.links.append(link) }
            return false
        }
        entries[profile, default: Entry()].count += 1
        return true
    }

    /// Record a launch's end. Returns the links that waited for it.
    public mutating func end(_ profile: UUID) -> [URL] {
        guard var entry = entries[profile] else { return [] }
        let links = entry.links
        entry.count -= 1
        entry.links = []
        entries[profile] = entry.count > 0 ? entry : nil
        return links
    }

    public func contains(_ profile: UUID) -> Bool { entries[profile] != nil }
}
