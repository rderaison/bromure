package shims

import (
	"io"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/rderaison/bromure/sidecar/internal/panes"
)

// commandSpecs are the commands the shim serves, with tmux 3.4's getopt
// strings and argument counts.
var commandSpecs map[string]*cmdSpec

func init() {
	specs := []*cmdSpec{
		{name: "display-message", flags: "aCc:d:lINpt:F:v", min: 0, max: 1, run: cmdDisplay},
		{name: "list-windows", flags: "F:f:at:", min: 0, max: 0, run: cmdListWindows},
		{name: "list-panes", flags: "aF:f:st:", min: 0, max: 0, run: cmdListPanes},
		{name: "list-clients", flags: "F:f:t:", min: 0, max: 0, run: cmdListClients},
		{name: "list-sessions", flags: "F:f:", min: 0, max: 0, run: cmdListSessions},
		{name: "capture-pane", flags: "ab:CeE:JNpPqS:Tt:", min: 0, max: 0, run: cmdCapture},
		{name: "send-keys", flags: "c:FHKlMN:Rt:X", min: 0, max: -1, run: cmdSendKeys},
		{name: "load-buffer", flags: "b:t:w", min: 1, max: 1, run: cmdLoadBuffer},
		{name: "set-buffer", flags: "ab:t:n:w", min: 0, max: 1, run: cmdSetBuffer},
		{name: "paste-buffer", flags: "db:prS:s:t:", min: 0, max: 0, run: cmdPasteBuffer},
		{name: "delete-buffer", flags: "b:", min: 0, max: 0, run: cmdDeleteBuffer},
		{name: "set-option", flags: "aFgopqst:uUw", min: 1, max: 2, run: cmdSetOption},
		{name: "set-window-option", flags: "aFgoqt:u", min: 1, max: 2, run: cmdSetOption},
		{name: "show-options", flags: "AgHpqst:vw", min: 0, max: 1, run: cmdShowOptions},
		{name: "show-window-options", flags: "gvt:", min: 0, max: 1, run: cmdShowOptions},
		{name: "select-window", flags: "lnpTt:", min: 0, max: 0, run: cmdSelectWindow},
		{name: "kill-window", flags: "at:", min: 0, max: 0, run: cmdKillWindow},
		{name: "kill-session", flags: "aCt:", min: 0, max: 0, run: cmdKillSession},
		{name: "has-session", flags: "t:", min: 0, max: 0, run: cmdHasSession},
		{name: "resize-window", flags: "aADLRt:Ux:y:", min: 0, max: 1, run: cmdResizeWindow},
		{name: "refresh-client", flags: "A:B:cC:Df:r:F:l:LRSt:U", min: 0, max: 1, run: cmdRefreshClient},
		{name: "new-window", flags: "abc:de:F:kn:PSt:", min: 0, max: -1, run: cmdNewWindow},
		{name: "new-session", flags: "Ac:dDe:EF:f:n:Ps:t:x:Xy:", min: 0, max: -1, run: cmdNewSession},
		{name: "attach-session", flags: "c:dEf:rt:x", min: 0, max: 0, run: cmdAttach},
		{name: "start-server", flags: "", min: 0, max: 0, run: func(*tmuxRun, *cmdArgs) error { return nil }},
	}
	commandSpecs = map[string]*cmdSpec{}
	for _, s := range specs {
		commandSpecs[s.name] = s
	}
}

// --- display-message --------------------------------------------------------

const displayTemplate = "[#{session_name}] #{window_index}:#{window_name}, current pane #{pane_index} - (%H:%M %d-%b-%y)"

func cmdDisplay(r *tmuxRun, a *cmdArgs) error {
	ctx, err := r.targetCanFail(a)
	if err != nil {
		return err
	}
	if c, ok := a.get('c'); ok {
		cl, err := r.findClient(c)
		if err != nil {
			return err
		}
		ctx.client = cl
	}
	if a.has('a') {
		for _, n := range variableNames() {
			if v, ok := r.lookup(n, ctx); ok {
				r.println(n + "=" + v)
			}
		}
		return nil
	}
	tmpl := displayTemplate
	if f, ok := a.get('F'); ok {
		tmpl = f
	} else if len(a.args) > 0 {
		tmpl = a.args[0]
	}
	if !a.has('p') {
		return nil // a status-line message: nobody sees it here
	}
	var msg string
	if a.has('l') {
		msg = tmpl
	} else {
		msg = r.expand(strftime(tmpl, time.Now()), ctx)
	}
	r.println(msg)
	return nil
}

