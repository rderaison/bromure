import Foundation
import CoreFoundation

/// Sync 2, negotiated on /state/subscribe. Ordered operations against the
/// previous frame on this stream only. The initial snapshot and the section
/// delta format are still valid at any time. No client-specific cache.
enum StatePatch {
    typealias Object = [String: Any]
    static let maxOps = 256
    static let maxDepth = 12

    // NSDictionary and NSArray consider true equal to 1 and false equal
    // to 0. A JSON mirror must preserve the type even inside a nested row.
    static func equal(_ a: NSObject, _ b: NSObject) -> Bool {
        if a === b { return true }
        if let x = a as? NSNumber, let y = b as? NSNumber {
            return CFGetTypeID(x) == CFGetTypeID(y) && x == y
        }
        if let x = a as? NSArray, let y = b as? NSArray {
            guard x.count == y.count else { return false }
            for i in 0..<x.count {
                guard let l = x[i] as? NSObject, let r = y[i] as? NSObject, equal(l, r) else { return false }
            }
            return true
        }
        if let x = a as? NSDictionary, let y = b as? NSDictionary {
            guard x.count == y.count else { return false }
            for (k, value) in x {
                guard let l = value as? NSObject, let r = y[k] as? NSObject, equal(l, r) else { return false }
            }
            return true
        }
        return a.isEqual(b)
    }

    // A path is an array of String keys and integer indices. One item
    // removes a key, two replace a value, five splice a checked array.
    static func encode(previous: Object, current: Object, set: [String], unset: [String]) -> Data? {
        var ops: [[Any]] = []
        func equal(_ a: Any, _ b: Any) -> Bool {
            guard let x = a as? NSObject, let y = b as? NSObject else { return false }
            return StatePatch.equal(x, y)
        }
        func visit(_ old: Any?, _ new: Any, _ path: [Any]) {
            guard ops.count <= maxOps else { return }
            guard let old, path.count < maxDepth else { ops.append([path, new]); return }
            if let a = old as? Object, let b = new as? Object {
                for k in a.keys where b[k] == nil {
                    ops.append([path + [k]])
                    if ops.count > maxOps { return }
                }
                for (k, v) in b where a[k].map({ !equal($0, v) }) ?? true {
                    visit(a[k], v, path + [k])
                    if ops.count > maxOps { return }
                }
            } else if let a = old as? [Any], let b = new as? [Any] {
                if a.count == b.count {
                    for i in b.indices where !equal(a[i], b[i]) {
                        visit(a[i], b[i], path + [i])
                        if ops.count > maxOps { return }
                    }
                } else {
                    let n = min(a.count, b.count)
                    var start = 0, tail = 0
                    while start < n && equal(a[start], b[start]) { start += 1 }
                    while tail < n - start && equal(a[a.count-1-tail], b[b.count-1-tail]) { tail += 1 }
                    ops.append([path, a.count, start, a.count-start-tail, Array(b[start..<(b.count-tail)])])
                }
            } else {
                ops.append([path, new])
            }
        }
        for k in unset { ops.append([[k]]) }
        for k in set where k != "generation" && k != "epoch" {
            if let value = current[k] { visit(previous[k], value, [k]) }
        }
        guard ops.count <= maxOps else { return nil }
        return serialize(current, ops)
    }

    // Uptime isn't compared for changes. Refresh it on idle links, without
    // retransmitting every session, task and VM every 15 seconds.
    static func heartbeat(_ current: Object) -> Data? {
        let vms = current["vms"] as? [Object] ?? []
        guard vms.count <= maxOps else { return nil }
        var ops = [[Any]]()
        for (i, vm) in vms.enumerated() {
            if let uptime = vm["uptimeSeconds"] { ops.append([["vms", i, "uptimeSeconds"] as [Any], uptime]) }
        }
        return serialize(current, ops)
    }

    private static func serialize(_ current: Object, _ ops: [[Any]]) -> Data? {
        var body: Object = ["v": 2, "ops": ops]
        for k in ["generation", "epoch"] { body[k] = current[k] }
        return try? JSONSerialization.data(withJSONObject: body)
    }

