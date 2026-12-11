import CWinPlatform
import Foundation
import Glibc
import WinSDK

/// Directories the server trusts (its state, its runtime sockets): Linux's
/// SecureDir (linux/ACLinux/Sources/ACLinux/SecureDir.swift) with Windows'
/// permissions. There, a directory must be this user's, not a link, and
/// writable by nobody else (mode 0700). Here:
/// - not a reparse point (a symbolic link or a junction): refused;
/// - owned by this user (its owner SID is the process token's user);
/// - its DACL grants write access to nobody but this user, SYSTEM and the
///   Administrators group (who can take any file anyway). A directory made
///   here gets exactly that, protected from inheritance: the 0700 analogue.
///   One that grants more (made by something else, or under a permissive
///   parent) is taken back to it, as Linux makes a group-writable one 0700.
///
/// The functions return an open descriptor of the directory (the POSIX
/// layer's open with O_DIRECTORY), as on Linux.
// @port-skip linux-only: windows-only: trusted directories with ACLs (Linux: SecureDir over modes)
enum SecureDir {
    struct Untrusted: Error, CustomStringConvertible {
        let path: String, why: String
        // @port-skip linux-only: windows-only: see SecureDir
        var description: String { "refusing \(path): \(why)" }
    }

    /// The process's user SID, as a string ("S-1-5-21-…").
    // @port-skip linux-only: windows-only: see SecureDir
    static let userSID: String = {
        var token: HANDLE? = nil
        guard OpenProcessToken(GetCurrentProcess(), DWORD(TOKEN_QUERY), &token), let token else { return "" }
        defer { CloseHandle(token) }
        var size: DWORD = 0
        _ = GetTokenInformation(token, TokenUser, nil, 0, &size)
        let buf = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { buf.deallocate() }
        guard GetTokenInformation(token, TokenUser, buf, size, &size) else { return "" }
        let user = buf.assumingMemoryBound(to: TOKEN_USER.self).pointee
        var str: LPWSTR? = nil
        guard ConvertSidToStringSidW(user.User.Sid, &str), let str else { return "" }
        defer { LocalFree(str) }
        return String(decodingCString: str, as: UTF16.self)
    }()

    /// Owner-only, protected: this user and SYSTEM (the 0700 analogue).
    // @port-skip linux-only: windows-only: see SecureDir
    static var privateSDDL: String { "O:\(userSID)D:P(A;OICI;FA;;;\(userSID))(A;OICI;FA;;;SY)" }

    /// An open descriptor of directory `path` (made private when `create`
    /// and missing; its parents too, unchecked), checked.
    // @port-skip linux-only: windows-only: see SecureDir
    static func open(_ path: String, create: Bool) throws -> Int32 {
        if create, !FileManager.default.fileExists(atPath: path) {
            let parent = (path as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            try makePrivateDirectory(path)
        }
        try check(path)
        let fd = Glibc.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Untrusted(path: path, why: String(cString: strerror(errno))) }
        return fd
    }

    /// `name` inside the checked directory `dir` (whose path is `path`'s parent).
    // @port-skip linux-only: windows-only: see SecureDir
    static func openAt(_ dir: Int32, _ name: String, create: Bool, path: String) throws -> Int32 {
        try open(path, create: create)
    }

    /// Creates `path` with the private, protected DACL.
    // @port-skip linux-only: windows-only: see SecureDir
    static func makePrivateDirectory(_ path: String) throws {
        var sd: PSECURITY_DESCRIPTOR? = nil
        let ok = withWide(privateSDDL) { ConvertStringSecurityDescriptorToSecurityDescriptorW($0, DWORD(SDDL_REVISION_1), &sd, nil) }
        guard ok, let sd else { throw Untrusted(path: path, why: "no security descriptor (\(GetLastError()))") }
        defer { LocalFree(sd) }
        var sa = SECURITY_ATTRIBUTES(nLength: DWORD(MemoryLayout<SECURITY_ATTRIBUTES>.size), lpSecurityDescriptor: sd, bInheritHandle: false)
        let made = withWide(path) { CreateDirectoryW($0, &sa) }
        if !made && GetLastError() != ERROR_ALREADY_EXISTS {
            throw Untrusted(path: path, why: "can't create it (\(GetLastError()))")
        }
    }

