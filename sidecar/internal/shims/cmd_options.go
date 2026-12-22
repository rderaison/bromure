package shims

import (
	"sort"
	"strings"

	"github.com/rderaison/bromure/sidecar/internal/panes"
)

// --- options --------------------------------------------------------------------

// optScope is where an option lives.
type optScope int

const (
	scopeWindow optScope = iota
	scopeSession
	scopeGlobal
)

func optionScope(a *cmdArgs, name string) optScope {
	switch {
	case a.has('g') || a.has('s'):
		return scopeGlobal
	case a.has('w') || a.has('p') || a.name == "set-window-option" || a.name == "show-window-options":
		return scopeWindow
	}
	if !strings.HasPrefix(name, "@") {
		return scopeWindow // a tmux option: accepted, not stored
	}
	return scopeSession
}

// optTarget is the window a -w/-p option command acts on; the error is
// tmux's own for a CANFAIL target ("no such window: bromure:7").
func (r *tmuxRun) optTarget(a *cmdArgs, scope optScope) (*panes.Window, error) {
	t, _ := a.get('t')
	f, err := r.find(t, kindPane)
	if err != nil && strings.HasPrefix(err.Error(), "no server") {
		return nil, err
	}
	switch scope {
	case scopeWindow:
		if f.win == nil {
			what := "window"
			if a.has('p') {
				what = "pane"
			}
			return nil, errf("no such %s: %s", what, t)
		}
		return f.win, nil
	case scopeSession:
		if !f.sess {
			return nil, errf("no such session: %s", t)
		}
	}
	return f.win, nil
}

func cmdSetOption(r *tmuxRun, a *cmdArgs) error {
	name := a.args[0]
	var value string
	hasValue := len(a.args) > 1
	if hasValue {
		value = a.args[1]
	}
	scope := optionScope(a, name)
	unset := a.has('u') || a.has('U')
	w, err := r.optTarget(a, scope)
	if err != nil {
		if a.has('q') && !strings.HasPrefix(err.Error(), "no server") {
			return errQuiet
		}
		return err
	}
	if !strings.HasPrefix(name, "@") {
		return nil // a tmux option: accepted; the pane host owns terminal policy
	}
	if !unset && !hasValue {
		return errf("empty value")
	}
	if hasValue && a.has('F') {
		value = r.expand(value, &fmtCtx{r: r, win: r.view(w)})
	}
	if scope == scopeWindow {
		old, isSet, err := r.c.ShowOption(w.Index, name)
		if err != nil {
			return errf("%s", err.Error())
		}
		switch {
		case unset:
			err = r.c.UnsetOption(w.Index, name)
		case a.has('o') && isSet:
			return errf("already set: %s", name)
		case a.has('a') && isSet:
			err = r.c.SetOption(w.Index, name, old+value)
		default:
			err = r.c.SetOption(w.Index, name, value)
		}
		if err != nil {
			return errf("%s", err.Error())
		}
		r.invalidate()
		return nil
	}
	st := r.optStore()
	m := st.Session
	if scope == scopeGlobal {
		m = st.Global
	}
	old, isSet := m[name]
	switch {
	case unset:
		delete(m, name)
	case a.has('o') && isSet:
		return errf("already set: %s", name)
	case a.has('a') && isSet:
		m[name] = old + value
	default:
		m[name] = value
	}
	if err := r.saveStore(); err != nil {
		return errf("%s", err.Error())
	}
	return nil
}

func cmdShowOptions(r *tmuxRun, a *cmdArgs) error {
	name := ""
	if len(a.args) > 0 {
		name = a.args[0]
	}
	scope := optionScope(a, name)
	if name == "" {
		scope = optionScope(a, "@")
	}
	w, err := r.optTarget(a, scope)
	if err != nil {
		if a.has('q') && !strings.HasPrefix(err.Error(), "no server") {
			return nil
		}
		return err
	}
	var opts map[string]string
	switch scope {
	case scopeWindow:
		if w != nil {
			opts = w.Options
		}
	case scopeSession:
		opts = r.optStore().Session
	case scopeGlobal:
		opts = r.optStore().Global
	}
	print := func(k, v string) {
		if a.has('v') {
			r.println(v)
		} else {
			r.println(k + " " + argsEscape(v))
		}
	}
	if name == "" {
		keys := make([]string, 0, len(opts))
		for k := range opts {
			if strings.HasPrefix(k, "@") {
				keys = append(keys, k)
			}
		}
		sort.Strings(keys)
		for _, k := range keys {
			print(k, opts[k])
		}
		return nil
	}
	if !strings.HasPrefix(name, "@") {
		if v, ok := optionDefaults[name]; ok && scope == scopeGlobal {
			print(name, v)
		}
		return nil
	}
	v, ok := opts[name]
	if !ok {
		if a.has('q') {
			return nil
		}
		return errf("invalid option: %s", name)
	}
	print(name, v)
	return nil
}

// argsEscape is tmux 3.4's args_escape (show-options without -v).
func argsEscape(s string) string {
	if s == "" {
		return "''"
	}
	quote := byte(0)
	if strings.ContainsAny(s, " #';${}%") {
		quote = '"'
	} else if strings.ContainsAny(s, " \"") {
		quote = '\''
	}
	if s[0] != ' ' && len(s) == 1 && (quote != 0 || s[0] == '~') {
		return `\` + s
	}
	var b strings.Builder
	for i := 0; i < len(s); {
		c := s[i]
		if c >= 0x80 {
			_, n := decodeRune(s[i:])
			if n > 0 {
				b.WriteString(s[i : i+n])
				i += n
				continue
			}
			octal(&b, c)
			i++
			continue
		}
		switch {
		case c == '\\':
			b.WriteString(`\\`)
		case quote == '"' && c == '"':
			b.WriteString(`\"`)
		case quote == '"' && c == '$':
			b.WriteString(`\\$`)
		case c == '\n':
			b.WriteString(`\n`)
		case c == '\t':
			b.WriteString(`\t`)
		case c == '\r':
			b.WriteString(`\r`)
		case c == '\b':
			b.WriteString(`\b`)
		case c == '\a':
			b.WriteString(`\a`)
		case c == '\v':
			b.WriteString(`\v`)
		case c == '\f':
			b.WriteString(`\f`)
		case c >= 0x20 && c < 0x7f:
			b.WriteByte(c)
		default:
			octal(&b, c)
		}
		i++
	}
	e := b.String()
	switch quote {
	case '\'':
		return "'" + e + "'"
	case '"':
		if strings.HasPrefix(e, "~") {
			return `"\` + e + `"`
		}
		return `"` + e + `"`
	}
	if strings.HasPrefix(e, "~") {
		return `\` + e
	}
	return e
}