// --- list-* -------------------------------------------------------------------

const (
	lswTemplate = "#{window_index}: #{window_name}#{window_raw_flags} (#{window_panes} panes) [#{window_width}x#{window_height}] [layout #{window_layout}] #{window_id}#{?window_active, (active),}"
	lspTemplate = "#{pane_index}: [#{pane_width}x#{pane_height}] [history #{history_size}/#{history_limit}, #{history_bytes} bytes] #{pane_id}#{?pane_active, (active),}#{?pane_dead, (dead),}"
	lscTemplate = "#{client_name}: #{session_name} [#{client_width}x#{client_height} #{client_termname}] #{?client_flags,(,}#{client_flags}#{?client_flags,),}"
	lsTemplate  = "#{session_name}: #{session_windows} windows (created #{t:session_created})#{?session_attached, (attached),}"
)

func (r *tmuxRun) filterOK(a *cmdArgs, ctx *fmtCtx) bool {
	f, ok := a.get('f')
	return !ok || formatTrue(r.expand(f, ctx))
}

func cmdListWindows(r *tmuxRun, a *cmdArgs) error {
	t, _ := a.get('t')
	if !a.has('a') {
		if _, err := r.find(t, kindSession); err != nil {
			return err
		}
	}
	ws, err := r.visible()
	if err != nil {
		return err
	}
	tmpl, ok := a.get('F')
	if !ok {
		tmpl = lswTemplate
		if a.has('a') {
			tmpl = "#{session_name}:" + tmpl
		}
	}
	for k := range ws {
		ctx := &fmtCtx{r: r, win: r.view(&ws[k])}
		if r.filterOK(a, ctx) {
			r.println(r.expand(tmpl, ctx))
		}
	}
	return nil
}

func cmdListPanes(r *tmuxRun, a *cmdArgs) error {
	t, _ := a.get('t')
	var list []panes.Window
	tmpl, hasF := a.get('F')
	switch {
	case a.has('a'):
		ws, err := r.visible()
		if err != nil {
			return err
		}
		list = ws
		if !hasF {
			tmpl = "#{session_name}:#{window_index}." + lspTemplate
		}
	case a.has('s'):
		if _, err := r.find(t, kindSession); err != nil {
			return err
		}
		ws, err := r.visible()
		if err != nil {
			return err
		}
		list = ws
		if !hasF {
			tmpl = "#{window_index}." + lspTemplate
		}
	default:
		w, err := r.target(a, kindWindow)
		if err != nil {
			return err
		}
		list = []panes.Window{*w}
		if !hasF {
			tmpl = lspTemplate
		}
	}
	for k := range list {
		ctx := &fmtCtx{r: r, win: r.view(&list[k])}
		if r.filterOK(a, ctx) {
			r.println(r.expand(tmpl, ctx))
		}
	}
	return nil
}

func cmdListClients(r *tmuxRun, a *cmdArgs) error {
	t, hasT := a.get('t')
	if hasT {
		if _, err := r.find(t, kindSession); err != nil {
			return err
		}
	}
	cs, err := r.clients()
	if err != nil {
		return err
	}
	ws, _ := r.all()
	tmpl, ok := a.get('F')
	if !ok {
		tmpl = lscTemplate
	}
	for k := range cs {
		c := cs[k]
		// -t view-…: that grouped session's clients; -t bromure: the
		// clients attached to the session itself.
		if hasT {
			want := strings.TrimPrefix(t, "=")
			if i := strings.IndexByte(want, ':'); i >= 0 {
				want = want[:i]
			}
			if strings.HasPrefix(want, "view-") {
				if c.Session != want {
					continue
				}
			} else if c.Session != "" && c.Session != panes.SessionName {
				continue
			}
		}
		ctx := &fmtCtx{r: r, client: &c}
		for j := range ws {
			if ws[j].Index == c.Window {
				ctx.win = r.view(&ws[j])
			}
		}
		if r.filterOK(a, ctx) {
			r.println(r.expand(tmpl, ctx))
		}
	}
	return nil
}

func cmdListSessions(r *tmuxRun, a *cmdArgs) error {
	if _, err := r.all(); err != nil {
		return err
	}
	tmpl, ok := a.get('F')
	if !ok {
		tmpl = lsTemplate
	}
	ctx := &fmtCtx{r: r, win: r.view(r.sessionCurrent())}
	if r.filterOK(a, ctx) {
		r.println(r.expand(tmpl, ctx))
	}
	return nil
}

