#if os(macOS)
import Foundation
import Darwin

/// An upload's last step on a Mac (HostExec's file op `rename`, the twin of
/// bromure-agentd.py's `_replace_staged`): put the complete file `staged`
/// (beside `dest`, same volume) in place of `dest`.
///
/// A new destination is a rename. An existing one is too, once the staged
/// file carries everything the file had besides its bytes: owner and group,
/// mode, ACL and every extended attribute (copyfile's COPYFILE_SECURITY |
/// COPYFILE_XATTR). Where that can't be reproduced (an owner this user can't
/// give), the rename is refused (an ACL that denies deleting the file) or the
/// file has other hard links, a rename would change it or can't, so its
/// own inode gets the new bytes instead: its metadata and its links stay as
/// they are, the upload no longer atomic there (the staged copy is complete
/// and local, so only a full disk can stop it part-way).
enum StagedReplace {
    /// nil when `dest` holds the new contents, otherwise why not.
    /// `across`: a target on another volume may be staged again over
    /// there (never twice).
    static func replace(_ staged: String, onto dest: String, across: Bool = true) -> String? {
        var st = stat()
        guard stat(dest, &st) == 0 else {
            // The staged file is owner-only while it fills: a new file gets
            // a plain write's mode — the process's umask, not the usual one
            // assumed (CWE-732: under umask 077 that was world-readable).
            _ = chmod(staged, newFileMode(in: (dest as NSString).deletingLastPathComponent))
            if Darwin.rename(staged, dest) == 0 { return nil }
            // A dangling symlink into another volume (EXDEV): staged again
            // over there, then renamed. A busy target: written through, as
            // a plain write did.
            let e = errno
            guard e == EXDEV || e == EBUSY else { return String(cString: strerror(e)) }
            if e == EXDEV, across, let done = replaceAcross(staged, onto: dest) { return done.failure }
            return writeInPlace(staged, into: dest, create: true)
        }
        if st.st_nlink > 1 || !copyMetadata(from: dest, to: staged, expected: st) {
            return writeInPlace(staged, into: dest)
        }
        if Darwin.rename(staged, dest) == 0 { return nil }
        // Refused (an ACL that denies deleting the file, say): the file's own
        // permissions may still allow writing it, as a plain write did. So
        // too a symlink's target on another volume (EXDEV) or a busy file,
        // which can't be renamed onto from beside the link.
        let e = errno
        guard e == EACCES || e == EPERM || e == EXDEV || e == EBUSY else { return String(cString: strerror(e)) }
        // Across volumes: staged again on the target's own, so it still
        // lands in one step (CWE-459).
        if e == EXDEV, across, let done = replaceAcross(staged, onto: dest) { return done.failure }
        return writeInPlace(staged, into: dest)
    }

