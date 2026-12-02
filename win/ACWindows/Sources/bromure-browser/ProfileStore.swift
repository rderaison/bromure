import CWinPlatform
import Foundation
import SandboxEngine
import WinSDK

/// The browser's profiles on Windows (macOS: ProfileManager): macOS's
/// `Profile` model, in <UUID>/profile.json under %LOCALAPPDATA%\bromure\profiles
/// (macOS's layout and format, so a profile moves between the two), and for a
/// persistent profile its disk (profile.vhdx) and, encrypted, its key
/// (protected with DPAPI for this Windows user: macOS keeps it in the Keychain).
/// macOS's Profile (another imported module has a Profile too).
typealias BrowserProfile = SandboxEngine.Profile

final class ProfileStore: @unchecked Sendable {
    static let shared = ProfileStore()

    private let lock = NSLock()
    let directory = BrowserPaths.localAppData + "/bromure/profiles"

    private func file(_ id: Foundation.UUID) -> String { dataDirectory(id) + "/profile.json" }
    func dataDirectory(_ id: Foundation.UUID) -> String { directory + "/" + id.uuidString }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Every profile, by name; a first one ("Default") made if there's none.
    func all() -> [BrowserProfile] {
        lock.withLock {
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            var out: [BrowserProfile] = []
            for d in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] where Foundation.UUID(uuidString: d) != nil {
                if let data = FileManager.default.contents(atPath: directory + "/" + d + "/profile.json"),
                   let p = try? Self.decoder.decode(BrowserProfile.self, from: data) {
                    out.append(p)
                }
            }
            if out.isEmpty {
                var p = BrowserProfile(name: "Personal")
                p.settings.userAgent = ProfileSettings.windowsUserAgent
                writeLocked(p)
                out = [p]
            }
            return out.sorted { ($0.lastUsedAt ?? $0.createdAt) > ($1.lastUsedAt ?? $1.createdAt) }
        }
    }

    var hasProfiles: Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).contains {
            FileManager.default.fileExists(atPath: directory + "/" + $0 + "/profile.json")
        }
    }

    /// A profile's browsing data (its disk and key), the profile kept.
    func deleteData(_ id: Foundation.UUID) {
        lock.withLock {
            for f in ["profile.vhdx", "disk.key"] { try? FileManager.default.removeItem(atPath: dataDirectory(id) + "/" + f) }
        }
    }

    func profile(_ id: Foundation.UUID) -> BrowserProfile? { all().first { $0.id == id } }

    /// The one used last.
    var mostRecent: BrowserProfile { all()[0] }

    func save(_ p: BrowserProfile) { lock.withLock { writeLocked(p) } }

    private func writeLocked(_ p: BrowserProfile) {
        guard let data = try? Self.encoder.encode(p) else { return }
        try? FileManager.default.createDirectory(atPath: dataDirectory(p.id), withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: file(p.id)), options: .atomic)
    }

    func create(name: String, color: SandboxEngine.ProfileColor) -> BrowserProfile {
        var p = BrowserProfile(name: name, color: color)
        p.settings.userAgent = ProfileSettings.windowsUserAgent  // Chrome on this host's OS (macOS: Chrome on Mac)
        save(p)
        return p
    }

    func delete(_ id: Foundation.UUID) {
        lock.withLock {
            try? FileManager.default.removeItem(atPath: dataDirectory(id))
        }
    }

    func markUsed(_ id: Foundation.UUID) {
        guard var p = profile(id) else { return }
        p.lastUsedAt = Date()
        save(p)
    }

    // MARK: Persistent storage

    static let diskBytes: UInt64 = 20 << 30  // macOS's ProfileDisk.defaultSizeGB

    /// The profile's disk, made empty (dynamic) on first use: the guest
    /// formats it (config-agent). Returns the raw path HcsMachine is given
    /// (its .vhdx sibling is what attaches).
    func diskPath(for p: BrowserProfile) throws -> String {
        let dir = dataDirectory(p.id)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let vhdx = dir + "/profile.vhdx"
        if !FileManager.default.fileExists(atPath: vhdx) {
            let e = Array(vhdx.replacingOccurrences(of: "/", with: "\\").utf16 + [0]).withUnsafeBufferPointer {
                bromure_vhd_create_dynamic($0.baseAddress, Self.diskBytes)
            }
            guard e == 0 else { throw ValidationErrorText("profile disk \(vhdx): Win32 error \(e)") }
        }
        return dir + "/profile.img"
    }

    /// An encrypted profile's LUKS passphrase: made once, kept protected
    /// with DPAPI (this user on this machine).
    func diskKey(for p: BrowserProfile) throws -> String {
        let path = dataDirectory(p.id) + "/disk.key"
        if let blob = FileManager.default.contents(atPath: path), let key = Self.unprotect(blob) {
            return key
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard BCryptGenRandom(nil, &bytes, ULONG(bytes.count), ULONG(BCRYPT_USE_SYSTEM_PREFERRED_RNG)) >= 0 else {
            throw ValidationErrorText("no random bytes for the profile's key")
        }
        let key = bytes.map { String(format: "%02x", $0) }.joined()
        guard let blob = Self.protect(key) else { throw ValidationErrorText("DPAPI refused to protect the profile's key") }
        try FileManager.default.createDirectory(atPath: dataDirectory(p.id), withIntermediateDirectories: true)
        try blob.write(to: URL(fileURLWithPath: path), options: .atomic)
        return key
    }

    private static func protect(_ s: String) -> Data? {
        var input = Array(s.utf8)
        return input.withUnsafeMutableBufferPointer { b -> Data? in
            var inBlob = DATA_BLOB(cbData: DWORD(b.count), pbData: b.baseAddress)
            var out = DATA_BLOB()
            guard CryptProtectData(&inBlob, nil, nil, nil, nil, DWORD(CRYPTPROTECT_UI_FORBIDDEN), &out) else { return nil }
            defer { LocalFree(out.pbData) }
            return Data(bytes: out.pbData, count: Int(out.cbData))
        }
    }

    private static func unprotect(_ d: Data) -> String? {
        var input = [UInt8](d)
        return input.withUnsafeMutableBufferPointer { b -> String? in
            var inBlob = DATA_BLOB(cbData: DWORD(b.count), pbData: b.baseAddress)
            var out = DATA_BLOB()
            guard CryptUnprotectData(&inBlob, nil, nil, nil, nil, DWORD(CRYPTPROTECT_UI_FORBIDDEN), &out) else { return nil }
            defer { LocalFree(out.pbData) }
            return String(decoding: UnsafeBufferPointer(start: out.pbData, count: Int(out.cbData)), as: UTF8.self)
        }
    }
}