func (r *tmuxRun) findClient(name string) (*clientView, error) {
	cs, err := r.clients()
	if err != nil {
		return nil, err
	}
	for k := range cs {
		id, tty := cs[k].ID, cs[k].TTY
		if id == name || (tty != "" && tty == name) || "/dev/"+id == name || id == "/dev/"+name {
			c := cs[k]
			return &c, nil
		}
	}
	return nil, errf("can't find client: %s", name)
}

// --- capture-pane -------------------------------------------------------------

func cmdCapture(r *tmuxRun, a *cmdArgs) error {
	w, err := r.target(a, kindPane)
	if err != nil {
		return err
	}
	opts := panes.CaptureOptions{Join: a.has('J'), Escapes: a.has('e')}
	if s, ok := a.get('S'); ok {
		if s == "-" {
			opts.StartHistory = true
		} else if n, err := strconv.Atoi(s); err == nil {
			opts.Start = &n
		} else {
			n := 0 // tmux: a bad number is 0
			opts.Start = &n
		}
	}
	if e, ok := a.get('E'); ok {
		if e == "-" {
			opts.EndVisible = true
		} else if n, err := strconv.Atoi(e); err == nil {
			opts.End = &n
		} else {
			n := 0
			opts.End = &n
		}
	}
	if a.has('a') {
		s, err := r.c.Screen(w.Index)
		if err == nil && !s.AltScreen {
			if a.has('q') {
				return nil
			}
			return errf("no alternate screen")
		}
	}
	text, err := r.c.Capture(w.Index, opts)
	if err != nil {
		return errf("%s", err.Error())
	}
	if a.has('C') {
		text = captureOctal(text)
	}
	if a.has('p') {
		// tmux prints the lines, each ending in a newline (the pane host
		// already ends each one; tmux adds the last if it's missing).
		if !strings.HasSuffix(text, "\n") {
			text += "\n"
		}
		io.WriteString(r.stdout, text)
		return nil
	}
	name, ok := a.get('b')
	if !ok {
		name = "buffer0"
	}
	return r.c.SetBuffer(name, []byte(text))
}

// captureOctal is -C: non-printable characters as \ooo (newlines kept).
func captureOctal(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == '\n' || (c >= 0x20 && c < 0x7f && c != '\\') {
			b.WriteByte(c)
		} else if c == '\\' {
			b.WriteString(`\\`)
		} else {
			octal(&b, c)
		}
	}
	return b.String()
}

// --- windows and sessions -------------------------------------------------------

func cmdSelectWindow(r *tmuxRun, a *cmdArgs) error {
	var w *panes.Window
	var err error
	switch {
	case a.has('n') || a.has('p'):
		t, _ := a.get('t')
		if _, err := r.find(t, kindSession); err != nil {
			return err
		}
		ws, err := r.visible()
		if err != nil {
			return err
		}
		spec := "+"
		if a.has('p') {
			spec = "-"
		}
		if w, err = r.findWindow(spec, ws); err != nil {
			return errf("no next window")
		}
	case a.has('l'):
		return errf("no last window")
	default:
		if w, err = r.target(a, kindWindow); err != nil {
			return err
		}
	}
	if err := r.c.SelectWindow(w.Index); err != nil {
		return errf("%s", err.Error())
	}
	r.invalidate()
	return nil
}

func cmdKillWindow(r *tmuxRun, a *cmdArgs) error {
	w, err := r.target(a, kindWindow)
	if err != nil {
		return err
	}
	if a.has('a') {
		ws, _ := r.visible()
		for _, o := range ws {
			if o.Index != w.Index {
				_ = r.c.KillWindow(o.Index)
			}
		}
	} else if err := r.c.KillWindow(w.Index); err != nil {
		return errf("%s", err.Error())
	}
	r.invalidate()
	return nil
}

