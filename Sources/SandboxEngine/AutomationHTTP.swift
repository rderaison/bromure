import Foundation

/// The HTTP the automation server speaks, as far as it can be told from bytes.
public enum AutomationHTTP {
    /// Longest request head accepted, and longest JSON body.
    public static let maxHead = 64 * 1024
    public static let maxBody = 1024 * 1024

    /// A port setting as a usable port, nil when it can't be one.
    public static func port(_ value: Int) -> UInt16? {
        UInt16(exactly: value).flatMap { $0 > 0 ? $0 : nil }
    }

    /// What the kernel calls this Mac: `ProcessInfo.hostName` asks DNS.
    public static let ownName: String = {
        var name = [CChar](repeating: 0, count: 256)
        return gethostname(&name, name.count - 1) == 0 ? String(cString: name) : ""
    }()

    /// Request line (or status line) and headers of a message.
    public struct Head {
        public let startLine: String
        public let headers: [(name: String, value: String)]
        /// Bytes up to and including the blank line.
        public let length: Int

        /// Nil until `data` holds the whole head.
        public init?(_ data: Data) {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            length = data.distance(from: data.startIndex, to: end.upperBound)
            // By line and not from one decoded string: offsets in a string
            // aren't offsets in the bytes.
            let lines = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self)
                .components(separatedBy: "\r\n")
            startLine = lines[0]
            headers = lines.dropFirst().compactMap { line in
                guard let colon = line.firstIndex(of: ":") else { return nil }
                return (String(line[..<colon]).trimmingCharacters(in: .whitespaces),
                        line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }
        }

        public subscript(name: String) -> String? {
            headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }

        /// Nil when it isn't a length at all.
        public var contentLength: Int? {
            guard let value = self["Content-Length"] else { return 0 }
            return Int(value).flatMap { $0 >= 0 ? $0 : nil }
        }

        public var isWebSocketUpgrade: Bool {
            self["Upgrade"]?.lowercased().contains("websocket") ?? false
        }

        /// Whether the request may drive the browser. Any web page the user has
        /// open can send requests to this Mac, so a page's `Origin` is refused,
        /// and so is a public name in `Host`: that is a page whose own name was
        /// pointed here to pass for the same origin (DNS rebinding).
        public func isAllowed(ownName: String = AutomationHTTP.ownName) -> Bool {
            let host = self["Host"]
            if let host, !Self.isLocalName(Self.name(host), ownName: ownName) { return false }
            guard let origin = self["Origin"] else { return true }
            // Some clients name the address they connect to as the origin.
            return origin.hasPrefix("devtools://")
                || host.map { origin == "http://\($0)" || origin == "ws://\($0)" } ?? false
        }

        /// The head to send to Chromium for `target`. It answers only for its
        /// own address as `Host`, and to upgrades that name no `Origin`.
        public func forwarded(to target: String) -> Data {
            var start = startLine.components(separatedBy: " ")
            if start.count > 1 { start[1] = target }
            var lines = [start.joined(separator: " "), "Host: 127.0.0.1:9222"]
            for (name, value) in headers where !["host", "origin"].contains(name.lowercased()) {
                lines.append("\(name): \(value)")
            }
            return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        }

        private static func name(_ host: String) -> String {
            if host.hasPrefix("[") { return String(host.dropFirst().prefix { $0 != "]" }) }
            return String(host.prefix { $0 != ":" })
        }

        private static func isLocalName(_ name: String, ownName: String) -> Bool {
            var v4 = in_addr(), v6 = in6_addr()
            if inet_pton(AF_INET, name, &v4) == 1 || inet_pton(AF_INET6, name, &v6) == 1 { return true }
            let name = name.lowercased()
            return !name.contains(".") || name.hasSuffix(".local") || name.hasSuffix(".internal")
                || name == ownName.lowercased()
        }
    }

    /// `text` as one query-string value: `.urlQueryAllowed` keeps the
    /// characters that separate values.
    public static func queryValue(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
    }
}
