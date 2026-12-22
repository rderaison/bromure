package panes

import (
	"bytes"
	"fmt"
	"strconv"
	"strings"
	"unicode/utf8"
)

// term is the VT screen model behind a window: what tmux's screen/grid is
// to a pane. It is fed the program's output and keeps the visible screen,
// the main screen's history (shared, like tmux, while the alternate screen
// is up), the cursor and the modes a client needs to be repainted into the
// same state. Not safe for concurrent use: the window's lock guards it.
//
// write also filters the stream it is fed: what attached clients get is the
// same bytes minus terminal queries (answered here, the way tmux answers
// for its panes) and ConPTY's win32-input-mode request.
type term struct {
	cols, rows int
	lines      []line
	history    []line
	histMax    int

	alt       bool
	mainLines []line // the main screen while the alternate one is up
	altCursor savedCursor

	cx, cy   int
	wrapNext bool
	pen      attr
	saved    savedCursor
	top, bot int // scroll region, inclusive

	insert, autowrap, origin, lnm     bool
	cursorKeys, keypad, cursorVisible bool
	bracketed, focus                  bool
	mouse                             map[int]bool // 9, 1000, 1002, 1003, 1005, 1006, 1015, 1016
	charsets                          [2]byte
	gl                                int
	tabs                              []bool
	lastChar                          rune

	title, cwd string

	combs   []string
	combIdx map[string]int

	// parser
	state  int
	seq    []byte // raw bytes of the sequence being parsed
	csi    []byte // CSI body (params, intermediates)
	oscBuf []byte
	strTyp byte // 'P' DCS, 'X' SOS, '^' PM, '_' APC
	inter  []byte
	ubuf   [4]byte
	ulen   int
	uneed  int

	out     []byte // filtered output for clients
	replies []byte // answers for the program
}

type attr struct {
	fl     uint16
	fg, bg uint32 // 0 default; 1..256 palette (index+1); colRGB|0xRRGGBB
}

const colRGB = 1 << 24

const (
	aBold uint16 = 1 << iota
	aDim
	aItalic
	aUnderline
	aBlink
	aReverse
	aHidden
	aStrike
	aDoubleUnderline
	aOverline
)

type cell struct {
	r rune  // 0 = empty; >= combBase indexes term.combs
	w uint8 // 1, 2 = wide lead, 0 = the wide char's second half
	a attr
}

const combBase = 0x110000

type line struct {
	cells   []cell
	wrapped bool
}

type savedCursor struct {
	x, y     int
	pen      attr
	origin   bool
	charsets [2]byte
	gl       int
	wrapNext bool
	set      bool
}

const (
	stGround = iota
	stEsc
	stCSI
	stOSC
	stOSCEsc
	stStr
	stStrEsc
)

const maxSeq = 1 << 20

func newTerm(cols, rows, histMax int) *term {
	if cols < 1 {
		cols = 1
	}
	if rows < 1 {
		rows = 1
	}
	t := &term{cols: cols, rows: rows, histMax: histMax, combIdx: map[string]int{}}
	t.reset()
	return t
}

func (t *term) reset() {
	t.lines = make([]line, t.rows)
	for i := range t.lines {
		t.lines[i] = t.blankLine(attr{})
	}
	t.alt, t.mainLines = false, nil
	t.cx, t.cy, t.wrapNext = 0, 0, false
	t.pen = attr{}
	t.saved, t.altCursor = savedCursor{}, savedCursor{}
	t.top, t.bot = 0, t.rows-1
	t.insert, t.origin, t.lnm = false, false, false
	t.autowrap, t.cursorVisible = true, true
	t.cursorKeys, t.keypad, t.bracketed, t.focus = false, false, false, false
	t.mouse = map[int]bool{}
	t.charsets = [2]byte{'B', 'B'}
	t.gl = 0
	t.resetTabs()
}

func (t *term) resetTabs() {
	t.tabs = make([]bool, t.cols)
	for i := 8; i < t.cols; i += 8 {
		t.tabs[i] = true
	}
}

func (t *term) blankLine(a attr) line {
	l := line{cells: make([]cell, t.cols)}
	bg := attr{bg: a.bg}
	for i := range l.cells {
		l.cells[i] = cell{w: 1, a: bg}
	}
	return l
}

