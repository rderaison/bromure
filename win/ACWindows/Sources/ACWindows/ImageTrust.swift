import CWinPlatform
import Foundation
import Glibc
import WinSDK

/// An image's files as they're booted: each resolved, each checked.
// @port-skip linux-only: windows-only: the daemon's image trust check (Linux: ImageTrust over modes)
public struct CheckedImage: Sendable, Equatable {
    public let dir: String
    public let kernel: String
    public let initrd: String
    public let baseImage: String
    public let cmdline: String
    public let kernelRelease: String
}

/// Whether an image dir only this user (or the system) could have written,
/// judged on what would boot: Linux's ImageTrust
/// (linux/ACLinux/Sources/ACLinux/ImageTrust.swift) with Windows' ACLs in
/// place of modes. The dir and each file, by real path (links and
/// junctions resolved; one that can't be refused):
/// - owned by this user, SYSTEM, Administrators or TrustedInstaller (Linux:
///   this user or root);
/// - writable by nobody else (no allow ACE that gives another SID write,
///   delete or permission rights; Linux: no group/other write, no ACL).
/// Every directory above, up to the drive's root, the same, except that
/// others may *create* entries in it (C:\ lets Authenticated Users make
/// folders, as /tmp lets anyone): what they can't do is delete, rename or
/// re-permission ours. A file that isn't there is left to the boot to say so.
// @port-skip linux-only: windows-only: the daemon's image trust check
public enum ImageTrust {
    // @port-skip linux-only: windows-only: see ImageTrust
    public struct Problem: Error, Equatable, Sendable {
        public let path: String
        public let why: String
        /// What the user can do themselves, when the path is theirs.
        public let fix: String?
    }

    static let files = ["base.img", "vmlinuz", "initrd.img", "cmdline", "kernel-release"]

    /// SYSTEM, Administrators, TrustedInstaller: as root on Linux.
    static let systemSIDs: Set<String> = ["S-1-5-18", "S-1-5-32-544",
                                          "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"]

    // @port-skip linux-only: windows-only: see ImageTrust
    public static func check(_ dir: String, uid: uid_t = getuid()) -> Result<CheckedImage, Problem> {
        guard let realDir = realPath(dir) else {
            return .failure(Problem(path: dir, why: "\(dir) can't be resolved (\(String(cString: strerror(errno))))", fix: nil))
        }
        if let p = judge(realDir, ancestor: false) ?? ancestors(of: realDir) { return .failure(p) }
        var resolved: [String: String] = [:]
        for f in files {
            let path = realDir + "/" + f
            guard FileManager.default.fileExists(atPath: path) else { resolved[f] = path; continue }
            guard let real = realPath(path) else {
                return .failure(Problem(path: path, why: "\(path) can't be resolved (\(String(cString: strerror(errno))))", fix: nil))
            }
            if let p = judge(real, ancestor: false) ?? ancestors(of: real) { return .failure(p) }
            resolved[f] = real
        }
        return .success(CheckedImage(dir: realDir, kernel: resolved["vmlinuz"]!, initrd: resolved["initrd.img"]!,
                                     baseImage: resolved["base.img"]!, cmdline: resolved["cmdline"]!,
                                     kernelRelease: resolved["kernel-release"]!))
    }

    /// One path: its owner and its DACL (see the type's comment).
    // @port-skip linux-only: windows-only: see ImageTrust
    static func judge(_ path: String, ancestor: Bool) -> Problem? {
        var owner: PSID? = nil
        var dacl: PACL? = nil
        var sd: PSECURITY_DESCRIPTOR? = nil
        let r = SecureDir.withWide(path) {
            GetNamedSecurityInfoW($0, SE_FILE_OBJECT, SECURITY_INFORMATION(OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION),
                                  &owner, nil, &dacl, nil, &sd)
        }
        guard r == ERROR_SUCCESS, let sd else {
            return Problem(path: path, why: "\(path) can't be read (Win32 error \(r))", fix: nil)
        }
        defer { LocalFree(sd) }
        let ownerSID = SecureDir.sidString(owner)
        let mine = ownerSID == SecureDir.userSID
        guard mine || systemSIDs.contains(ownerSID) else {
            return Problem(path: path, why: "\(path) belongs to \(ownerSID), not this user", fix: nil)
        }
        if let w = writers(dacl, ancestor: ancestor), !w.isEmpty {
            return Problem(path: path, why: "\(path) is writable by \(w.joined(separator: ", "))",
                           fix: mine ? "icacls \"\(path.replacingOccurrences(of: "/", with: "\\"))\" /inheritance:r /grant:r \"%USERNAME%:F\" SYSTEM:F" : nil)
        }
        return nil
    }

    /// SIDs other than this user and the system ones that an allow ACE
    /// lets write (or, for an ancestor, delete, rename or re-permission:
    /// creating entries is let through). nil DACL: everyone, everything.
    // @port-skip linux-only: windows-only: see ImageTrust
    static func writers(_ dacl: PACL?, ancestor: Bool) -> [String]? {
        guard let dacl else { return ["Everyone (no DACL)"] }
        let trusted = systemSIDs.union([SecureDir.userSID, "S-1-3-4" /* OWNER RIGHTS */, "S-1-3-0" /* CREATOR OWNER */])
        var mask = DWORD(DELETE) | DWORD(WRITE_DAC) | DWORD(WRITE_OWNER) | DWORD(GENERIC_ALL) | DWORD(FILE_DELETE_CHILD)
        if !ancestor {
            mask |= DWORD(FILE_WRITE_DATA | FILE_APPEND_DATA | FILE_WRITE_EA | FILE_WRITE_ATTRIBUTES) | DWORD(GENERIC_WRITE)
        }
        var out: [String] = []
        for i in 0..<DWORD(dacl.pointee.AceCount) {
            var ace: LPVOID? = nil
            guard GetAce(dacl, i, &ace), let ace else { continue }
            let header = ace.assumingMemoryBound(to: ACE_HEADER.self).pointee
            guard header.AceType == BYTE(ACCESS_ALLOWED_ACE_TYPE) else { continue }
            // An inherit-only ACE applies to children, not to this object.
            if header.AceFlags & BYTE(INHERIT_ONLY_ACE) != 0 { continue }
            let allowed = ace.assumingMemoryBound(to: ACCESS_ALLOWED_ACE.self)
            guard allowed.pointee.Mask & mask != 0 else { continue }
            let sidPtr = UnsafeMutableRawPointer(mutating: ace) + MemoryLayout<ACCESS_ALLOWED_ACE>.offset(of: \.SidStart)!
            let sid = SecureDir.sidString(PSID(sidPtr))
            if !trusted.contains(sid) { out.append(sid) }
        }
        return out
    }

    /// Every directory above `path`, up to the drive's root.
    // @port-skip linux-only: windows-only: see ImageTrust
    static func ancestors(of path: String) -> Problem? {
        var dir = (path as NSString).deletingLastPathComponent
        while !dir.isEmpty {
            if let p = judge(dir, ancestor: true) { return p }
            let up = (dir as NSString).deletingLastPathComponent
            if up == dir || up.isEmpty || up.hasSuffix(":") { break }
            dir = up
        }
        return nil
    }

    // @port-skip linux-only: windows-only: see ImageTrust
    static func realPath(_ path: String) -> String? {
        guard let r = realpath(path, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }
}
