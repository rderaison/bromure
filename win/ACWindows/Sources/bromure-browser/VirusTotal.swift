import Foundation
import FoundationNetworking
import SandboxEngine

/// macOS's VirusTotalClient (BrowserBridges), for Windows: the v3 API's hash
/// lookup, upload and analysis polling, four requests a minute (the free
/// tier). Downloads are scanned with it before they reach the PC
/// (FileTransfer), as macOS's file drawer does.
final class VirusTotal: @unchecked Sendable {
    enum Verdict: Equatable {
        case clean
        case threat(positives: Int, total: Int)
        case pending
    }

    enum Failure: Error, CustomStringConvertible {
        case invalidKey, rateLimited, notFound, tooLarge(Int), status(Int), invalidResponse, network(String)
        var description: String {
            switch self {
            case .invalidKey: return "The VirusTotal API key is invalid. Sign up for a free key at https://www.virustotal.com/gui/join-us"
            case .rateLimited: return "VirusTotal rate limit exceeded. Please wait before retrying."
            case .notFound: return "File not found in VirusTotal database."
            case .tooLarge(let mb): return "File too large for VirusTotal upload (\(mb) MB). Hash lookup returned no results."
            case .status(let code): return "VirusTotal answered \(code)."
            case .invalidResponse: return "VirusTotal sent an answer that couldn't be read."
            case .network(let e): return "Network error: \(e)"
            }
        }
    }

    private static let base = "https://www.virustotal.com/api/v3"
    private static let maxUpload = 32 * 1024 * 1024
    private let key: String
    private let lock = NSLock()
    private var next = Date.distantPast

    init(key: String) { self.key = key }

    /// GET /users/me: whether the key works.
    static func validate(_ key: String) async throws {
        var r = URLRequest(url: URL(string: base + "/users/me")!)
        r.setValue(key, forHTTPHeaderField: "x-apikey")
        let response: URLResponse
        do { (_, response) = try await URLSession.shared.data(for: r) } catch { throw Failure.network("\(error)") }
        switch (response as? HTTPURLResponse)?.statusCode ?? -1 {
        case 200: return
        case 401, 403: throw Failure.invalidKey
        case 429: throw Failure.rateLimited
        case let code: throw Failure.status(code)
        }
    }

    /// The hash first; an upload (32 MB at most) and its analysis if unknown.
    func scan(_ path: String, name: String) async throws -> Verdict {
        let url = URL(fileURLWithPath: path)
        let hash = try ImageFetch.sha256Streaming(of: url)
        do {
            let v = try await report(hash)
            if v != .pending { return v }
        } catch Failure.notFound {}
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        guard size <= Self.maxUpload else { throw Failure.tooLarge(size >> 20) }
        let id = try await upload(try Data(contentsOf: url), name: name)
        // Polled every 15 s, about five minutes at most.
        for _ in 0..<20 {
            let v = try await analysis(id)
            if v != .pending { return v }
            try await Task.sleep(for: .seconds(15))
        }
        return try await analysis(id)
    }

    private func report(_ sha256: String) async throws -> Verdict {
        let data = try await request(URLRequest(url: URL(string: Self.base + "/files/" + sha256)!))
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let attrs = (json["data"] as? [String: Any])?["attributes"] as? [String: Any] else { throw Failure.invalidResponse }
        return Self.verdict(attrs["last_analysis_stats"] as? [String: Int] ?? [:])
    }

    private func upload(_ file: Data, name: String) async throws -> String {
        let boundary = UUID().uuidString
        var r = URLRequest(url: URL(string: Self.base + "/files")!)
        r.httpMethod = "POST"
        r.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let safe = name.replacingOccurrences(of: "\"", with: "_")
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safe)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
        body.append(file)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        r.httpBody = body
        let data = try await request(r)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = (json["data"] as? [String: Any])?["id"] as? String else { throw Failure.invalidResponse }
        return id
    }

    private func analysis(_ id: String) async throws -> Verdict {
        let data = try await request(URLRequest(url: URL(string: Self.base + "/analyses/" + id)!))
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let attrs = (json["data"] as? [String: Any])?["attributes"] as? [String: Any] else { throw Failure.invalidResponse }
        switch attrs["status"] as? String ?? "" {
        case "queued", "in-progress": return .pending
        default: return Self.verdict(attrs["stats"] as? [String: Int] ?? [:])
        }
    }

    private static func verdict(_ stats: [String: Int]) -> Verdict {
        let positives = (stats["malicious"] ?? 0) + (stats["suspicious"] ?? 0)
        let total = stats.values.reduce(0, +)
        return positives > 0 ? .threat(positives: positives, total: total) : .clean
    }

    private func request(_ r: URLRequest) async throws -> Data {
        // Four requests a minute.
        let wait = lock.withLock { () -> TimeInterval in
            let now = Date()
            let at = max(now, next)
            next = at.addingTimeInterval(15)
            return at.timeIntervalSince(now)
        }
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        var req = r
        req.setValue(key, forHTTPHeaderField: "x-apikey")
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: req) } catch { throw Failure.network("\(error)") }
        switch (response as? HTTPURLResponse)?.statusCode ?? -1 {
        case 200: return data
        case 404: throw Failure.notFound
        case 401, 403: throw Failure.invalidKey
        case 429: throw Failure.rateLimited
        case let code: throw Failure.status(code)
        }
    }
}
