import Foundation
import SandboxEngine

/// Any JSON value: QMP's arguments, replies and event payloads are open-ended.
// @port-skip linux-only: QMP plumbing; VZ has no JSON control protocol
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    // @port-skip linux-only: QMP plumbing
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    // @port-skip linux-only: QMP plumbing
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            // Integers stay integers on the wire (Firecracker's API rejects 1.0 for an int).
            if n.rounded() == n, abs(n) < 9.0e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    // @port-skip linux-only: QMP plumbing
    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    // @port-skip linux-only: QMP plumbing
    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    // @port-skip linux-only: QMP plumbing
    public var numberValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    /// A number from outside (a client's body, a guest's file) as a whole
    /// Int (toward zero), held within `range`: Int(Double) traps outside
    /// Int's range, and a sum on a huge one traps next. nil when not a
    /// number.
    // @port-skip linux-only: JSONValue is the Linux daemon's own
    public func intValue(in range: ClosedRange<Int>) -> Int? {
        guard let n = numberValue, !n.isNaN else { return nil }
        if n <= Double(range.lowerBound) { return range.lowerBound }
        if n >= Double(range.upperBound) { return range.upperBound }
        return Int(n)
    }

    /// Any Encodable as a JSONValue (typed QMP arguments).
    // @port-skip linux-only: QMP plumbing
    public init(encoding value: some Encodable) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    /// This value decoded as `T` (typed QMP replies).
    // @port-skip linux-only: QMP plumbing
    public func decode<T: Decodable>(as type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(self))
    }
}

// @port-skip linux-only: QMP plumbing
extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral {
    // @port-skip linux-only: QMP plumbing
    public init(stringLiteral value: String) { self = .string(value) }
    // @port-skip linux-only: QMP plumbing
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    // @port-skip linux-only: QMP plumbing
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    // @port-skip linux-only: QMP plumbing
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, b in b }))
    }
    // @port-skip linux-only: QMP plumbing
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue {
    /// As JSONSerialization's objects (what the shared code's documents are).
    // @port-skip linux-only: daemon JSON plumbing
    public var foundationObject: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n == n.rounded() && abs(n) < 9e15 ? Int(n) as Any : n as Any
        case .string(let s): return s
        case .array(let a): return a.map(\.foundationObject)
        case .object(let o): return o.mapValues(\.foundationObject)
        }
    }

    /// From JSONSerialization's objects; nil for anything JSON can't hold.
    /// A JSON boolean stays a boolean (NSNumber.isJSONBoolean), not 0/1.
    // @port-skip linux-only: daemon JSON plumbing
    public init?(foundation v: Any) {
        switch v {
        case is NSNull: self = .null
        case let s as String: self = .string(s)
        case let n as NSNumber: self = n.isJSONBoolean ? .bool(n.boolValue) : .number(n.doubleValue)
        case let b as Bool: self = .bool(b)
        case let i as Int: self = .number(Double(i))
        case let d as Double: self = .number(d)
        case let a as [Any]:
            var out: [JSONValue] = []
            for e in a { guard let j = JSONValue(foundation: e) else { return nil }; out.append(j) }
            self = .array(out)
        case let o as [String: Any]:
            var out: [String: JSONValue] = [:]
            for (k, e) in o { guard let j = JSONValue(foundation: e) else { return nil }; out[k] = j }
            self = .object(out)
        default: return nil
        }
    }
}

extension JSONValue {
    /// The document as JSON text (pretty, keys sorted): what a CLI's --json prints.
    // @port-skip linux-only: CLI JSON output
    public var jsonText: String {
        guard let data = try? JSONSerialization.data(withJSONObject: foundationObject,
                                                     options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]),
              let s = String(data: data, encoding: .utf8) else { return "null" }
        return s
    }
}

/// An error as a person reads it: a LocalizedError's description (the
/// shared code's errors carry one), not the enum case `"\(error)"` gives.
// @port-skip linux-only: daemon error plumbing
public func readableError(_ error: Error) -> String {
    if let l = error as? LocalizedError, let d = l.errorDescription { return d }
    return "\(error)"
}
