//go:build windows

package hostexec

import (
	"errors"
	"os"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Windows has no O_NOFOLLOW / O_NONBLOCK, and no owner-only mode: a staging
// file has its folder's inherited ACL, as the file it becomes would.
const (
	oNoFollow     = 0
	oNonblock     = 0
	chmodOptional = true
)

func isCrossDevice(err error) bool { return errors.Is(err, windows.ERROR_NOT_SAME_DEVICE) }

// isBusy: the file is open elsewhere, or ReplaceFile couldn't finish
// (1175…1177: the staged file is still there).
func isBusy(err error) bool {
	for _, e := range []error{windows.ERROR_SHARING_VIOLATION, windows.ERROR_LOCK_VIOLATION,
		windows.Errno(1175), windows.Errno(1176), windows.Errno(1177)} {
		if errors.Is(err, e) {
			return true
		}
	}
	return false
}

func isNotFollowed(error) bool { return false }

func linkCount(path string, _ os.FileInfo) uint64 {
	f, err := os.Open(path)
	if err != nil {
		return 1
	}
	defer f.Close()
	var i windows.ByHandleFileInformation
	if windows.GetFileInformationByHandle(windows.Handle(f.Fd()), &i) != nil {
		return 1
	}
	return uint64(i.NumberOfLinks)
}

// copyMetadata: nothing to do beforehand, ReplaceFile (renameOver) keeps the
// replaced file's ACL, attributes and alternate streams.
func copyMetadata(string, string, os.FileInfo) bool { return true }

var procReplaceFile = windows.NewLazySystemDLL("kernel32.dll").NewProc("ReplaceFileW")

func renameOver(staged, dest string) error {
	d, err := windows.UTF16PtrFromString(dest)
	if err != nil {
		return err
	}
	s, err := windows.UTF16PtrFromString(staged)
	if err != nil {
		return err
	}
	if ok, _, err := procReplaceFile.Call(uintptr(unsafe.Pointer(d)), uintptr(unsafe.Pointer(s)), 0, 0, 0, 0); ok == 0 {
		return &os.LinkError{Op: "replace", Old: staged, New: dest, Err: err}
	}
	return nil
}

func makeReadable(staged string) { _ = os.Chmod(staged, 0o600) }

type stripped struct{}

func snapshotStripped(*os.File) *stripped               { return nil }
func restoreStripped(*os.File, *stripped, string) error { return nil }

// renameNoReplace: MoveFileEx without MOVEFILE_REPLACE_EXISTING.
func renameNoReplace(src, dst string) error {
	s, err := windows.UTF16PtrFromString(src)
	if err != nil {
		return err
	}
	d, err := windows.UTF16PtrFromString(dst)
	if err != nil {
		return err
	}
	if err := windows.MoveFileEx(s, d, 0); err != nil {
		return &os.LinkError{Op: "rename", Old: src, New: dst, Err: err}
	}
	return nil
}