    /// The checks (see the type's comment); a directory that grants others
    /// write access is made private.
    // @port-skip linux-only: windows-only: see SecureDir
    static func check(_ path: String) throws {
        let attrs = withWide(path) { GetFileAttributesW($0) }
        guard attrs != INVALID_FILE_ATTRIBUTES else { throw Untrusted(path: path, why: "missing (\(GetLastError()))") }
        guard attrs & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 else { throw Untrusted(path: path, why: "not a directory") }
        guard attrs & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) == 0 else { throw Untrusted(path: path, why: "a symbolic link or junction") }
        var owner: PSID? = nil
        var dacl: PACL? = nil
        var sd: PSECURITY_DESCRIPTOR? = nil
        let r = withWide(path) {
            GetNamedSecurityInfoW($0, SE_FILE_OBJECT, SECURITY_INFORMATION(OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION),
                                  &owner, nil, &dacl, nil, &sd)
        }
        guard r == ERROR_SUCCESS, let sd else { throw Untrusted(path: path, why: "can't read its security (\(r))") }
        defer { LocalFree(sd) }
        let ownerSID = sidString(owner)
        // Administrators own what an elevated process made; that's still not
        // another user.
        guard ownerSID == userSID || ownerSID == "S-1-5-32-544" else {
            throw Untrusted(path: path, why: "owned by \(ownerSID), not this user")
        }
        if let writers = foreignWriters(dacl), !writers.isEmpty {
            try restrict(path)
            FileHandle.standardError.write(Data("bromure-ac: \(path) was writable by \(writers.joined(separator: ", ")); made private\n".utf8))
        }
    }

    /// SIDs other than this user, SYSTEM, Administrators and the owner
    /// rights that an allow ACE gives write access to. nil: a NULL DACL
    /// (everyone, everything).
    // @port-skip linux-only: windows-only: see SecureDir
    static func foreignWriters(_ dacl: PACL?) -> [String]? {
        guard let dacl else { return ["Everyone (no DACL)"] }
        let trusted: Set<String> = [userSID, "S-1-5-18", "S-1-5-32-544", "S-1-3-4"]
        let writeMask = DWORD(FILE_WRITE_DATA | FILE_APPEND_DATA | FILE_WRITE_EA | FILE_WRITE_ATTRIBUTES)
            | DWORD(DELETE) | DWORD(WRITE_DAC) | DWORD(WRITE_OWNER) | DWORD(GENERIC_WRITE) | DWORD(GENERIC_ALL)
            | DWORD(FILE_DELETE_CHILD)
        var out: [String] = []
        for i in 0..<DWORD(dacl.pointee.AceCount) {
            var ace: LPVOID? = nil
            guard GetAce(dacl, i, &ace), let ace else { continue }
            let header = ace.assumingMemoryBound(to: ACE_HEADER.self).pointee
            guard header.AceType == BYTE(ACCESS_ALLOWED_ACE_TYPE) else { continue }
            let allowed = ace.assumingMemoryBound(to: ACCESS_ALLOWED_ACE.self)
            guard allowed.pointee.Mask & writeMask != 0 else { continue }
            let sidPtr = UnsafeMutableRawPointer(mutating: ace) + MemoryLayout<ACCESS_ALLOWED_ACE>.offset(of: \.SidStart)!
            let sid = sidString(PSID(sidPtr))
            if !trusted.contains(sid) { out.append(sid) }
        }
        return out
    }

    /// Replaces the directory's DACL with the private one (protected).
    // @port-skip linux-only: windows-only: see SecureDir
    static func restrict(_ path: String) throws {
        var sd: PSECURITY_DESCRIPTOR? = nil
        let ok = withWide(privateSDDL) { ConvertStringSecurityDescriptorToSecurityDescriptorW($0, DWORD(SDDL_REVISION_1), &sd, nil) }
        guard ok, let sd else { throw Untrusted(path: path, why: "no security descriptor") }
        defer { LocalFree(sd) }
        var present: WindowsBool = false, defaulted: WindowsBool = false
        var dacl: PACL? = nil
        GetSecurityDescriptorDacl(sd, &present, &dacl, &defaulted)
        let r = withWide(path) {
            SetNamedSecurityInfoW(UnsafeMutablePointer(mutating: $0), SE_FILE_OBJECT,
                                  SECURITY_INFORMATION(DWORD(DACL_SECURITY_INFORMATION) | DWORD(PROTECTED_DACL_SECURITY_INFORMATION)),
                                  nil, nil, dacl, nil)
        }
        guard r == ERROR_SUCCESS else { throw Untrusted(path: path, why: "writable by others and can't be made private (\(r))") }
    }

    // @port-skip linux-only: windows-only: see SecureDir
    static func sidString(_ sid: PSID?) -> String {
        guard let sid else { return "" }
        var str: LPWSTR? = nil
        guard ConvertSidToStringSidW(sid, &str), let str else { return "" }
        defer { LocalFree(str) }
        return String(decodingCString: str, as: UTF16.self)
    }

    // @port-skip linux-only: windows-only: see SecureDir
    static func withWide<R>(_ s: String, _ body: (UnsafePointer<WCHAR>) -> R) -> R {
        var w = Array(s.utf16)
        w.append(0)
        return w.withUnsafeBufferPointer { body($0.baseAddress!) }
    }

    /// The runtime dir, from its parent down: a descriptor of
    /// `runtimeDir`, both levels checked.
    // @port-skip linux-only: windows-only: see SecureDir
    static func runtime(_ runtimeDir: String, create: Bool) throws -> Int32 {
        let parent = (runtimeDir as NSString).deletingLastPathComponent
        let p = try open(parent, create: create)
        defer { close(p) }
        return try openAt(p, (runtimeDir as NSString).lastPathComponent, create: create, path: runtimeDir)
    }

    /// Runs `body` on a thread of its own (blocking work off the cooperative pool).
    // @port-skip linux-only: windows-only: Linux daemon plumbing, shared
    static func offPool<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in
            let t = Thread { c.resume(returning: body()) }
            t.stackSize = 1 << 20
            t.start()
        }
    }
}