func cmdKillSession(r *tmuxRun, a *cmdArgs) error {
	t, _ := a.get('t')
	if _, err := r.find(t, kindSession); err != nil {
		return err
	}
	// A grouped view session: its clients detach (a view that is already
	// gone is fine). -a / -C: nothing to do here.
	if v := strings.TrimPrefix(t, "="); strings.HasPrefix(v, "view-") {
		if i := strings.IndexByte(v, ':'); i >= 0 {
			v = v[:i]
		}
		_, _ = r.c.DetachSession(v)
		return nil
	}
	if a.has('a') || a.has('C') {
		return nil
	}
	ws, err := r.all()
	if err != nil {
		return err
	}
	for _, w := range ws {
		_ = r.c.KillWindow(w.Index)
	}
	r.invalidate()
	return nil
}

func cmdHasSession(r *tmuxRun, a *cmdArgs) error {
	t, _ := a.get('t')
	_, err := r.find(t, kindSession)
	return err
}

func cmdResizeWindow(r *tmuxRun, a *cmdArgs) error {
	w, err := r.target(a, kindWindow)
	if err != nil {
		return err
	}
	cols, rows := w.Width, w.Height
	if x, ok := a.get('x'); ok {
		n, err := strconv.Atoi(x)
		if err != nil || n < 1 || n > 10000 {
			return errf("width invalid")
		}
		cols = n
	}
	if y, ok := a.get('y'); ok {
		n, err := strconv.Atoi(y)
		if err != nil || n < 1 || n > 10000 {
			return errf("height invalid")
		}
		rows = n
	}
	adj := 1
	if len(a.args) > 0 {
		n, err := strconv.Atoi(a.args[0])
		if err != nil || n < 1 {
			return errf("adjustment invalid")
		}
		adj = n
	}
	switch {
	case a.has('L'):
		cols -= adj
	case a.has('R'):
		cols += adj
	case a.has('U'):
		rows -= adj
	case a.has('D'):
		rows += adj
	case a.has('A') || a.has('a'):
		return nil // back to the clients' size: the pane host's policy
	}
	if cols < 1 {
		cols = 1
	}
	if rows < 1 {
		rows = 1
	}
	if err := r.c.ResizeWindow(w.Index, cols, rows); err != nil {
		return errf("%s", err.Error())
	}
	r.invalidate()
	return nil
}

// refresh-client: size authority and repaints are the pane host's (the
// frame stream sends its own repaint), so this only checks its target.
func cmdRefreshClient(r *tmuxRun, a *cmdArgs) error {
	if t, ok := a.get('t'); ok {
		cl, err := r.findClient(t)
		if err != nil {
			return err
		}
		var passive *bool
		if fl, ok := a.get('f'); ok {
			for _, f := range strings.Split(fl, ",") {
				switch f {
				case "ignore-size":
					v := true
					passive = &v
				case "!ignore-size":
					v := false
					passive = &v
				}
			}
		}
		cols, rows := 0, 0
		if cs, ok := a.get('C'); ok {
			w, h, found := strings.Cut(cs, "x")
			if !found {
				w, h, found = strings.Cut(cs, ",")
			}
			x, err1 := strconv.Atoi(w)
			y, err2 := strconv.Atoi(h)
			if !found || err1 != nil || err2 != nil || x < 1 || y < 1 || x > 10000 || y > 10000 {
				return errf("bad size argument")
			}
			cols, rows = x, y
		}
		if passive == nil && cols == 0 {
			return nil // a plain refresh: the pane host repaints on its own
		}
		if err := r.c.RefreshClient(cl.ID, passive, cols, rows); err != nil {
			return errf("%s", err.Error())
		}
		return nil
	}
	if r.getenv("TMUX_PANE") == "" && r.getenv("BROMURE_WINDOW") == "" {
		if _, err := r.all(); err != nil {
			return err
		}
		return errf("no current client")
	}
	return nil
}

func cmdAttach(r *tmuxRun, a *cmdArgs) error {
	t, _ := a.get('t')
	f, err := r.find(t, kindSession)
	if err != nil {
		return err
	}
	if strings.Contains(t, ":") || strings.HasPrefix(t, "@") || strings.HasPrefix(t, "%") {
		w, err := r.target(a, kindWindow)
		if err != nil {
			return err
		}
		f.win = w
	}
	if f.win == nil {
		return errf("no sessions")
	}
	idx := f.win.Index
	r.attachTo = &idx
	r.attachRO = a.has('r')
	return nil
}

// decodeRune is one valid multi-byte UTF-8 character's length, 0 when s
// doesn't start with one.
func decodeRune(s string) (rune, int) {
	r, n := utf8.DecodeRuneInString(s)
	if r == utf8.RuneError && n <= 1 {
		return 0, 0
	}
	return r, n
}
