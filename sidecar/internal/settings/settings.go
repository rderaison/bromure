// Package settings is settings.json in the data dir: what the macOS
// Sidecar keeps in UserDefaults (sshPort, attach.target, machineName,
// p2p.published, approvals.<tool>, debugExec, …) as one JSON object.
//
// The daemon is the writer; other processes (the tray, helpers) read, and
// change settings through the control socket. A read picks up a file
// another process rewrote (mtime check).
package settings

import (
	"bytes"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"strconv"
	"sync"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/store"
)

// Well-known keys.
const (
	SSHPort        = "sshPort"       // int, default 2223 (2224 is suggested for the Go Sidecar on a Mac)
	AttachTarget   = "attach.target" // object, machinelink.Target
	MachineName    = "machineName"   // string
	P2PPublished   = "p2p.published" // bool
	DebugExec      = "debugExec"     // bool
	GitBashPath    = "CLAUDE_CODE_GIT_BASH_PATH"
	PendingEnroll  = "pending-enroll-state"
	StartAtLogin   = "startAtLogin" // bool
	ApprovalPrefix = "approvals."   // + tool: ask | auto | full
)

var (
	mu     sync.Mutex
	values map[string]json.RawMessage
	mtime  time.Time
	file   *store.File
)

// loadLocked brings values up to date with the file; on an error they stay
// what they were.
func loadLocked() error {
	p := paths.SettingsFile()
	if values == nil {
		values = map[string]json.RawMessage{}
		mtime = time.Time{}
	}
	if file == nil || file.Path != p {
		file = &store.File{Path: p}
	}
	st, err := os.Stat(p)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if st.ModTime().Equal(mtime) {
		return nil
	}
	data, err := os.ReadFile(p)
	if err != nil {
		return err
	}
	mtime = st.ModTime()
	m := map[string]json.RawMessage{}
	if len(bytes.TrimSpace(data)) > 0 {
		if err := json.Unmarshal(data, &m); err != nil {
			logx.Printf("settings: %s: %v", p, err)
			file.Damaged()
			return nil
		}
	}
	if m == nil { // "null"
		m = map[string]json.RawMessage{}
	}
	values = m
	return nil
}

func saveLocked() error {
	data, err := json.MarshalIndent(values, "", "  ")
	if err != nil {
		return err
	}
	if err := file.Write(data); err != nil {
		return err
	}
	if st, err := os.Stat(file.Path); err == nil {
		mtime = st.ModTime()
	}
	return nil
}

// Get decodes key into out; false when unset or not decodable.
func Get(key string, out any) bool {
	mu.Lock()
	defer mu.Unlock()
	_ = loadLocked()
	raw, ok := values[key]
	if !ok {
		return false
	}
	return json.Unmarshal(raw, out) == nil
}

// Set stores v under key (nil removes it).
func Set(key string, v any) error {
	mu.Lock()
	defer mu.Unlock()
	// Unread, the file would be replaced by this one setting.
	if err := loadLocked(); err != nil {
		return err
	}
	if v == nil {
		delete(values, key)
	} else {
		raw, err := json.Marshal(v)
		if err != nil {
			return err
		}
		values[key] = raw
	}
	return saveLocked()
}

// Remove deletes key.
func Remove(key string) error { return Set(key, nil) }

// Has reports whether key is set.
func Has(key string) bool {
	mu.Lock()
	defer mu.Unlock()
	_ = loadLocked()
	_, ok := values[key]
	return ok
}

func String(key, def string) string {
	var s string
	if Get(key, &s) {
		return s
	}
	return def
}

func Bool(key string, def bool) bool {
	var b bool
	if Get(key, &b) {
		return b
	}
	return def
}

func Int(key string, def int) int {
	var n int
	if Get(key, &n) {
		return n
	}
	// Tolerate a hand-edited "2224".
	var s string
	if Get(key, &s) {
		if v, err := strconv.Atoi(s); err == nil {
			return v
		}
	}
	return def
}

// SSHPortValue is the embedded SSH server's port (127.0.0.1 only).
func SSHPortValue() int {
	if v := os.Getenv("BROMURE_SIDECAR_SSH_PORT"); v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return Int(SSHPort, 2223)
}

// ResetForTest forgets the cached file.
func ResetForTest() {
	mu.Lock()
	values = nil
	mtime = time.Time{}
	file = nil
	mu.Unlock()
}