    /// A changed object, as one object: what a reader keeps of it can be told
    /// by identity in the next state (`SnapshotDecodeMemo`). A Swift
    /// dictionary would be bridged to another one at every look.
    private static func record(_ object: Object) -> Any {
        #if canImport(ObjectiveC)
        return object as NSDictionary
        #else
        return object
        #endif
    }

    /// Apply atomically. Invalid data invalidates this stream's base, so the
    /// caller reconnects and starts from a new whole snapshot.
    static func apply(_ packet: Object, to base: Object) -> Object? {
        guard packet["v"] as? Int == 2, let ops = packet["ops"] as? [[Any]], ops.count <= maxOps else { return nil }
        var state = base
        func index(_ value: Any) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let i = value as? Int, i >= 0 else { return nil }
            return i
        }
        func update(_ node: Any?, path: ArraySlice<Any>, op: [Any]) -> Any? {
            if let step = path.first {
                if let key = step as? String, var object = node as? Object {
                    if path.count == 1 && op.count == 1 {
                        guard object.removeValue(forKey: key) != nil else { return nil }
                    } else {
                        guard let value = update(object[key], path: path.dropFirst(), op: op) else { return nil }
                        object[key] = value
                    }
                    return record(object)
                }
                guard let i = index(step), var array = node as? [Any], i < array.count,
                      let value = update(array[i], path: path.dropFirst(), op: op) else { return nil }
                array[i] = value
                return array
            }
            if op.count == 2 { return op[1] }
            guard op.count == 5, var array = node as? [Any], index(op[1]) == array.count,
                  let start = index(op[2]), start <= array.count,
                  let count = index(op[3]), count <= array.count - start,
                  let inserted = op[4] as? [Any] else { return nil }
            array.replaceSubrange(start..<(start + count), with: inserted)
            return array
        }
        for op in ops {
            guard let path = op.first as? [Any], !path.isEmpty, path.count <= maxDepth,
                  let result = update(state, path: path[...], op: op) as? Object else { return nil }
            state = result
        }
        for k in ["generation", "epoch"] where packet[k] != nil { state[k] = packet[k] }
        return state
    }
}

/// The push stream's framing: a 4-byte length, a compression flag, the payload.
enum SnapshotFrames {
    struct Frame: Equatable {
        var compressed: Bool
        var payload: Data
        /// Only the sections that changed (`merge`), not the whole state.
        var delta = false
    }

    /// Takes every complete frame off `buf`, in order.
    static func takeAll(from buf: inout [UInt8]) -> (frames: [Frame], bogus: Bool) {
        var frames: [Frame] = []
        var at = 0
        var bogus = false
        while buf.count - at >= 4 {
            let len = (Int(buf[at]) << 24) | (Int(buf[at + 1]) << 16) | (Int(buf[at + 2]) << 8) | Int(buf[at + 3])
            if len < 1 || len > 32 * 1024 * 1024 { bogus = true; break }
            if buf.count - at < 4 + len { break }
            let flag = buf[at + 4]
            frames.append(Frame(compressed: flag & 1 != 0, payload: Data(buf[(at + 5) ..< (at + 4 + len)]),
                                delta: flag & 2 != 0))
            at += 4 + len
        }
        if at > 0 { buf.removeFirst(at) }
        return (frames, bogus)
    }

    /// What has to be read of `frames`: the last whole one and the deltas
    /// after it, or every delta when there's no whole one among them.
    static func fromLastWhole(_ frames: [Frame]) -> ArraySlice<Frame> {
        guard let i = frames.lastIndex(where: { !$0.delta }) else { return frames[...] }
        return frames[i...]
    }

    /// `state` with a delta's sections set and removed.
    static func merge(_ state: [String: Any], delta: [String: Any]) -> [String: Any] {
        var out = state
        for (k, v) in delta["set"] as? [String: Any] ?? [:] { out[k] = v }
        for k in delta["unset"] as? [String] ?? [] { out[k] = nil }
        return out
    }

    /// Takes every complete frame off `buf` and returns the last. `bogus`: a
    /// length no frame could have, so the stream can't be trusted any further.
    static func takeLatest(from buf: inout [UInt8]) -> (latest: Frame?, bogus: Bool) {
        let all = takeAll(from: &buf)
        return (all.frames.last, all.bogus)
    }
}
