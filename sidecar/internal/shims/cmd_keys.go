package shims

import (
	"encoding/hex"
	"errors"
	"io"
	"os"
	"strconv"
	"strings"

	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// --- send-keys ----------------------------------------------------------------

func cmdSendKeys(r *tmuxRun, a *cmdArgs) error {
	w, err := r.target(a, kindPane)
	if err != nil {
		return err
	}
	if a.has('X') {
		return errf("not in a mode")
	}
	repeat := 1
	if n, ok := a.get('N'); ok {
		v, err := strconv.Atoi(n)
		if err != nil || v < 1 {
			return errf("repeat count %s", "invalid")
		}
		repeat = v
	}
	if a.has('R') && len(a.args) == 0 {
		return nil
	}
	for rep := 0; rep < repeat; rep++ {
		switch {
		case a.has('H'):
			var buf []byte
			for _, h := range a.args {
				h = strings.TrimPrefix(strings.ToLower(h), "0x")
				if len(h)%2 == 1 {
					h = "0" + h
				}
				b, err := hex.DecodeString(h)
				if err != nil {
					return errf("invalid key: %s", h)
				}
				buf = append(buf, b...)
			}
			if len(buf) > 0 {
				if err := r.c.SendKeys(w.Index, []string{string(buf)}, true); err != nil {
					return errf("%s", err.Error())
				}
			}
		case a.has('l'):
			var text []string
			for _, s := range a.args {
				if s != "" {
					text = append(text, s)
				}
			}
			if len(text) > 0 {
				if err := r.c.SendKeys(w.Index, text, true); err != nil {
					return errf("%s", err.Error())
				}
			}
		default:
			if err := sendMixed(r.c, w.Index, a.args); err != nil {
				return errf("%s", err.Error())
			}
		}
	}
	return nil
}

// sendMixed is send-keys without -l: an argument that is a key name is
// that key; anything else is typed as text (tmux does the same). Runs of
// the same kind go in one call, in order.
func sendMixed(c panes.Client, idx int, args []string) error {
	var run []string
	runKeys := false
	flush := func() error {
		if len(run) == 0 {
			return nil
		}
		err := c.SendKeys(idx, run, !runKeys)
		run = nil
		return err
	}
	for _, s := range args {
		if s == "" {
			continue
		}
		k := IsKeyName(s)
		if k != runKeys && len(run) > 0 {
			if err := flush(); err != nil {
				return err
			}
		}
		runKeys = k
		run = append(run, s)
	}
	return flush()
}

var namedKeys = map[string]bool{}

func init() {
	for _, k := range []string{
		"Enter", "Escape", "Tab", "BTab", "BSpace", "Space", "Up", "Down", "Left", "Right",
		"Home", "End", "IC", "Insert", "DC", "Delete", "NPage", "PageDown", "PgDn",
		"PPage", "PageUp", "PgUp", "KP/", "KP*", "KP-", "KP+", "KP.", "KPEnter",
		"KP0", "KP1", "KP2", "KP3", "KP4", "KP5", "KP6", "KP7", "KP8", "KP9", "Any",
	} {
		namedKeys[strings.ToLower(k)] = true
	}
	for i := 1; i <= 24; i++ {
		namedKeys["f"+strconv.Itoa(i)] = true
	}
}

// IsKeyName is tmux's key_string_lookup_string != KEYC_UNKNOWN for the
// keys a client sends: C-/M-/S- modifiers, ^x, the named keys (any case),
// a single character.
func IsKeyName(s string) bool {
	if strings.HasPrefix(s, "^") && len(s) == 2 {
		return true
	}
	for len(s) > 2 && s[1] == '-' && strings.IndexByte("CcMmSs", s[0]) >= 0 {
		s = s[2:]
	}
	if namedKeys[strings.ToLower(s)] {
		return true
	}
	if strings.HasPrefix(s, "0x") && len(s) > 2 {
		if _, err := strconv.ParseUint(s[2:], 16, 32); err == nil {
			return true
		}
	}
	n := 0
	for range s {
		n++
	}
	return n == 1
}

// --- buffers ------------------------------------------------------------------

func cmdLoadBuffer(r *tmuxRun, a *cmdArgs) error {
	if r.c == nil {
		return r.noServer()
	}
	name, ok := a.get('b')
	if !ok {
		name = "buffer0"
	}
	var data []byte
	var err error
	if a.args[0] == "-" {
		if r.stdin == nil {
			data = nil
		} else if data, err = io.ReadAll(r.stdin); err != nil {
			return errf("%s", err.Error())
		}
	} else {
		p := a.args[0]
		data, err = os.ReadFile(p)
		if err != nil {
			if real, e := vpath.Default().ToReal(p); e == nil {
				data, err = os.ReadFile(real)
			}
		}
		if err != nil {
			return errf("%s: %s", p, "No such file or directory")
		}
	}
	if err := r.c.SetBuffer(name, data); err != nil {
		return errf("%s", err.Error())
	}
	return nil
}

func cmdSetBuffer(r *tmuxRun, a *cmdArgs) error {
	if r.c == nil {
		return r.noServer()
	}
	name, ok := a.get('b')
	if !ok {
		name = "buffer0"
	}
	if len(a.args) == 0 {
		return errf("no data specified")
	}
	if err := r.c.SetBuffer(name, []byte(a.args[0])); err != nil {
		return errf("%s", err.Error())
	}
	return nil
}

func cmdPasteBuffer(r *tmuxRun, a *cmdArgs) error {
	w, err := r.target(a, kindPane)
	if err != nil {
		return err
	}
	name, _ := a.get('b')
	if err := r.c.PasteBuffer(name, w.Index, a.has('p'), a.has('r'), a.has('d')); err != nil {
		switch {
		case errors.Is(err, panes.ErrNoWindow):
			return errf("can't find window: %d", w.Index)
		case name != "" && (errors.Is(err, panes.ErrNoBuffer) || strings.Contains(err.Error(), "buffer")):
			return errf("no buffer %s", name)
		case name == "" && errors.Is(err, panes.ErrNoBuffer):
			return errf("no buffer")
		}
		return errf("%s", err.Error())
	}
	return nil
}

func cmdDeleteBuffer(r *tmuxRun, a *cmdArgs) error {
	if r.c == nil {
		return r.noServer()
	}
	name, ok := a.get('b')
	if !ok {
		name = "buffer0"
	}
	if err := r.c.DeleteBuffer(name); err != nil {
		return errf("unknown buffer: %s", name)
	}
	return nil
}
