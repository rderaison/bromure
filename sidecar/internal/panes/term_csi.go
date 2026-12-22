package panes

import (
	"bytes"
	"strconv"
)

func (t *term) csiByte(b byte) {
	switch {
	case b == 0x1b:
		t.seq = append(t.seq[:0], b)
		t.inter = t.inter[:0]
		t.state = stEsc
		return
	case b == 0x18 || b == 0x1a:
		t.flushSeq(true)
		t.state = stGround
		return
	case b < 0x20:
		t.control(b)
		return
	case b >= 0x40 && b <= 0x7e:
		t.state = stGround
		t.flushSeq(t.csiDispatch(b))
		return
	}
	t.csi = append(t.csi, b)
}

// csiParams splits a CSI body: private marker, parameter groups (each a
// list of ':' sub-parameters, -1 = omitted), intermediates.
func parseCSI(body []byte) (priv byte, params [][]int, inter string) {
	i := 0
	if len(body) > 0 && body[0] >= 0x3c && body[0] <= 0x3f {
		priv = body[0]
		i = 1
	}
	j := i
	for j < len(body) && (body[j] >= 0x30 && body[j] <= 0x3b) {
		j++
	}
	inter = string(body[j:])
	ps := body[i:j]
	if len(ps) == 0 {
		return
	}
	for _, g := range bytes.Split(ps, []byte{';'}) {
		var grp []int
		for _, s := range bytes.Split(g, []byte{':'}) {
			if len(s) == 0 {
				grp = append(grp, -1)
				continue
			}
			n, err := strconv.Atoi(string(s))
			if err != nil || n > 1<<20 {
				n = 1 << 20
			}
			grp = append(grp, n)
		}
		params = append(params, grp)
	}
	return
}

func param(ps [][]int, i, def int) int {
	if i < len(ps) && len(ps[i]) > 0 && ps[i][0] >= 0 {
		if ps[i][0] == 0 && def > 0 {
			return def
		}
		return ps[i][0]
	}
	return def
}

// csiDispatch runs one CSI sequence; whether to forward it.
func (t *term) csiDispatch(final byte) bool {
	priv, ps, inter := parseCSI(t.csi)
	switch priv {
	case '?':
		switch {
		case inter == "" && (final == 'h' || final == 'l'):
			for _, g := range ps {
				if len(g) > 0 {
					t.decMode(g[0], final == 'h')
				}
			}
			// ConPTY asks for win32-input-mode; clients must keep sending
			// plain VT (the attach detach key, a Mac terminal).
			if len(ps) == 1 && param(ps, 0, 0) == 9001 {
				return false
			}
			return true
		case inter == "" && final == 'n':
			if param(ps, 0, 0) == 6 {
				x, y := t.cursorReport()
				t.reply("\x1b[?%d;%dR", y, x)
			}
			return false
		case inter == "$" && final == 'p':
			m := param(ps, 0, 0)
			t.reply("\x1b[?%d;%d$y", m, t.decModeState(m))
			return false
		case inter == "" && final == 'u':
			return false // kitty keyboard query: unsupported, like an old terminal
		case final == 'J' || final == 'K':
			t.csiNormal(final, ps, inter)
		}
		return true
	case '>':
		switch final {
		case 'c':
			t.reply("\x1b[>84;0;0c")
			return false
		case 'q':
			return false // XTVERSION
		}
		return true
	case '=':
		return final != 'c'
	case '<':
		return true
	}
	return t.csiNormal(final, ps, inter)
}