func blankCell(a attr) cell { return cell{w: 1, a: attr{bg: a.bg}} }

// takeOutput returns (and forgets) the filtered stream for clients.
func (t *term) takeOutput() []byte {
	o := t.out
	t.out = nil
	return o
}

// takeReplies returns (and forgets) the answers owed to the program.
func (t *term) takeReplies() []byte {
	r := t.replies
	t.replies = nil
	return r
}

func (t *term) reply(format string, a ...any) {
	t.replies = append(t.replies, fmt.Sprintf(format, a...)...)
}

// write feeds program output.
func (t *term) write(p []byte) {
	for _, b := range p {
		t.feed(b)
	}
}

func (t *term) feed(b byte) {
	switch t.state {
	case stGround:
		t.ground(b)
		return
	}
	// Inside a sequence: CAN/SUB abort it, ESC restarts (except as the
	// first half of a string terminator).
	t.seq = append(t.seq, b)
	if len(t.seq) > maxSeq {
		t.flushSeq(true)
		t.state = stGround
		return
	}
	switch t.state {
	case stEsc:
		t.escByte(b)
	case stCSI:
		t.csiByte(b)
	case stOSC:
		switch b {
		case 0x07:
			t.oscDone()
		case 0x1b:
			t.state = stOSCEsc
		case 0x18, 0x1a:
			t.flushSeq(true)
			t.state = stGround
		default:
			t.oscBuf = append(t.oscBuf, b)
		}
	case stOSCEsc:
		if b == '\\' {
			t.oscDone()
			return
		}
		// Not ST: the OSC is over; this ESC starts a new sequence.
		t.seq = t.seq[:len(t.seq)-2]
		t.oscDone()
		t.state = stEsc
		t.seq = append(t.seq[:0], 0x1b, b)
		t.inter = t.inter[:0]
		t.escByte(b)
	case stStr:
		switch b {
		case 0x1b:
			t.state = stStrEsc
		case 0x07:
			if t.strTyp != 'P' {
				t.strDone()
			} else {
				t.oscBuf = append(t.oscBuf, b)
			}
		case 0x18, 0x1a:
			t.flushSeq(true)
			t.state = stGround
		default:
			t.oscBuf = append(t.oscBuf, b)
		}
	case stStrEsc:
		if b == '\\' {
			t.strDone()
			return
		}
		t.seq = t.seq[:len(t.seq)-2]
		t.strDone()
		t.state = stEsc
		t.seq = append(t.seq[:0], 0x1b, b)
		t.inter = t.inter[:0]
		t.escByte(b)
	}
}

// flushSeq ends the current sequence, forwarding its bytes when keep.
func (t *term) flushSeq(keep bool) {
	if keep {
		t.out = append(t.out, t.seq...)
	}
	t.seq = t.seq[:0]
}

func (t *term) ground(b byte) {
	if t.uneed > 0 {
		if b&0xc0 == 0x80 {
			t.ubuf[t.ulen] = b
			t.ulen++
			t.out = append(t.out, b)
			if t.ulen == t.uneed {
				r, _ := utf8.DecodeRune(t.ubuf[:t.ulen])
				t.uneed, t.ulen = 0, 0
				t.print(r)
			}
			return
		}
		// Truncated sequence.
		t.uneed, t.ulen = 0, 0
		t.print(utf8.RuneError)
	}
	switch {
	case b == 0x1b:
		t.state = stEsc
		t.seq = append(t.seq[:0], b)
		t.inter = t.inter[:0]
	case b < 0x20 || b == 0x7f:
		t.out = append(t.out, b)
		t.control(b)
	case b < 0x80:
		t.out = append(t.out, b)
		t.print(rune(b))
	default:
		t.out = append(t.out, b)
		switch {
		case b&0xe0 == 0xc0:
			t.uneed = 2
		case b&0xf0 == 0xe0:
			t.uneed = 3
		case b&0xf8 == 0xf0:
			t.uneed = 4
		default:
			t.print(utf8.RuneError)
			return
		}
		t.ubuf[0] = b
		t.ulen = 1
	}
}

