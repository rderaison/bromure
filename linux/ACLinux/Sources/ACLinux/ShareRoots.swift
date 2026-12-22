import Foundation

/// The folders a server's admin lets every account share from, besides its
/// home folder: /etc/bromure-ac/share-roots, one full path per line, `#`
/// starting a comment line. No file: none (a new share comes only from the
/// home folder, as before).
///
/// Trusted only as root's: the file and every folder above it must be
/// owned by root and writable by no one else, none of them a link;
/// otherwise it is ignored, with a log line saying why. A listed folder
/// that is a link (or under one) is taken as where it leads. An entry is ignored (logged) when
/// it isn't a full path, is "/", can't be looked at, or holds or lies in
/// one of Bromure's own folders: those stay refused whatever the list says
/// (ShareRules rules 1 and 3 are judged first anyway).
enum ShareRoots {
    /// Where the list is.
    static let path = "/etc/bromure-ac/share-roots"
    private static let said = NSLock()
    nonisolated(unsafe) private static var saidLines: Set<String> = []

    /// Why the list or an entry is ignored, to stderr (the journal), each
    /// reason said once per daemon.
    // @port-skip linux-only: ShareRoots
    static func logOnce(_ line: String) {
        said.lock()
        let first = saidLines.insert(line).inserted
        said.unlock()
        if first { FileHandle.standardError.write(Data(("bromure-ac: " + path + ": " + line + "\n").utf8)) }
    }

    /// The list's folders as they really are (links resolved), those
    /// allowed: none when there's no list or it isn't trusted.
    // @port-skip linux-only: ShareRoots
    static func current(excluded: [String], mounts: [ShareRules.Mount]? = ShareRules.mounts(), path: String = ShareRoots.path,
                        owner: uid_t = 0, top: String = "/", say: (String) -> Void = logOnce) -> [String] {
        guard let text = trustedText(path: path, owner: owner, top: top, say: say) else { return [] }
        return entries(text, excluded: excluded, mounts: mounts, say: say)
    }

    /// The list's text, when it is root's alone: the file and every
    /// folder above it (up to `top`: "/", a test's own folder) owned by
    /// `owner` (root) and writable by no one else, none of them a link;
    /// nil (and why, said) otherwise; nil without a word when there's none.
    // @port-skip linux-only: ShareRoots
    static func trustedText(path: String = ShareRoots.path, owner: uid_t = 0, top: String = "/",
                            say: (String) -> Void = logOnce) -> String? {
        var st = stat()
        if lstat(path, &st) != 0 {
            let e = errno
            if e != ENOENT && e != ENOTDIR { say("ignored: it can't be looked at (\(String(cString: strerror(e))))") }
            return nil
        }
        let writable = mode_t(S_IWGRP | S_IWOTH)
        var dir = (path as NSString).deletingLastPathComponent
        while true {
            var ds = stat()
            guard lstat(dir, &ds) == 0 else { say("ignored: \(dir) can't be looked at"); return nil }
            guard ds.st_mode & S_IFMT == S_IFDIR else { say("ignored: \(dir), a folder above it, is a link"); return nil }
            guard ds.st_uid == owner, ds.st_mode & writable == 0 else {
                say("ignored: \(dir), a folder above it, must be root's and writable by no one else")
                return nil
            }
            if dir == top || dir == "/" || dir.isEmpty { break }
            dir = (dir as NSString).deletingLastPathComponent
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let e = errno
            say(e == ELOOP ? "ignored: it is a link" : "ignored: it can't be read (\(String(cString: strerror(e))))")
            return nil
        }
        defer { close(fd) }
        var fs = stat()
        guard fstat(fd, &fs) == 0 else { say("ignored: it can't be looked at"); return nil }
        guard fs.st_mode & S_IFMT == S_IFREG else { say("ignored: it isn't a plain file"); return nil }
        guard fs.st_uid == owner, fs.st_mode & writable == 0 else {
            say("ignored: it must be owned by root and writable by no one else")
            return nil
        }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while data.count <= 1 << 20 {
            let n = read(fd, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            data.append(contentsOf: buf[0..<n])
        }
        guard data.count <= 1 << 20 else { say("ignored: it is over 1 MiB"); return nil }
        guard let text = String(data: data, encoding: .utf8) else { say("ignored: it isn't UTF-8 text"); return nil }
        return text
    }

    /// `text`'s folders, each resolved, without those ignored (logged).
    // @port-skip linux-only: ShareRoots
    static func entries(_ text: String, excluded: [String], mounts: [ShareRules.Mount]?,
                        say: (String) -> Void = logOnce) -> [String] {
        // Bromure's own folders, wherever they are mounted again; none
        // readable: every entry ignored (nothing can be told apart).
        guard let mounts else { say("ignored: this server can't read where its folders are mounted"); return [] }
        let owns = excluded.compactMap(ShareRules.resolved).flatMap { ShareRules.aliases(of: $0, in: mounts) }
        var roots: [String] = []
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard line.hasPrefix("/") else { say("“\(line)” ignored: not a full path"); continue }
            guard let at = ShareRules.resolved(line) else { say("“\(line)” ignored: it can't be looked at"); continue }
            guard at != "/" else { say("“\(line)” ignored: the whole disk can't be listed"); continue }
            if let own = owns.first(where: { ShareRules.within($0, at) || ShareRules.within(at, $0) }) {
                say("“\(line)” ignored: it holds or is in Bromure's own data (\(own))")
                continue
            }
            if !roots.contains(at) { roots.append(at) }
        }
        return roots
    }
}
