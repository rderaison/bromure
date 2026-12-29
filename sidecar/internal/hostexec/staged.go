package hostexec

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"

	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// An upload's last step (the file op `rename`), the twin of
// bromure-agentd.py's `_replace_staged` and the Mac's StagedReplace: put the
// complete file `staged` (beside `dest`, same filesystem) in place of `dest`.
//
// A new destination is a rename. An existing one is too, once the staged
// file carries everything the file had besides its bytes: owner and group,
// mode, every extended attribute (on Linux the ACLs are among them; Windows'
// ReplaceFile keeps the ACL itself). Where that can't be reproduced, the
// rename is refused, or the file has other hard links, its own inode gets
// the new bytes instead: its metadata and links stay, the upload no longer
// atomic there (the staged copy is complete and local, so only a full disk
// can stop it part-way).

// shown is a path as AC knows it: errors never carry the real one.
func shown(p string) string { return vpath.Default().MustVirtual(p) }

// besideName is a fresh hidden name in dir.
func besideName(dir, ext string) string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	return filepath.Join(dir, ".bromure-"+hex.EncodeToString(b[:])+ext)
}

// openNew creates path owner-only, never through a link.
func openNew(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL|oNoFollow, 0o600)
}

// writeStaged is the first piece of an upload's staging file: owner-only
// while it fills (CWE-200: the file it replaces may be private), and never
// through a link planted at its name. replaceStaged gives it its final mode.
func writeStaged(path string, data []byte) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC|oNoFollow, 0o600)
	if err != nil {
		return err
	}
	if err := f.Chmod(0o600); err != nil && !chmodOptional {
		f.Close()
		return err
	}
	_, err = f.Write(data)
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

// writePlain writes (or appends) data to path. Opened without truncating,
// then truncated through the same descriptor: an open(O_TRUNC) already
// strips the set-id bits a write clears, before they could be read to put
// back.
func writePlain(path string, data []byte, app bool) error {
	flags := os.O_WRONLY | os.O_CREATE
	if app {
		flags |= os.O_APPEND
	}
	f, err := os.OpenFile(path, flags, 0o666)
	if err != nil {
		return err
	}
	defer f.Close()
	kept := snapshotStripped(f)
	if !app {
		if err := f.Truncate(0); err != nil {
			return err
		}
	}
	if _, err := f.Write(data); err != nil {
		return err
	}
	return restoreStripped(f, kept, path)
}

// replaceStaged puts staged in place of dest. across: a target on another
// filesystem may be staged again over there (never twice).
func replaceStaged(staged, dest string, across bool) error {
	st, err := os.Stat(dest)
	if errors.Is(err, fs.ErrNotExist) {
		// Owner-only while it fills: a new file gets a plain write's mode
		// (CWE-732), the process's umask and the folder's default ACL.
		_ = os.Chmod(staged, newFileMode(filepath.Dir(dest)))
		err := os.Rename(staged, dest)
		switch {
		case err == nil:
			return nil
		case isCrossDevice(err):
			// A dangling symlink into another filesystem: staged again over
			// there, then renamed.
			if across {
				if done, err := replaceAcross(staged, dest); done {
					return err
				}
			}
		case !isBusy(err):
			return err
		}
		return writeInPlace(staged, dest, true, false)
	}
	if err != nil {
		return err
	}
	if linkCount(dest, st) > 1 || !copyMetadata(dest, staged, st) {
		return writeInPlace(staged, dest, false, false)
	}
	err = renameOver(staged, dest)
	switch {
	case err == nil:
		return nil
	case isCrossDevice(err):
		if across {
			// Staged again on the target's own filesystem, so it still
			// lands in one step (CWE-459).
			if done, err := replaceAcross(staged, dest); done {
				return err
			}
		}
	case !errors.Is(err, fs.ErrPermission) && !isBusy(err):
		return err
	}
	// Refused (the folder forbids removing the file, say): the file's own
	// permissions may still allow writing it, as a plain write did.
	return writeInPlace(staged, dest, true, false)
}

// newFileMode is the mode a plain write gives a new file in dir, read from
// a probe file made there; owner-only when none can be made.
func newFileMode(dir string) os.FileMode {
	probe := besideName(dir, ".mode")
	f, err := os.OpenFile(probe, os.O_WRONLY|os.O_CREATE|os.O_EXCL|oNoFollow, 0o666)
	if err != nil {
		return 0o600
	}
	defer os.Remove(probe)
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return 0o600
	}
	return st.Mode().Perm()
}

// copyFlushed copies in to a new owner-only file at path. A write the
// filesystem deferred (a full or remote one) fails at the flush or the
// close: the copy failed, and nothing is left.
func copyFlushed(path string, in io.Reader) error {
	out, err := openNew(path)
	if err != nil {
		return err
	}
	_, err = io.Copy(out, in)
	if err == nil {
		err = out.Sync()
	}
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		os.Remove(path)
	}
	return err
}

// replaceAcross: dest is on another filesystem than staged (a symlink's
// target). staged is copied to a fresh file beside dest, which replaces it
// in one step; a copy that fails leaves dest untouched (CWE-459). false when
// no file can be made there: the caller writes in place, with a backup.
func replaceAcross(staged, dest string) (bool, error) {
	tmp := besideName(filepath.Dir(dest), ".part")
	probe, err := openNew(tmp)
	if err != nil {
		return false, nil
	}
	probe.Close()
	os.Remove(tmp)
	// Readable again: it may carry dest's write-only mode by now.
	makeReadable(staged)
	in, err := os.Open(staged)
	if err != nil {
		return true, err
	}
	err = copyFlushed(tmp, in)
	in.Close()
	if err != nil {
		return true, err
	}
	if err := replaceStaged(tmp, dest, false); err != nil {
		os.Remove(tmp)
		return true, err
	}
	os.Remove(staged)
	return true, nil
}

