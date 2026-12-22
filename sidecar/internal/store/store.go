// Package store writes the Sidecar's own files so that what is on disk is
// always whole: a failed write leaves the previous file, and a file that
// couldn't be read is kept aside before another takes its place.
package store

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/logx"
)

// WriteFile replaces path with data, all or nothing.
func WriteFile(path string, data []byte, perm os.FileMode) (err error) {
	f, err := os.CreateTemp(filepath.Dir(path), filepath.Base(path)+".*.tmp")
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			_ = os.Remove(f.Name())
		}
	}()
	_, err = f.Write(data)
	if err == nil {
		err = f.Chmod(perm)
	}
	if err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

// File is one file of ours, read at start and rewritten whole.
type File struct {
	Path    string
	damaged bool
}

// Read is the file's bytes; nil and no error when there is none.
func (f *File) Read() ([]byte, error) {
	data, err := os.ReadFile(f.Path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	f.damaged = err != nil
	return data, err
}

// Damaged: what was read isn't all there, so the file is kept aside before
// the next Write.
func (f *File) Damaged() { f.damaged = true }

// Write replaces the file, keeping a damaged one as <name>.unreadable-<time>.
func (f *File) Write(data []byte) error {
	if f.damaged {
		aside := f.Path + ".unreadable-" + strconv.FormatInt(time.Now().Unix(), 10)
		if err := os.Rename(f.Path, aside); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		logx.Printf("store: %s couldn't be read whole, kept as %s", f.Path, filepath.Base(aside))
		f.damaged = false
	}
	return WriteFile(f.Path, data, 0o600)
}