func (t *term) csiNormal(final byte, ps [][]int, inter string) bool {
	if inter != "" {
		switch {
		case inter == "!" && final == 'p': // DECSTR
			t.insert, t.origin, t.autowrap, t.cursorVisible = false, false, true, true
			t.cursorKeys, t.keypad = false, false
			t.top, t.bot = 0, t.rows-1
			t.pen = attr{}
			t.charsets, t.gl = [2]byte{'B', 'B'}, 0
			t.saved = savedCursor{}
		case inter == "$" && final == 'p': // DECRQM (ANSI)
			m := param(ps, 0, 0)
			st := 0
			switch m {
			case 4:
				st = b2s(t.insert)
			case 20:
				st = b2s(t.lnm)
			}
			t.reply("\x1b[%d;%d$y", m, st)
			return false
		}
		return true
	}
	n := param(ps, 0, 1)
	switch final {
	case '@':
		t.insertChars(n)
	case 'A':
		t.moveTo(t.cx, t.clampUp(t.cy-n))
	case 'B', 'e':
		t.moveTo(t.cx, t.clampDown(t.cy+n))
	case 'C', 'a':
		t.moveTo(t.cx+n, t.cy)
	case 'D':
		t.moveTo(t.cx-n, t.cy)
	case 'E':
		t.moveTo(0, t.clampDown(t.cy+n))
	case 'F':
		t.moveTo(0, t.clampUp(t.cy-n))
	case 'G', '`':
		t.moveTo(n-1, t.cy)
	case 'H', 'f':
		row, col := param(ps, 0, 1), param(ps, 1, 1)
		t.cup(row-1, col-1)
	case 'I':
		t.tab(n)
	case 'J':
		t.eraseDisplay(param(ps, 0, 0))
	case 'K':
		t.eraseLine(param(ps, 0, 0))
	case 'L':
		t.insertLines(n)
	case 'M':
		t.deleteLines(n)
	case 'P':
		t.deleteChars(n)
	case 'S':
		t.scrollUp(t.top, t.bot, n)
	case 'T':
		if len(ps) <= 1 {
			t.scrollDown(t.top, t.bot, n)
		}
	case 'X':
		t.eraseChars(n)
	case 'Z':
		t.tab(-n)
	case 'b':
		if t.lastChar != 0 {
			for i := 0; i < n && i < 65536; i++ {
				t.print(t.lastChar)
			}
		}
	case 'c':
		if param(ps, 0, 0) == 0 {
			t.reply("\x1b[?1;2c")
		}
		return false
	case 'd':
		t.cup(n-1, t.cx)
	case 'g':
		switch param(ps, 0, 0) {
		case 0:
			if t.cx < len(t.tabs) {
				t.tabs[t.cx] = false
			}
		case 3:
			for i := range t.tabs {
				t.tabs[i] = false
			}
		}
	case 'h', 'l':
		for _, g := range ps {
			if len(g) == 0 {
				continue
			}
			switch g[0] {
			case 4:
				t.insert = final == 'h'
			case 20:
				t.lnm = final == 'h'
			}
		}
	case 'm':
		t.sgr(ps)
	case 'n':
		switch param(ps, 0, 0) {
		case 5:
			t.reply("\x1b[0n")
		case 6:
			x, y := t.cursorReport()
			t.reply("\x1b[%d;%dR", y, x)
		}
		return false
	case 'r':
		top, bot := param(ps, 0, 1)-1, param(ps, 1, t.rows)-1
		if bot >= t.rows {
			bot = t.rows - 1
		}
		if top < bot {
			t.top, t.bot = top, bot
			t.cup(0, 0)
		}
	case 's':
		if len(ps) == 0 {
			t.saveCursor(&t.saved)
		}
	case 'u':
		if len(ps) == 0 {
			t.restoreCursor(&t.saved)
		}
	case 't':
		switch param(ps, 0, 0) {
		case 11, 13, 14, 15, 16, 18, 19, 20, 21:
			return false // window reports
		}
	}
	return true
}

func b2s(b bool) int {
	if b {
		return 1
	}
	return 2
}

func (t *term) decModeState(m int) int {
	switch m {
	case 1:
		return b2s(t.cursorKeys)
	case 6:
		return b2s(t.origin)
	case 7:
		return b2s(t.autowrap)
	case 25:
		return b2s(t.cursorVisible)
	case 47, 1047, 1049:
		return b2s(t.alt)
	case 1004:
		return b2s(t.focus)
	case 2004:
		return b2s(t.bracketed)
	case 9, 1000, 1002, 1003, 1005, 1006, 1015, 1016:
		return b2s(t.mouse[m])
	}
	return 0
}

