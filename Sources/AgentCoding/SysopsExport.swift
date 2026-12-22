import Foundation
#if os(Linux)
import FoundationNetworking
import Crypto
#else
import CryptoKit
#endif

/// Local convenience tool. The VM supplies an export ID, never a URL, a
/// credential or a filesystem path. Sysops rechecks its grant on every GET.
struct SysopsExport: Sendable {
    typealias FileOp = @MainActor ([String: Any]) async throws -> Void
    static let name = "data_export_download"
    static var definition: [String: Any] {
        ["name": name,
         "description": "Save a completed Sysops export as a private gzip file in this VM’s Downloads directory. Pass the export_id from data_export after data_export_status reports done. If status is downloading, repeat with the same export_id after 10 seconds to check progress. Once done, returns the path, rows, compressed bytes, SHA-256 and truncation flag, not the data. Check partial and truncated before claiming completeness. Files persist after disconnect.",
         "inputSchema": ["type": "object", "properties": ["export_id": ["type": "string"]],
                         "required": ["export_id"], "additionalProperties": false] as [String: Any]]
    }

    private typealias Failure = SysopsLink.Failure
    private struct Download: Decodable { let url: String; let method: String; let auth: String }
    private struct Status: Decodable {
        let export_id: String
        let status: String
        let bytes: Int?
        let rows: Int?
        let sha256: String?
        let truncated: Bool?
        let partial: Bool?
        let format: String?
        let download: Download?
    }
    let url: URL
    let size: Int
    let digest: String
    let rows: Int
    let truncated: Bool
    let partial: Bool
    let suffix: String
    static let chunkSize = 2 * 1024 * 1024

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 20 && id.hasPrefix("exp-") &&
            id.dropFirst(4).utf8.allSatisfy { (97...122).contains($0) || (50...55).contains($0) }
    }

    init(status: [String: Any], id: String, endpoint: URL) throws {
        guard Self.validID(id), status["isError"] as? Bool != true,
              let content = status["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String,
              let info = try? JSONDecoder().decode(Status.self, from: Data(text.utf8)),
              info.export_id == id else { throw Failure("Invalid Sysops export status.") }
        guard info.status == "done" else {
            throw Failure("Export is not ready. Check data_export_status before downloading.")
        }
        let target = endpoint.deletingLastPathComponent().appendingPathComponent("v1/agent-access/exports/" + id)
        guard endpoint.scheme?.lowercased() == "https", let download = info.download,
              download.url == target.absoluteString, download.method == "GET", download.auth == "bearer",
              let bytes = info.bytes, bytes > 0, bytes <= 4 * 1024 * 1024 * 1024,
              let rows = info.rows, rows >= 0, let hash = info.sha256, hash.utf8.count == 64,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure("Unexpected Sysops download metadata or export larger than 4 GiB. Check the server or narrow the export.")
        }
        url = target
        size = bytes
        digest = hash
        self.rows = rows
        truncated = info.truncated ?? false
        partial = info.partial ?? false
        suffix = info.format == "csv" ? ".csv.gz" : info.format == "ndjson" ? ".ndjson.gz" : ".gz"
    }

    nonisolated func read(_ range: Range<Int>, session: SysopsSession, token: String) async throws -> Data {
        let span = "\(range.lowerBound)-\(range.upperBound - 1)"
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("bytes=" + span, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        #if os(Linux)
        let (chunk, response) = try await session.data(for: request)
        #else
        let (stream, response) = try await session.checkedBytes(for: request)
        defer { stream.task.cancel() }
        #endif
        guard let http = response as? HTTPURLResponse, http.url == url,
              http.statusCode == 206,
              http.value(forHTTPHeaderField: "Content-Range") == "bytes \(span)/\(size)" else {
            throw Failure("Sysops refused the requested export range. Check the export status and your access.")
        }
        #if !os(Linux)
        var chunk = Data()
        chunk.reserveCapacity(range.count)
        for try await byte in stream {
            guard chunk.count < range.count else { throw Failure("Sysops returned an oversized export range.") }
            chunk.append(byte)
        }
        #endif
        return chunk
    }

    @MainActor
    func save(files: FileOp, active: () -> Bool, progress: (Int) -> Void = { _ in },
              fetch: (Range<Int>) async throws -> Data) async throws -> String {
        let directory = "/home/ubuntu/Downloads"
        let unique = UUID().uuidString.lowercased()
        let path = directory + "/sysops-" + unique + suffix
        let staging = directory + "/.sysops-" + unique + ".part"
        func check() throws {
            try Task.checkCancellation()
            guard active() else { throw Failure("Sysops disconnected.") }
        }
        try check()
        try await files(["op": "mkdir", "path": directory])
        var hasher = SHA256()
        var started = false
        var reserved = false
        do {
            for offset in stride(from: 0, to: size, by: Self.chunkSize) {
                try check()
                let range = offset..<min(size, offset + Self.chunkSize)
                let chunk = try await fetch(range)
                try check()
                guard chunk.count == range.count else { throw Failure("Incomplete export range. Try downloading again.") }
                hasher.update(data: chunk)
                started = true
                try await files(["op": "write", "path": staging, "append": offset != 0,
                                 "staged": true, "data": chunk.base64EncodedString()])
                progress(range.upperBound)
            }
            try check()
            guard hasher.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
                throw Failure("Export checksum did not match. The download was discarded.")
            }
            // agentd applies the normal umask to new destinations. Reserve
            // an owner-only file so its metadata survives the staged rename,
            // including on workspaces running older agentd builds.
            try await files(["op": "write", "path": path, "staged": true, "data": ""])
            reserved = true
            try check()
            try await files(["op": "rename", "path": staging, "dest": path])
        } catch {
            if reserved { try? await files(["op": "remove", "path": path]) }
            if started { try? await files(["op": "remove", "path": staging]) }
            throw error
        }
        let receipt: [String: Any] = ["status": "done", "path": path, "rows": rows, "bytes": size,
                                     "sha256": digest, "truncated": truncated, "partial": partial]
        return String(decoding: try JSONSerialization.data(withJSONObject: receipt), as: UTF8.self)
    }
}
