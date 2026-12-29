//go:build !windows

package hostexec

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

const (
	oNoFollow     = unix.O_NOFOLLOW
	oNonblock     = unix.O_NONBLOCK
	chmodOptional = false
	// What a write strips besides the set-id bits (Linux file capabilities).
	capsAttr = "security.capability"
)

func isCrossDevice(err error) bool { return errors.Is(err, unix.EXDEV) }
func isBusy(err error) bool        { return errors.Is(err, unix.EBUSY) }

// isNotFollowed: an open refused a symlink, or a FIFO with no reader.
func isNotFollowed(err error) bool {
	return errors.Is(err, unix.ELOOP) || errors.Is(err, unix.EMLINK) || errors.Is(err, unix.ENXIO)
}

func linkCount(_ string, st os.FileInfo) uint64 {
	if s, ok := st.Sys().(*syscall.Stat_t); ok {
		return uint64(s.Nlink)
	}
	return 1
}

func renameOver(staged, dest string) error { return os.Rename(staged, dest) }

func makeReadable(staged string) { _ = os.Chmod(staged, 0o600) }

func xattrNames(path string) ([]string, error) {
	n, err := unix.Listxattr(path, nil)
	if errors.Is(err, unix.ENOTSUP) {
		return nil, nil
	}
	if err != nil || n == 0 {
		return nil, err
	}
	buf := make([]byte, n)
	if n, err = unix.Listxattr(path, buf); err != nil {
		return nil, err
	}
	return strings.Split(strings.TrimSuffix(string(buf[:n]), "\x00"), "\x00"), nil
}

func xattr(path, name string) ([]byte, error) {
	n, err := unix.Getxattr(path, name, nil)
	if err != nil || n == 0 {
		return nil, err
	}
	buf := make([]byte, n)
	n, err = unix.Getxattr(path, name, buf)
	return buf[:max(n, 0)], err
}

// copyMetadata gives dst the owner, group, mode and extended attributes src
// (whose stat is st) has; false when any of it can't be set.
func copyMetadata(src, dst string, st os.FileInfo) bool {
	want, ok := st.Sys().(*syscall.Stat_t)
	if !ok {
		return false
	}
	var cur unix.Stat_t
	if unix.Stat(dst, &cur) != nil {
		return false
	}
	if cur.Uid != want.Uid || cur.Gid != want.Gid {
		if os.Chown(dst, int(want.Uid), int(want.Gid)) != nil {
			return false
		}
	}
	// After the chown, which clears set-id bits.
	if unix.Chmod(dst, uint32(want.Mode)&0o7777) != nil {
		return false
	}
	names, err := xattrNames(src)
	if err != nil {
		return false
	}
	has := map[string]bool{}
	for _, n := range names {
		has[n] = true
	}
	mine, err := xattrNames(dst)
	if err != nil {
		return false
	}
	for _, n := range mine {
		if !has[n] && unix.Removexattr(dst, n) != nil {
			return false
		}
	}
	for _, n := range names {
		v, err := xattr(src, n)
		if err != nil || unix.Setxattr(dst, n, v, 0) != nil {
			return false
		}
	}
	// A set-group-ID bit is dropped without an error when this user isn't in
	// the group: check.
	return unix.Stat(dst, &cur) == nil && uint32(cur.Mode)&0o7777 == uint32(want.Mode)&0o7777
}

// stripped is what writing a file may make the kernel strip: its set-id
// bits (for a user who isn't root) and its file capabilities.
type stripped struct {
	mode uint32
	caps []byte
}

// snapshotStripped reads it before the write; nil when there is none.
func snapshotStripped(f *os.File) *stripped {
	fd := int(f.Fd())
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil {
		return nil
	}
	s := &stripped{mode: uint32(st.Mode) & 0o7777, caps: fileCaps(fd)}
	if s.mode&0o6000 == 0 && s.caps == nil {
		return nil
	}
	return s
}

func fileCaps(fd int) []byte {
	buf := make([]byte, 256)
	n, err := unix.Fgetxattr(fd, capsAttr, buf)
	if err != nil || n <= 0 {
		return nil
	}
	return buf[:n]
}

// restoreStripped puts it back through the same descriptor. An error when
// it can't: the bytes are in, but it isn't the file it was, so the upload
// must not report a plain success (CWE-732).
func restoreStripped(f *os.File, kept *stripped, path string) error {
	if kept == nil {
		return nil
	}
	fd := int(f.Fd())
	lost := func() bool {
		var st unix.Stat_t
		return unix.Fstat(fd, &st) != nil || uint32(st.Mode)&0o7777 != kept.mode
	}
	if lost() {
		_ = unix.Fchmod(fd, kept.mode)
	}
	if kept.caps != nil && !bytes.Equal(fileCaps(fd), kept.caps) {
		if err := unix.Fsetxattr(fd, capsAttr, kept.caps, 0); err != nil {
			return fmt.Errorf("%s was written, but its file capabilities were cleared and could not be restored: %s", shown(path), err.Error())
		}
	}
	if lost() {
		return fmt.Errorf("%s was written, but its set-user-ID/set-group-ID permissions were cleared and could not be restored", shown(path))
	}
	return nil
}

// renameNoReplace renames src to dst only if nothing is at dst, in one
// step (fs.ErrExist otherwise); where the filesystem can't, a hard link,
// which never replaces either, and the removal of src.
func renameNoReplace(src, dst string) error {
	err := renameExcl(src, dst)
	if err == nil {
		return nil
	}
	if !errors.Is(err, unix.ENOSYS) && !errors.Is(err, unix.EINVAL) && !errors.Is(err, unix.ENOTSUP) && !errors.Is(err, unix.EOPNOTSUPP) {
		return &os.LinkError{Op: "rename", Old: src, New: dst, Err: err}
	}
	if err := os.Link(src, dst); err != nil {
		return err
	}
	return os.Remove(src)
}
