package store

import "os"

// WithLock runs use with the file open and locked against other processes.
func WithLock(path string, use func(*os.File) error) error {
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return err
	}
	defer f.Close() // and unlocks
	if err := lock(f); err != nil {
		return err
	}
	return use(f)
}