    /// The mode a plain write would give a new file in `dir`: a probe file
    /// created there the normal way (0666 and the umask; there is no call
    /// that reads the umask without setting it, under other threads), then
    /// removed. Owner-only when no file can be made there.
    static func newFileMode(in dir: String) -> mode_t {
        let probe = (dir as NSString).appendingPathComponent(".bromure-\(UUID().uuidString).mode")
        let fd = open(probe, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
        guard fd >= 0 else { return 0o600 }
        defer { close(fd); unlink(probe) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return 0o600 }
        return st.st_mode & 0o777
    }

    /// The outcome of a step that ran: nil `failure` when it worked.
    struct Done { var failure: String? }

    /// `dest` is on another volume than `staged` (a symlink's target): copy
    /// `staged` to a fresh file beside `dest`, on its volume, and replace
    /// `dest` from there — in one step, as on the same volume. A copy that
    /// fails (a full disk, a read error) leaves `dest` untouched (CWE-459).
    /// nil when no file can be made there (the folder isn't writable): the
    /// caller writes in place, with a backup.
    private static func replaceAcross(_ staged: String, onto dest: String) -> Done? {
        let tmp = ((dest as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent(".bromure-\(UUID().uuidString).part")
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        makeReadable(staged)
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // A write the volume deferred (a full or remote one) fails at the
        // flush or the close: the copy failed, and `dest` stays (CWE-459).
        if let failed = copyAll(from: staged, to: out) ?? finish(out) {
            try? out.close()
            unlink(tmp)
            return Done(failure: failed)
        }
        if let failure = replace(tmp, onto: dest, across: false) {
            unlink(tmp)
            return Done(failure: failure)
        }
        unlink(staged)
        return Done(failure: nil)
    }

    /// Flush `out` to disk and close it; nil when both went. A write the
    /// volume deferred (a full or remote one) is only reported here, so a
    /// copy isn't complete until this says so.
    static func finish(_ out: FileHandle) -> String? {
        do {
            try out.synchronize()
            try out.close()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// `src`'s bytes, written from `out`'s offset on; nil when all went.
    private static func copyAll(from src: String, to out: FileHandle) -> String? {
        guard let input = FileHandle(forReadingAtPath: src) else { return String(cString: strerror(errno)) }
        defer { try? input.close() }
        return copyAll(from: input, to: out)
    }

    /// `input`'s bytes from its offset on, written from `out`'s; nil when all went.
    private static func copyAll(from input: FileHandle, to out: FileHandle) -> String? {
        do {
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try out.write(contentsOf: chunk)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private static func copyMetadata(from src: String, to dst: String, expected st: stat) -> Bool {
        // The staged file's own attributes go first: the result is exactly
        // the destination's set.
        let size = listxattr(dst, nil, 0, XATTR_NOFOLLOW)
        if size > 0 {
            var buf = [CChar](repeating: 0, count: size)
            let n = listxattr(dst, &buf, size, XATTR_NOFOLLOW)
            if n > 0 {
                for name in String(decoding: buf[..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    .split(separator: "\0") {
                    _ = removexattr(dst, String(name), XATTR_NOFOLLOW)
                }
            }
        }
        guard copyfile(src, dst, nil, copyfile_flags_t(COPYFILE_SECURITY | COPYFILE_XATTR)) == 0 else { return false }
        // copyfile doesn't fail when it can't give the owner: check.
        var got = stat()
        guard stat(dst, &got) == 0 else { return false }
        return got.st_uid == st.st_uid && got.st_gid == st.st_gid
            && (got.st_mode & 0o7777) == (st.st_mode & 0o7777)
    }

    /// The open file's mode when it has set-user-ID / set-group-ID bits —
    /// what a write by a user who isn't root strips (macOS, as Linux) —
    /// read before the write; nil when there are none to keep.
    static func setIDMode(_ fd: Int32) -> mode_t? {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & 0o6000 != 0 else { return nil }
        return st.st_mode & 0o7777
    }

    /// Put back the set-id bits the write stripped, through the same
    /// descriptor. nil when the file has its mode again; otherwise why not:
    /// the bytes are in, but it isn't the file it was (CWE-732), so the
    /// upload says so rather than succeed.
    static func restoreSetID(_ fd: Int32, _ kept: mode_t?, path: String) -> String? {
        guard let kept else { return nil }
        var st = stat()
        if fstat(fd, &st) == 0, st.st_mode & 0o7777 == kept { return nil }
        _ = fchmod(fd, kept)
        if fstat(fd, &st) == 0, st.st_mode & 0o7777 == kept { return nil }
        return "\(path) was written, but its set-user-ID/set-group-ID permissions were cleared and could not be restored"
    }

    /// Write `staged`'s bytes into `dest` itself (its inode, links and
    /// metadata stay). It needs only what a plain upload needs, write access
    /// to `dest` (CWE-732): the staged file — this user's own — is made
    /// readable first, and `dest` is opened write-only. And it is never
    /// destructive (CWE-459): a new file is filled under a name of its own
    /// and only then renamed into place (`createNew`), an existing one gets its old bytes back from a copy taken
    /// first (owner-only, beside `staged`; kept and named in the error if
    /// even that fails). A `dest` this user may not read (write-only 0200)
    /// can't be copied aside: it is written as a plain upload would, without.
    ///
    /// `noFollow`: `dest` is a file that appeared while this upload created
    /// it (`createNew`), not one the user named: only a regular file there
    /// itself is written — never through a symlink planted there meanwhile,
    /// which would carry the upload to a file outside its path (CWE-59).
    static func writeInPlace(_ staged: String, into dest: String, create: Bool = false,
                             noFollow: Bool = false) -> String? {
        makeReadable(staged)
        if create {
            var st = stat()
            if stat(dest, &st) != 0 { return createNew(staged, at: dest) }
        }
        // No-follow: not through a symlink, and no wait on a FIFO's reader.
        let guarded = noFollow ? O_NOFOLLOW | O_NONBLOCK : 0
        let fd = open(dest, O_WRONLY | O_CLOEXEC | guarded)
        let appeared = "\(dest): something other than a file appeared there during the upload (a symlink?); not written through"
        guard fd >= 0 else {
            if noFollow, errno == ELOOP || errno == ENXIO { return appeared }
            return String(cString: strerror(errno))
        }
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? out.close() }
        var wst = stat()
        if noFollow, fstat(fd, &wst) != 0 || (wst.st_mode & S_IFMT) != S_IFREG { return appeared }
        // Set-id bits a write strips: read now, put back after (CWE-732).
        let kept = setIDMode(fd)
        var backup: String?
        let rfd = open(dest, O_RDONLY | O_CLOEXEC | guarded)
        if rfd >= 0 {
            let input = FileHandle(fileDescriptor: rfd, closeOnDealloc: true)
            defer { try? input.close() }
            // The copy aside comes from the very file being written.
            var rst = stat()
            if noFollow, fstat(rfd, &rst) != 0 || rst.st_dev != wst.st_dev || rst.st_ino != wst.st_ino {
                return "\(dest) changed during the upload; not written"
            }
            let path = ((staged as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent(".bromure-\(UUID().uuidString).old")
            let bfd = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard bfd >= 0 else { return String(cString: strerror(errno)) }
            let old = FileHandle(fileDescriptor: bfd, closeOnDealloc: true)
            // A backup cut short would put the wrong bytes back.
            if let copied = copyAll(from: input, to: old) ?? finish(old) {
                try? old.close()
                unlink(path)
                return copied
            }
            backup = path
        } else if errno != EACCES && errno != EPERM {
            if noFollow, errno == ELOOP { return appeared }
            return String(cString: strerror(errno))
        }
        func fill(_ from: String) -> String? {
            do {
                try out.seek(toOffset: 0)
                if let failure = copyAll(from: from, to: out) { return failure }
                try out.truncate(atOffset: try out.offset())
                try out.synchronize()
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        if let failure = fill(staged) {
            guard let backup else { return failure }
            if let again = fill(backup) {
                return "\(dest): the write failed (\(failure)) and its old contents couldn't be put back (\(again)); they are saved in \(backup)"
            }
            _ = restoreSetID(fd, kept, path: dest)   // the write's own error is the one to report
            unlink(backup)
            return failure
        }
        if let backup { unlink(backup) }
        if let failure = restoreSetID(fd, kept, path: dest) { return failure }
        unlink(staged)
        return nil
    }

    /// `dest` doesn't exist (or is a dangling symlink, into another volume
    /// maybe): `staged`'s bytes go into a file of this upload's own, beside
    /// where `dest` leads, renamed into place once complete. A copy that
    /// fails removes only that file — never the name `dest`, where another
    /// writer may have put a finished file of its own meanwhile, which a
    /// check of the name followed by its removal couldn't rule out
    /// (CWE-362). The mode a plain write would give it — 0666 and the umask
    /// and the folder's ACL (`newFileMode`), never a fixed 0644 (CWE-732).
    /// And it lands only where nothing is yet (`renameNoReplace`): a file
    /// another writer put there while this one copied is kept, and written
    /// in place as the existing file it now is — its inode, metadata and
    /// links stay, with the usual backup — as the exclusive create this
    /// replaced did (CWE-362). That file is the one at `target`, the name
    /// the rename was refused at, written only if it is a regular file
    /// there: a symlink planted there meanwhile is not followed (CWE-59) —
    /// the upload fails instead.
    static func createNew(_ staged: String, at dest: String) -> String? {
        let target = resolvedTarget(dest)
        let folder = (target as NSString).deletingLastPathComponent
        let tmp = (folder as NSString).appendingPathComponent(".bromure-\(UUID().uuidString).part")
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return String(cString: strerror(errno)) }
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        if let failure = copyAll(from: staged, to: out) ?? finish(out) {
            try? out.close()
            unlink(tmp)
            return failure
        }
        _ = chmod(tmp, newFileMode(in: folder))
        guard renameNoReplace(tmp, target) == 0 else {
            let e = errno
            unlink(tmp)
            if e == EEXIST { return writeInPlace(staged, into: target, noFollow: true) }
            return String(cString: strerror(e))
        }
        unlink(staged)
        return nil
    }

    /// Rename `src` to `dst` only if nothing is at `dst`, in one step: -1
    /// with EEXIST otherwise, `src` left where it is. renamex_np's
    /// RENAME_EXCL; where the volume lacks it, a hard link (which never
    /// replaces either) and the removal of `src`.
    static func renameNoReplace(_ src: String, _ dst: String) -> Int32 {
        if renamex_np(src, dst, UInt32(RENAME_EXCL)) == 0 { return 0 }
        let e = errno
        guard e == ENOTSUP || e == EINVAL else { return -1 }
        guard link(src, dst) == 0 else { return -1 }
        unlink(src)
        return 0
    }

    /// Where `path` leads: its symlinks followed (a dangling one's target
    /// too, which realpath(3) won't give), at most 32 deep.
    static func resolvedTarget(_ path: String) -> String {
        var p = path
        for _ in 0..<32 {
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let n = readlink(p, &buf, Int(PATH_MAX))
            guard n > 0 else { return p }
            let link = String(decoding: buf[..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            p = link.hasPrefix("/") ? link
                : ((p as NSString).deletingLastPathComponent as NSString).appendingPathComponent(link)
        }
        return p
    }

    /// The staged file is this user's own, but may carry `dest`'s mode and
    /// ACL by now (`copyMetadata`, before a refused rename): write-only
    /// 0200, an ACL denying reading or deleting it. Readable and removable
    /// again, before it is read.
    private static func makeReadable(_ staged: String) {
        if let empty = acl_init(0) {
            _ = acl_set_file(staged, ACL_TYPE_EXTENDED, empty)
            acl_free(UnsafeMutableRawPointer(empty))
        }
        _ = chmod(staged, 0o600)
    }
}
#endif