// writeInPlace writes staged's bytes into dest itself. It needs only write
// access to dest, and is never destructive (CWE-459): a new file is filled
// under a name of its own (createNew), an existing one gets its old bytes
// back from a copy taken first (owner-only, beside staged; kept and named in
// the error if even that fails). A dest this user may not read can't be
// copied aside: it is written as a plain upload would, without.
//
// noFollow: dest is a file that appeared while this upload created it, not
// one the user named: only a regular file there itself is written, never
// through a symlink planted there meanwhile (CWE-59).
func writeInPlace(staged, dest string, create, noFollow bool) error {
	makeReadable(staged)
	if create {
		if _, err := os.Stat(dest); errors.Is(err, fs.ErrNotExist) {
			return createNew(staged, dest)
		}
	}
	guard := 0
	if noFollow {
		guard = oNoFollow | oNonblock
	}
	appeared := fmt.Errorf("%s: something other than a file appeared there during the upload (a symlink?); not written through", shown(dest))
	if noFollow {
		if st, err := os.Lstat(dest); err == nil && !st.Mode().IsRegular() {
			return appeared
		}
	}
	src, err := os.Open(staged)
	if err != nil {
		return err
	}
	defer func() {
		if src != nil {
			src.Close()
		}
	}()
	out, err := os.OpenFile(dest, os.O_WRONLY|guard, 0)
	if err != nil {
		if noFollow && isNotFollowed(err) {
			return appeared
		}
		return err
	}
	defer out.Close()
	wst, err := out.Stat()
	if err != nil {
		return err
	}
	if noFollow && !wst.Mode().IsRegular() {
		return appeared
	}
	// What a write strips (set-id bits, file capabilities): read now, put
	// back after (CWE-732).
	kept := snapshotStripped(out)
	backup := ""
	old, err := os.OpenFile(dest, os.O_RDONLY|guard, 0)
	switch {
	case err == nil:
		// The copy aside comes from the very file being written.
		if rst, serr := old.Stat(); noFollow && (serr != nil || !os.SameFile(rst, wst)) {
			old.Close()
			return fmt.Errorf("%s changed during the upload; not written", shown(dest))
		}
		backup = besideName(filepath.Dir(staged), ".old")
		err = copyFlushed(backup, old)
		old.Close()
		if err != nil {
			return err // a backup cut short would put the wrong bytes back
		}
	case !errors.Is(err, fs.ErrPermission):
		if noFollow && isNotFollowed(err) {
			return appeared
		}
		return err
	}
	if err := fillFrom(out, src); err != nil {
		if backup == "" {
			return err
		}
		if again := refill(out, backup); again != nil {
			return fmt.Errorf("%s: the write failed (%s) and its old contents couldn't be put back (%s); they are saved in %s",
				shown(dest), errText(err), errText(again), shown(backup))
		}
		_ = restoreStripped(out, kept, dest) // the write's own error is the one to report
		os.Remove(backup)
		return err
	}
	if backup != "" {
		os.Remove(backup)
	}
	if err := restoreStripped(out, kept, dest); err != nil {
		return err
	}
	src.Close()
	src = nil
	os.Remove(staged)
	return nil
}

// fillFrom makes out hold exactly in's bytes, flushed.
func fillFrom(out *os.File, in io.Reader) error {
	if _, err := out.Seek(0, io.SeekStart); err != nil {
		return err
	}
	n, err := io.Copy(out, in)
	if err != nil {
		return err
	}
	if err := out.Truncate(n); err != nil {
		return err
	}
	return out.Sync()
}

func refill(out *os.File, backup string) error {
	in, err := os.Open(backup)
	if err != nil {
		return err
	}
	defer in.Close()
	return fillFrom(out, in)
}

// createNew: dest doesn't exist (or is a dangling symlink, into another
// filesystem maybe). staged's bytes go into a file of this upload's own
// beside where dest leads, renamed into place once complete and only where
// nothing is yet: a file another writer put there meanwhile is kept, and
// written in place as the existing file it now is (CWE-362), unless it's a
// symlink (CWE-59).
func createNew(staged, dest string) error {
	target := resolvedTarget(dest)
	dir := filepath.Dir(target)
	tmp := besideName(dir, ".part")
	in, err := os.Open(staged)
	if err != nil {
		return err
	}
	err = copyFlushed(tmp, in)
	in.Close()
	if err != nil {
		return err
	}
	_ = os.Chmod(tmp, newFileMode(dir))
	if err := renameNoReplace(tmp, target); err != nil {
		os.Remove(tmp)
		if errors.Is(err, fs.ErrExist) {
			return writeInPlace(staged, target, false, true)
		}
		return err
	}
	os.Remove(staged)
	return nil
}

// resolvedTarget is where path leads: its symlinks followed, a dangling
// one's target too, at most 32 deep.
func resolvedTarget(path string) string {
	for range 32 {
		link, err := os.Readlink(path)
		if err != nil {
			break
		}
		if !filepath.IsAbs(link) {
			link = filepath.Join(filepath.Dir(path), link)
		}
		path = link
	}
	return path
}
