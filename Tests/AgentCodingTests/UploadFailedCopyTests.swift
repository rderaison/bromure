import Testing
import Foundation
import Darwin
@testable import bromure_ac

// Regression (CWE-459): an upload whose rename fell back to writing the
// destination in place (a symlink's target on another filesystem, a busy or
// hard-linked file) left it half new, half old when the copy failed part-way
// — a full disk, a read error — while the upload reported the error.
@Suite("A failed in-place upload leaves the destination as it was", .serialized)
struct UploadFailedCopyTests {
    private static let python = "/usr/bin/python3"
    private static let agentd = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/AgentCoding/Resources/vm-setup/bromure-agentd.py")

    private func dir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("failcopy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Runs `body` with bromure-agentd loaded as `m`, `d` a scratch folder,
    /// and `fail_after(path, n)`: copies out of `path` stop with ENOSPC once
    /// `n` bytes went (a disk that fills up part-way).
    private func agentd(_ body: String, in d: URL) throws -> (Int32, String) {
        let py = Process()
        py.executableURL = URL(fileURLWithPath: Self.python)
        py.arguments = ["-I", "-c", """
            import importlib.util, sys, os, errno, shutil
            s = importlib.util.spec_from_file_location('agentd', sys.argv[1])
            m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
            d = sys.argv[2]
            real_copy = shutil.copyfileobj
            def fail_after(path, n):
                def copy(src, dst, length=0):
                    if getattr(src, 'name', None) == path:
                        dst.write(src.read(n))
                        raise OSError(errno.ENOSPC, 'No space left on device')
                    return real_copy(src, dst, length)
                m.shutil.copyfileobj = copy
            def stage(name, data):
                p = os.path.join(d, name); open(p, 'w').write(data); return p
            def leftovers():
                return sorted(f for f in os.listdir(d) if f.startswith('.bromure-'))

            """ + body, Self.agentd.path, d.path]
        let err = Pipe(); py.standardError = err
        try py.run(); py.waitUntilExit()
        return (py.terminationStatus, String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    @Test("A hard-linked file whose in-place copy fails part-way keeps its old bytes",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func hardLinkedFullDisk() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            dest = stage('f', 'old data, the original'); os.link(dest, os.path.join(d, 'other'))
            staged = stage('.f.part', 'NEW DATA, the replacement, longer')
            fail_after(staged, 4)
            r = m._file_op({'op': 'rename', 'path': staged, 'dest': dest})
            assert r['exit_code'] == 1 and 'No space' in r['error'], r
            assert open(dest).read() == 'old data, the original', open(dest).read()
            assert open(os.path.join(d, 'other')).read() == 'old data, the original'
            assert leftovers() == [], leftovers()
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    @Test("Across filesystems the upload is staged beside the target and renamed: a failed copy touches nothing",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func crossDevice() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            real_replace = os.replace
            def xdev_from_staged(a, b):
                # Only the staged file is "on another filesystem".
                if os.path.basename(a).startswith('.up'):
                    raise OSError(errno.EXDEV, 'Invalid cross-device link')
                return real_replace(a, b)
            m.os.replace = xdev_from_staged
            dest = stage('f', 'old data, the original')
            ino = os.stat(dest).st_ino
            staged = stage('.up1.part', 'NEW DATA, the replacement')
            fail_after(staged, 4)
            r = m._file_op({'op': 'rename', 'path': staged, 'dest': dest})
            assert r['exit_code'] == 1, r
            assert open(dest).read() == 'old data, the original'
            assert leftovers() == [], leftovers()
            m.shutil.copyfileobj = real_copy
            # And when it goes: one rename from beside the target.
            r = m._file_op({'op': 'rename', 'path': staged, 'dest': dest})
            assert r == {'exit_code': 0}, r
            assert open(dest).read() == 'NEW DATA, the replacement'
            assert os.stat(dest).st_ino != ino
            assert not os.path.exists(staged) and leftovers() == [], leftovers()
            # A new file the same way.
            staged = stage('.up2.part', 'fresh')
            r = m._file_op({'op': 'rename', 'path': staged, 'dest': os.path.join(d, 'new')})
            assert r == {'exit_code': 0}, r
            assert open(os.path.join(d, 'new')).read() == 'fresh' and leftovers() == []
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    @Test("A new file that can't be staged beside its target and fails part-way is removed again",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func newFileFails() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            dest = os.path.join(d, 'new')
            staged = stage('.f.part', 'NEW DATA')
            fail_after(staged, 3)
            try:
                m._write_in_place(staged, dest, create=True)
                assert False, 'no error'
            except OSError as e:
                assert e.errno == errno.ENOSPC
            assert not os.path.exists(dest) and leftovers() == [], leftovers()
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    @Test("Mac: a hard-linked file whose new bytes can't be read keeps its old ones, no copy left behind")
    func macReadErrorRestores() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let dest = d.appendingPathComponent("f"), other = d.appendingPathComponent("other")
        try "old data".write(to: dest, atomically: false, encoding: .utf8)
        #expect(link(dest.path, other.path) == 0)
        // A folder where the staged file should be: it opens, but reads fail.
        let staged = d.appendingPathComponent(".f.part")
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        #expect(StagedReplace.replace(staged.path, onto: dest.path) != nil)
        #expect((try? String(contentsOf: dest, encoding: .utf8)) == "old data")
        let left = try FileManager.default.contentsOfDirectory(atPath: d.path).filter { $0.hasPrefix(".bromure-") }
        #expect(left.isEmpty)
    }

    // Regression (CWE-362): a new file the fallback created was removed by
    // name when its copy failed — even when another writer had renamed a
    // finished file of its own onto that name meanwhile. A check of the
    // name's inode before the unlink left a window between the two; the new
    // file is now filled under a name of its own, and the name `dest` is
    // never removed.
    @Test("A failed new file is removed only while it's still this upload's",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func newFileReplacedMeanwhile() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            dest = os.path.join(d, 'new')
            staged = stage('.f.part', 'NEW DATA')
            theirs = stage('theirs', 'their finished file')
            def copy(src, dst, length=0):
                if getattr(src, 'name', None) == staged:
                    dst.write(src.read(3))
                    os.replace(theirs, dest)          # another writer's rename lands
                    raise OSError(errno.ENOSPC, 'No space left on device')
                return real_copy(src, dst, length)
            m.shutil.copyfileobj = copy
            try:
                m._write_in_place(staged, dest, create=True)
                assert False, 'no error'
            except OSError as e:
                assert e.errno == errno.ENOSPC
            assert open(dest).read() == 'their finished file', open(dest).read()
            assert leftovers() == [], leftovers()
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    @Test("A failed new file never removes the name: a rename landing just before any removal survives",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func newFileReplacedAfterCheck() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            dest = os.path.join(d, 'new')
            staged = stage('.f.part', 'NEW DATA')
            theirs = stage('theirs', 'their finished file')
            fail_after(staged, 3)
            # The other writer's rename lands at the last moment: right
            # before any removal of the name (after whatever check came first).
            real_unlink, real_remove, real_replace = os.unlink, os.remove, os.replace
            def landing(f):
                def g(path, *a, **k):
                    if path == dest and os.path.exists(theirs):
                        real_replace(theirs, dest)
                    return f(path, *a, **k)
                return g
            m.os.unlink, m.os.remove = landing(real_unlink), landing(real_remove)
            try:
                m._write_in_place(staged, dest, create=True)
                assert False, 'no error'
            except OSError as e:
                assert e.errno == errno.ENOSPC
            finally:
                m.os.unlink, m.os.remove = real_unlink, real_remove
            # Their file is wherever it is now -- not removed with the name.
            survivor = theirs if os.path.exists(theirs) else dest
            assert os.path.exists(survivor), 'their file was removed'
            assert open(survivor).read() == 'their finished file'
            assert leftovers() == [], leftovers()
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    @Test("A dangling symlink: the new file is staged beside its target, and lands there",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func newFileThroughDanglingLink() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            os.mkdir(os.path.join(d, 'other'))
            dest = os.path.join(d, 'link'); os.symlink('other/target', dest)
            staged = stage('.f.part', 'NEW DATA')
            m._write_in_place(staged, dest, create=True)
            assert os.path.islink(dest) and open(os.path.join(d, 'other', 'target')).read() == 'NEW DATA'
            assert not os.path.exists(staged)
            assert not [f for f in os.listdir(os.path.join(d, 'other')) if f.startswith('.bromure-')]
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    @Test("Mac: a failed new file leaves the name alone — another writer's file there stays")
    func macCreateNewFails() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let dest = d.appendingPathComponent("new").path
        // A folder where the staged file should be: it opens, but reads fail.
        let staged = d.appendingPathComponent(".f.part")
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        try "theirs".write(toFile: dest, atomically: false, encoding: .utf8)
        #expect(StagedReplace.createNew(staged.path, at: dest) != nil)
        #expect((try? String(contentsOfFile: dest, encoding: .utf8)) == "theirs")
        try FileManager.default.removeItem(atPath: dest)
        #expect(StagedReplace.writeInPlace(staged.path, into: dest, create: true) != nil)
        #expect(!FileManager.default.fileExists(atPath: dest))
        let left = try FileManager.default.contentsOfDirectory(atPath: d.path).filter { $0.hasPrefix(".bromure-") }
        #expect(left.isEmpty)
    }

    @Test("Mac: a new file through a dangling symlink lands at its target")
    func macCreateNewThroughLink() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let other = d.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let link = d.appendingPathComponent("link").path
        #expect(symlink("other/target", link) == 0)
        let staged = d.appendingPathComponent(".f.part")
        try "NEW".write(to: staged, atomically: false, encoding: .utf8)
        #expect(StagedReplace.writeInPlace(staged.path, into: link, create: true) == nil)
        #expect((try? String(contentsOf: other.appendingPathComponent("target"), encoding: .utf8)) == "NEW")
        var st = stat()
        #expect(lstat(link, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK)
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }

    // Regression (CWE-362): the fallback's finished new file was renamed onto
    // its target unconditionally -- a file another writer had put there
    // while the copy ran was replaced, its inode, metadata and links gone.
    // It lands only where nothing is now; else it's written in place.
    @Test("A new file that appears while the fallback copies is kept: written in place, not replaced",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func newFileAppearsDuringCopy() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            dest = os.path.join(d, 'new')
            staged = stage('.f.part', 'NEW DATA')
            def copy(src, dst, length=0):
                if getattr(src, 'name', None) == staged and not os.path.exists(dest):
                    # Another writer's file lands while this one copies.
                    open(dest, 'w').write('their file, longer than ours')
                    os.chmod(dest, 0o640)
                    os.link(dest, os.path.join(d, 'theirs-link'))
                return real_copy(src, dst, length)
            m.shutil.copyfileobj = copy
            m._write_in_place(staged, dest, create=True)
            m.shutil.copyfileobj = real_copy
            st = os.stat(dest)
            assert st.st_ino == os.stat(os.path.join(d, 'theirs-link')).st_ino, 'replaced'
            assert st.st_mode & 0o777 == 0o640
            assert open(dest).read() == 'NEW DATA'
            assert not os.path.exists(staged) and leftovers() == [], leftovers()
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    @Test("bromure-agentd: a no-replace rename never replaces, and leaves its source",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func renameNoReplace() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            a = stage('a', 'A'); b = stage('b', 'B')
            try:
                m._rename_noreplace(a, b)
                assert False, 'replaced'
            except FileExistsError:
                pass
            assert open(a).read() == 'A' and open(b).read() == 'B'
            c = os.path.join(d, 'c')
            m._rename_noreplace(a, c)
            assert open(c).read() == 'A' and not os.path.exists(a) and os.stat(c).st_nlink == 1
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    // Regression (CWE-59): a symlink planted at the new file's name while the
    // fallback copied made the no-replace rename fail, and the in-place
    // write that followed went through it -- into a file outside the upload's
    // path. Only a regular file at that name itself is written now.
    @Test("A symlink planted while the fallback copies is not followed: the upload fails, its target untouched",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func symlinkPlantedDuringCopy() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            dest = os.path.join(d, 'new')
            victim = stage('victim', 'VICTIM')
            staged = stage('.f.part', 'UPLOADED')
            def copy(src, dst, length=0):
                if getattr(src, 'name', None) == staged and not os.path.lexists(dest):
                    os.symlink(victim, dest)          # planted while this one copies
                return real_copy(src, dst, length)
            m.shutil.copyfileobj = copy
            try:
                m._write_in_place(staged, dest, create=True)
                assert False, 'no error'
            except OSError as e:
                assert e.errno == errno.EEXIST, e
            m.shutil.copyfileobj = real_copy
            assert open(victim).read() == 'VICTIM', open(victim).read()
            assert os.path.islink(dest) and os.readlink(dest) == victim
            assert leftovers() == [], leftovers()
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    @Test("Mac: the collision's in-place write takes only a regular file, never a symlink there")
    func macNoFollowInPlace() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let victim = d.appendingPathComponent("victim").path
        try "VICTIM".write(toFile: victim, atomically: false, encoding: .utf8)
        let planted = d.appendingPathComponent("new").path
        #expect(symlink(victim, planted) == 0)
        let staged = d.appendingPathComponent(".f.part")
        try "UPLOADED".write(to: staged, atomically: false, encoding: .utf8)
        let failure = StagedReplace.writeInPlace(staged.path, into: planted, noFollow: true)
        #expect(failure?.contains("not written through") == true, Comment(rawValue: failure ?? "nil"))
        #expect((try? String(contentsOfFile: victim, encoding: .utf8)) == "VICTIM")
        var st = stat()
        #expect(lstat(planted, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK)
        // A FIFO there: refused at once, not waited on.
        let fifo = d.appendingPathComponent("fifo").path
        #expect(mkfifo(fifo, 0o600) == 0)
        #expect(StagedReplace.writeInPlace(staged.path, into: fifo, noFollow: true) != nil)
        // A regular file there is written, as before.
        let file = d.appendingPathComponent("file").path
        try "old".write(toFile: file, atomically: false, encoding: .utf8)
        #expect(StagedReplace.writeInPlace(staged.path, into: file, noFollow: true) == nil)
        #expect((try? String(contentsOfFile: file, encoding: .utf8)) == "UPLOADED")
        let left = try FileManager.default.contentsOfDirectory(atPath: d.path).filter { $0.hasPrefix(".bromure-") }
        #expect(left.isEmpty)
    }

    @Test("Mac: a file that's there by the time the new file lands is kept, written in place")
    func macCreateNewTargetAppeared() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let dest = d.appendingPathComponent("new").path
        let staged = d.appendingPathComponent(".f.part")
        try "NEW".write(to: staged, atomically: false, encoding: .utf8)
        // Another writer's file, there after the fallback found the name free.
        try "their file, longer".write(toFile: dest, atomically: false, encoding: .utf8)
        #expect(chmod(dest, 0o640) == 0)
        let other = d.appendingPathComponent("theirs-link").path
        #expect(link(dest, other) == 0)
        #expect(StagedReplace.createNew(staged.path, at: dest) == nil)
        var a = stat(), b = stat()
        #expect(stat(dest, &a) == 0 && stat(other, &b) == 0 && a.st_ino == b.st_ino)
        #expect(a.st_mode & 0o777 == 0o640)
        #expect((try? String(contentsOfFile: dest, encoding: .utf8)) == "NEW")
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        let left = try FileManager.default.contentsOfDirectory(atPath: d.path).filter { $0.hasPrefix(".bromure-") }
        #expect(left.isEmpty)
        // The rename itself: never onto a file, the source left.
        let x = d.appendingPathComponent("x").path, y = d.appendingPathComponent("y").path
        try "X".write(toFile: x, atomically: false, encoding: .utf8)
        #expect(StagedReplace.renameNoReplace(x, dest) == -1 && errno == EEXIST)
        #expect(FileManager.default.fileExists(atPath: x))
        #expect(StagedReplace.renameNoReplace(x, y) == 0 && !FileManager.default.fileExists(atPath: x))
    }

    // Regression (CWE-459): a write the volume deferred (a full or remote
    // one) is only reported at the flush or the close; the copy's close
    // error was dropped and the target replaced by an incomplete file.
    @Test("Across filesystems: a copy whose flush to disk fails leaves the target untouched",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func crossDeviceFlushFails() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            real_replace = os.replace
            def xdev_from_staged(a, b):
                if os.path.basename(a).startswith('.up'):
                    raise OSError(errno.EXDEV, 'Invalid cross-device link')
                return real_replace(a, b)
            m.os.replace = xdev_from_staged
            def no_room(fd): raise OSError(errno.EIO, 'Input/output error')
            m.os.fsync = no_room
            dest = stage('f', 'old data, the original')
            staged = stage('.up1.part', 'NEW DATA, the replacement')
            r = m._file_op({'op': 'rename', 'path': staged, 'dest': dest})
            assert r['exit_code'] == 1 and 'Input/output' in r['error'], r
            assert open(dest).read() == 'old data, the original'
            assert leftovers() == [], leftovers()
            # A new file the same way: none left behind.
            staged = stage('.up2.part', 'fresh')
            r = m._file_op({'op': 'rename', 'path': staged, 'dest': os.path.join(d, 'new')})
            assert r['exit_code'] == 1, r
            assert not os.path.exists(os.path.join(d, 'new')) and leftovers() == [], leftovers()
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    @Test("In place: a backup whose flush to disk fails stops the upload before the target is touched",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func backupFlushFails() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            dest = stage('f', 'old data, the original'); os.link(dest, os.path.join(d, 'other'))
            def no_room(fd): raise OSError(errno.EIO, 'Input/output error')
            m.os.fsync = no_room
            staged = stage('.f.part', 'NEW DATA')
            r = m._file_op({'op': 'rename', 'path': staged, 'dest': dest})
            assert r['exit_code'] == 1, r
            assert open(dest).read() == 'old data, the original'
            assert leftovers() == [], leftovers()
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }

    @Test("Mac: a copy isn't complete until its flush and close say so")
    func macFinishReportsFailure() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let path = d.appendingPathComponent("f").path
        let fd = open(path, O_WRONLY | O_CREAT, 0o600)
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try h.write(contentsOf: Data("x".utf8))
        #expect(StagedReplace.finish(h) == nil)
        // A descriptor the flush can't complete on: reported, not dropped.
        let g = FileHandle(fileDescriptor: open(path, O_WRONLY), closeOnDealloc: false)
        close(g.fileDescriptor)
        #expect(StagedReplace.finish(g) != nil)
    }

    @Test("In place: a write whose flush to disk fails gets the old bytes back",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func inPlaceFlushFails() throws {
        let d = try dir(); defer { try? FileManager.default.removeItem(at: d) }
        let (status, err) = try agentd("""
            dest = stage('f', 'old data, the original'); os.link(dest, os.path.join(d, 'other'))
            real_fsync = os.fsync
            def fail_on_dest(fd):
                if os.fstat(fd).st_ino == os.stat(dest).st_ino:
                    raise OSError(errno.EIO, 'Input/output error')
                return real_fsync(fd)
            m.os.fsync = fail_on_dest
            staged = stage('.f.part', 'NEW DATA, longer than before')
            r = m._file_op({'op': 'rename', 'path': staged, 'dest': dest})
            assert r['exit_code'] == 1, r
            assert open(dest).read() == 'old data, the original', open(dest).read()
            assert leftovers() == [], leftovers()
            """, in: d)
        #expect(status == 0, Comment(rawValue: err))
    }
}
