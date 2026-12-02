import CVirtioGPU
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import WinSDK

/// Updates, the way Bromure Client for Windows does them
/// (web-client/electron/updater.ts): a JSON feed, the installer downloaded
/// and checked against its SHA-256, and run only when Windows accepts its
/// Authenticode signature AND its signer is the one that signed this copy
/// (the feed and the installer come from the same CDN: whoever can replace
/// one can replace both, but not sign as us). An unsigned copy (a developer
/// build) doesn't update; nor does one that isn't installed (no version).
///
/// Feed (scripts/package-browser.sh writes it beside the setup):
///   {"version": "1.2.3", "url": "https://.../BromureBrowser-1.2.3-x64-setup.exe", "sha256": "..."}
enum Updater {
    static let defaultFeed = "https://dl.bromure.io/releases-browser-windows/latest.json"
    /// Overrides the feed; set but empty turns updates off.
    static let feedEnv = "BROMURE_BROWSER_UPDATE_FEED"
    static let maxFeed = 1 << 20, maxInstaller = 512 << 20

    struct Release: Equatable { let version: String; let url: URL; let sha256: String }
    struct Failure: Error, CustomStringConvertible { let description: String }

    static var feedURL: String? {
        let v = ProcessInfo.processInfo.environment[feedEnv]
        guard let v else { return defaultFeed }
        let t = v.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }

    /// The installed version (the installer's Add/Remove Programs entry);
    /// nil for a copy that isn't installed.
    static var installedVersion: String? {
        let key = Array("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\BromureBrowser".utf16) + [0]
        let name = Array("DisplayVersion".utf16) + [0]
        var buf = [WCHAR](repeating: 0, count: 64)
        var size = DWORD(buf.count * 2)
        guard RegGetValueW(HKEY_LOCAL_MACHINE, key, name, DWORD(RRF_RT_REG_SZ) | DWORD(RRF_SUBKEY_WOW6464KEY), nil, &buf, &size)
                == ERROR_SUCCESS else { return nil }
        return String(decodingCString: buf, as: UTF16.self)
    }

    /// Dotted versions ("1.10.0" > "1.9.2"); a pre-release suffix is ignored.
    static func newer(_ candidate: String, than current: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            let core = v.hasPrefix("v") ? String(v.dropFirst()) : v
            return (core.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? "")
                .split(separator: ".").map { Int($0) ?? 0 }
        }
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) where (i < a.count ? a[i] : 0) != (i < b.count ? b[i] : 0) {
            return (i < a.count ? a[i] : 0) > (i < b.count ? b[i] : 0)
        }
        return false
    }

    /// The feed's release if it's newer; throws on one that can't be
    /// trusted (incomplete, not https, or on another host than the feed).
    static func pick(_ data: Data, current: String, from feed: URL) throws -> Release? {
        guard data.count <= maxFeed, let f = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(description: "update feed: not an object")
        }
        let version = f["version"] as? String ?? "", sha = (f["sha256"] as? String ?? "").lowercased()
        guard version.range(of: #"^\d+(\.\d+){1,3}$"#, options: .regularExpression) != nil,
              sha.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil,
              let url = URL(string: f["url"] as? String ?? "") else { throw Failure(description: "update feed: incomplete entry") }
        guard url.scheme == feed.scheme, url.scheme == "https" || feed.isFileURL else {
            throw Failure(description: "update feed: the installer is not on https")
        }
        guard url.host == feed.host else { throw Failure(description: "update feed: the installer is on another host") }
        return newer(version, than: current) ? Release(version: version, url: url, sha256: sha) : nil
    }

    private static func get(_ url: URL, timeout: TimeInterval) async throws -> Data {
        if url.isFileURL { return try Data(contentsOf: url) }  // tests (`update --feed file:...`) only
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure(description: "\(url.lastPathComponent): HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        return data
    }

    /// The feed's newer release, or nil (none, updates off, not installed).
    static func check(current: String?, feed: String? = feedURL, allowFile: Bool = false) async throws -> Release? {
        guard let current, let feed, let url = URL(string: feed) else { return nil }
        guard url.scheme == "https" || (allowFile && url.isFileURL) else { throw Failure(description: "update feed: not on https") }
        return try pick(try await get(url, timeout: 30), current: current, from: url)
    }

    static let downloadPrefix = "bromure-browser-update-"

    /// Folders earlier updates left in the temporary directory (their
    /// installer outlived the app that downloaded it): removed.
    static func sweep() {
        let tmp = NSTemporaryDirectory()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: tmp)) ?? [] where name.hasPrefix(downloadPrefix) {
            try? FileManager.default.removeItem(atPath: (tmp as NSString).appendingPathComponent(name))
        }
    }

    /// Windows' verdict on a file's Authenticode signature: its signer, or nil.
    static func signer(_ path: String) -> String? {
        var subject = [WCHAR](repeating: 0, count: 1024)
        let w = Array(path.replacingOccurrences(of: "/", with: "\\").utf16) + [0]
        guard bromure_authenticode(w, &subject, UInt32(subject.count)) != 0 else { return nil }
        return String(decodingCString: subject, as: UTF16.self)
    }

    /// Throws unless `installer` is validly signed by the publisher that
    /// signed `own` (this program).
    static func verifyPublisher(_ installer: String, own: String) throws {
        guard let mine = signer(own) else {
            throw Failure(description: "this copy of Bromure isn't signed, so it can't check an update's publisher")
        }
        guard let theirs = signer(installer) else { throw Failure(description: "the update isn't signed") }
        guard theirs == mine else { throw Failure(description: "the update is signed by another publisher (\(theirs))") }
    }

    /// The installer downloaded, its SHA-256 and its publisher checked: its
    /// path. Nothing is left behind when a check fails.
    static func download(_ r: Release, own: String) async throws -> String {
        sweep()
        let data = try await get(r.url, timeout: 15 * 60)
        guard data.count <= maxInstaller else { throw Failure(description: "download: too large") }
        var h = [UInt8](repeating: 0, count: 32)
        let digest = data.withUnsafeBytes { p -> String in
            _ = p.baseAddress.map { bromure_sha256($0, p.count, &h) }
            return h.map { String(format: "%02x", $0) }.joined()
        }
        guard digest == r.sha256 else { throw Failure(description: "download: SHA-256 mismatch (\(digest))") }
        let dir = NSTemporaryDirectory() + downloadPrefix + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/BromureBrowser-setup.exe"
        do {
            try data.write(to: URL(fileURLWithPath: path))
            try verifyPublisher(path, own: own)
        } catch {
            try? FileManager.default.removeItem(atPath: dir)
            throw error
        }
        return path
    }

    /// Runs the installer silently (it asks for elevation: it installs per
    /// machine; it waits for this app to quit, replaces it and opens it again).
    static func install(_ path: String) -> Bool {
        let verb = Array("runas".utf16) + [0], file = Array(path.replacingOccurrences(of: "/", with: "\\").utf16) + [0]
        let args = Array("/S /UPDATE".utf16) + [0]
        let r = ShellExecuteW(nil, verb, file, args, nil, SW_SHOWNORMAL)
        return Int(bitPattern: UnsafeRawPointer(r)) > 32
    }
}