func (t *term) control(b byte) {
	switch b {
	case 0x07: // BEL
	case 0x08: // BS
		if t.wrapNext {
			t.wrapNext = false
		} else if t.cx > 0 {
			t.cx--
		}
	case 0x09:
		t.tab(1)
	case 0x0a, 0x0b, 0x0c:
		t.lineFeed()
		if t.lnm {
			t.cx = 0
		}
	case 0x0d:
		t.cx, t.wrapNext = 0, false
	case 0x0e:
		t.gl = 1
	case 0x0f:
		t.gl = 0
	}
}

func (t *term) escByte(b byte) {
	switch {
	case b >= 0x20 && b <= 0x2f:
		t.inter = append(t.inter, b)
		return
	case b == 0x18 || b == 0x1a:
		t.flushSeq(true)
		t.state = stGround
		return
	case b == 0x1b:
		t.seq = append(t.seq[:0], b)
		t.inter = t.inter[:0]
		return
	case b < 0x20:
		t.control(b)
		return
	}
	if len(t.inter) == 0 {
		switch b {
		case '[':
			t.state = stCSI
			t.csi = t.csi[:0]
			return
		case ']':
			t.state = stOSC
			t.oscBuf = t.oscBuf[:0]
			return
		case 'P', 'X', '^', '_':
			t.state = stStr
			t.strTyp = b
			t.oscBuf = t.oscBuf[:0]
			return
		}
	}
	t.state = stGround
	keep := true
	if len(t.inter) == 0 {
		switch b {
		case '7':
			t.saveCursor(&t.saved)
		case '8':
			t.restoreCursor(&t.saved)
		case 'D':
			t.lineFeed()
		case 'E':
			t.lineFeed()
			t.cx = 0
		case 'H':
			if t.cx < len(t.tabs) {
				t.tabs[t.cx] = true
			}
		case 'M':
			t.reverseIndex()
		case 'c':
			hist := t.history
			t.reset()
			t.history = hist
			t.title = ""
		case '=':
			t.keypad = true
		case '>':
			t.keypad = false
		}
	} else {
		switch t.inter[0] {
		case '(':
			t.charsets[0] = b
		case ')':
			t.charsets[1] = b
		case '#':
			if b == '8' {
				for y := range t.lines {
					for x := range t.lines[y].cells {
						t.lines[y].cells[x] = cell{r: 'E', w: 1}
					}
				}
			}
		}
	}
	t.flushSeq(keep)
}

var lineDrawing = map[rune]rune{
	'`': '◆', 'a': '▒', 'b': '␉', 'c': '␌', 'd': '␍', 'e': '␊', 'f': '°', 'g': '±',
	'h': '␤', 'i': '␋', 'j': '┘', 'k': '┐', 'l': '┌', 'm': '└', 'n': '┼', 'o': '⎺',
	'p': '⎻', 'q': '─', 'r': '⎼', 's': '⎽', 't': '├', 'u': '┤', 'v': '┴', 'w': '┬',
	'x': '│', 'y': '≤', 'z': '≥', '{': 'π', '|': '≠', '}': '£', '~': '·',
}

func (t *term) print(r rune) {
	if t.charsets[t.gl] == '0' {
		if m, ok := lineDrawing[r]; ok {
			r = m
		}
	}
	w := runeWidth(r)
	if w == 0 {
		t.combine(r)
		return
	}
	if t.wrapNext {
		if t.autowrap {
			t.lines[t.cy].wrapped = true
			t.lineFeed()
			t.cx = 0
		}
		t.wrapNext = false
	}
	if w == 2 && t.cx == t.cols-1 {
		if t.cols < 2 {
			return
		}
		if !t.autowrap {
			return
		}
		t.clearCells(t.cy, t.cx, t.cx+1)
		t.lines[t.cy].wrapped = true
		t.lineFeed()
		t.cx = 0
	}
	if t.insert {
		t.insertChars(w)
	}
	l := t.lines[t.cy].cells
	t.clearCells(t.cy, t.cx, t.cx+w)
	l[t.cx] = cell{r: r, w: uint8(w), a: t.pen}
	if w == 2 {
		l[t.cx+1] = cell{w: 0, a: t.pen}
	}
	t.lastChar = r
	if t.cx+w >= t.cols {
		t.cx = t.cols - 1
		t.wrapNext = true
	} else {
		t.cx += w
	}
}