func (t *term) decMode(m int, on bool) {
	switch m {
	case 1:
		t.cursorKeys = on
	case 6:
		t.origin = on
		t.cup(0, 0)
	case 7:
		t.autowrap = on
	case 25:
		t.cursorVisible = on
	case 47, 1047, 1049:
		t.setAlt(on, m)
	case 1048:
		if on {
			t.saveCursor(&t.saved)
		} else {
			t.restoreCursor(&t.saved)
		}
	case 1004:
		t.focus = on
	case 2004:
		t.bracketed = on
	case 9, 1000, 1002, 1003, 1005, 1006, 1015, 1016:
		if on {
			t.mouse[m] = true
		} else {
			delete(t.mouse, m)
		}
	}
}

func (t *term) sgr(ps [][]int) {
	if len(ps) == 0 {
		t.pen = attr{}
		return
	}
	for i := 0; i < len(ps); i++ {
		g := ps[i]
		p := g[0]
		if p < 0 {
			p = 0
		}
		switch {
		case p == 0:
			t.pen = attr{}
		case p == 1:
			t.pen.fl |= aBold
		case p == 2:
			t.pen.fl |= aDim
		case p == 3:
			t.pen.fl |= aItalic
		case p == 4:
			if len(g) > 1 && g[1] == 0 {
				t.pen.fl &^= aUnderline | aDoubleUnderline
			} else {
				t.pen.fl |= aUnderline
			}
		case p == 5 || p == 6:
			t.pen.fl |= aBlink
		case p == 7:
			t.pen.fl |= aReverse
		case p == 8:
			t.pen.fl |= aHidden
		case p == 9:
			t.pen.fl |= aStrike
		case p == 21:
			t.pen.fl |= aDoubleUnderline
		case p == 22:
			t.pen.fl &^= aBold | aDim
		case p == 23:
			t.pen.fl &^= aItalic
		case p == 24:
			t.pen.fl &^= aUnderline | aDoubleUnderline
		case p == 25:
			t.pen.fl &^= aBlink
		case p == 27:
			t.pen.fl &^= aReverse
		case p == 28:
			t.pen.fl &^= aHidden
		case p == 29:
			t.pen.fl &^= aStrike
		case p >= 30 && p <= 37:
			t.pen.fg = uint32(p-30) + 1
		case p == 38 || p == 48 || p == 58:
			c, used := extColor(ps, i)
			i += used
			if p == 38 {
				t.pen.fg = c
			} else if p == 48 {
				t.pen.bg = c
			}
		case p == 39:
			t.pen.fg = 0
		case p >= 40 && p <= 47:
			t.pen.bg = uint32(p-40) + 1
		case p == 49:
			t.pen.bg = 0
		case p == 53:
			t.pen.fl |= aOverline
		case p == 55:
			t.pen.fl &^= aOverline
		case p >= 90 && p <= 97:
			t.pen.fg = uint32(p-90+8) + 1
		case p >= 100 && p <= 107:
			t.pen.bg = uint32(p-100+8) + 1
		}
	}
}

// extColor parses 38/48 colour forms at ps[i]; the colour and how many
// extra groups it consumed.
func extColor(ps [][]int, i int) (uint32, int) {
	g := ps[i]
	clamp := func(v int) uint32 {
		if v < 0 {
			return 0
		}
		if v > 255 {
			return 255
		}
		return uint32(v)
	}
	if len(g) > 1 { // colon form
		switch g[1] {
		case 5:
			if len(g) > 2 {
				return clamp(g[2]) + 1, 0
			}
		case 2:
			v := g[2:]
			if len(v) >= 4 { // with colour-space id
				v = v[1:]
			}
			if len(v) >= 3 {
				return colRGB | clamp(v[0])<<16 | clamp(v[1])<<8 | clamp(v[2]), 0
			}
		}
		return 0, 0
	}
	if i+1 >= len(ps) {
		return 0, 0
	}
	switch ps[i+1][0] {
	case 5:
		if i+2 < len(ps) {
			return clamp(ps[i+2][0]) + 1, 2
		}
		return 0, 1
	case 2:
		if i+4 < len(ps) {
			return colRGB | clamp(ps[i+2][0])<<16 | clamp(ps[i+3][0])<<8 | clamp(ps[i+4][0]), 4
		}
		return 0, len(ps) - 1 - i
	}
	return 0, 1
}