// combine attaches a zero-width rune to the cell before the cursor.
func (t *term) combine(r rune) {
	x, y := t.cx-1, t.cy
	if t.wrapNext {
		x = t.cx
	}
	if x < 0 {
		return
	}
	l := t.lines[y].cells
	if l[x].w == 0 && x > 0 {
		x--
	}
	c := &l[x]
	if c.r == 0 {
		return
	}
	s := t.cellText(*c) + string(r)
	if len(s) > 64 {
		return
	}
	idx, ok := t.combIdx[s]
	if !ok {
		if len(t.combs) >= 1<<16 {
			return
		}
		idx = len(t.combs)
		t.combs = append(t.combs, s)
		t.combIdx[s] = idx
	}
	c.r = combBase + rune(idx)
}

func (t *term) cellText(c cell) string {
	if c.r >= combBase {
		if i := int(c.r - combBase); i < len(t.combs) {
			return t.combs[i]
		}
		return " "
	}
	if c.r == 0 {
		return " "
	}
	return string(c.r)
}

func (t *term) oscDone() {
	t.state = stGround
	s := string(t.oscBuf)
	keep := true
	num, rest, _ := strings.Cut(s, ";")
	switch num {
	case "0", "2":
		t.title = rest
	case "7":
		t.cwd = osc7Path(rest)
	case "4", "10", "11", "12", "13", "14", "15", "16", "17", "19", "104", "110", "111", "112":
		if strings.Contains(rest, "?") {
			keep = false // colour queries: nobody here answers
		}
	case "52":
		if _, data, ok := strings.Cut(rest, ";"); ok && data == "?" {
			keep = false
		}
	}
	t.flushSeq(keep)
}

func (t *term) strDone() {
	t.state = stGround
	keep := true
	if t.strTyp == 'P' {
		s := t.oscBuf
		if bytes.HasPrefix(s, []byte("+q")) || bytes.HasPrefix(s, []byte("$q")) {
			keep = false // XTGETTCAP / DECRQSS queries
		}
	}
	t.flushSeq(keep)
}

// osc7Path turns "file://host/path" into a real path ("/c/Users/x" and
// "/C:/Users/x" become "C:\Users\x" on Windows-style paths).
func osc7Path(s string) string {
	p := s
	if strings.HasPrefix(p, "file://") {
		p = p[len("file://"):]
		if i := strings.IndexByte(p, '/'); i >= 0 {
			p = p[i:]
		} else {
			return ""
		}
	}
	p = percentDecode(p)
	return nativeCwd(p)
}

func percentDecode(s string) string {
	if !strings.Contains(s, "%") {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '%' && i+2 < len(s) {
			if v, err := strconv.ParseUint(s[i+1:i+3], 16, 8); err == nil {
				b.WriteByte(byte(v))
				i += 2
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

// resize changes the screen size (no reflow: ConPTY and full-screen
// programs repaint after a resize).
func (t *term) resize(cols, rows int) {
	if cols < 1 {
		cols = 1
	}
	if rows < 1 {
		rows = 1
	}
	if cols == t.cols && rows == t.rows {
		return
	}
	oldRows := t.rows
	t.cols = cols
	// Rows first, on the visible screen.
	if rows < oldRows {
		drop := oldRows - rows
		// Blank lines below the cursor go first, then the top scrolls into
		// history (main screen only).
		for y := oldRows - 1; y > t.cy && drop > 0; y-- {
			if !lineEmpty(t.lines[y]) {
				break
			}
			t.lines = t.lines[:y]
			drop--
		}
		if drop > 0 {
			if !t.alt {
				for i := 0; i < drop; i++ {
					t.pushHistory(t.lines[i])
				}
			}
			t.lines = t.lines[drop:]
			t.cy -= drop
		}
	}
	t.rows = rows
	t.fitLines()
	if t.mainLines != nil {
		ml := t.lines
		t.lines = t.mainLines
		t.fitLines()
		t.mainLines = t.lines
		t.lines = ml
	}
	t.top, t.bot = 0, t.rows-1
	t.wrapNext = false
	t.clampCursor()
	t.resetTabs()
}
